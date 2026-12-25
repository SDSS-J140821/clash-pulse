import AppKit
import ClashPulseCore
import SwiftUI
import XCTest
@testable import ClashPulseApp

private final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func data(forKey name: String) -> Data? { lock.withLock { values[name] as? Data } }
    override func array(forKey name: String) -> [Any]? { lock.withLock { values[name] as? [Any] } }
    override func string(forKey name: String) -> String? { lock.withLock { values[name] as? String } }
    override func integer(forKey name: String) -> Int { lock.withLock { values[name] as? Int ?? 0 } }
    override func set(_ value: Any?, forKey name: String) { lock.withLock { values[name] = value } }
    override func set(_ value: Int, forKey name: String) { lock.withLock { values[name] = value } }
    override func removeObject(forKey name: String) { _ = lock.withLock { values.removeValue(forKey: name) } }
}

private actor ControllableMockMihomoAPI: MihomoAPI {
    private(set) var snapshot: ProxiesSnapshot
    private(set) var fetchCount = 0
    private(set) var selectCalls: [(group: String, proxyName: String)] = []
    private let blockedFetches: Set<Int>
    private let failedFetches: Set<Int>
    private var releaseWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var startWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var capturedSnapshots: Set<Int> = []

    init(
        snapshot: ProxiesSnapshot,
        blockedFetches: Set<Int> = [],
        failedFetches: Set<Int> = []
    ) {
        self.snapshot = snapshot
        self.blockedFetches = blockedFetches
        self.failedFetches = failedFetches
    }

    func fetchVersion() async throws -> MihomoVersion {
        MihomoVersion(version: "mock")
    }

    func fetchProxies() async throws -> ProxiesSnapshot {
        fetchCount += 1
        let number = fetchCount
        let captured = snapshot
        if blockedFetches.contains(number) {
            capturedSnapshots.insert(number)
            await withCheckedContinuation { continuation in
                releaseWaiters[number] = continuation
                startWaiters.removeValue(forKey: number)?.resume()
            }
        }
        if failedFetches.contains(number) {
            throw MihomoClientError.timeout
        }
        return captured
    }

    func waitForFetch(_ number: Int) async {
        if capturedSnapshots.contains(number) { return }
        await withCheckedContinuation { continuation in
            startWaiters[number] = continuation
        }
    }

    func releaseFetch(_ number: Int) {
        releaseWaiters.removeValue(forKey: number)?.resume()
    }

    func dropGroup(_ group: String) {
        var updatedGroups = snapshot.groups
        updatedGroups.removeValue(forKey: group)
        snapshot = ProxiesSnapshot(nodes: snapshot.nodes, groups: updatedGroups)
    }

    func recordedFetchCount() -> Int {
        fetchCount
    }

    func currentSnapshot() -> ProxiesSnapshot {
        snapshot
    }

    func recordedSelectCalls() -> [(group: String, proxyName: String)] {
        selectCalls
    }

    func testDelay(proxyName: String, url: String, timeoutMs: Int) async throws -> Int {
        proxyName == "a0" ? 9000 : 27
    }

    func selectProxy(group: String, proxyName: String) async throws {
        selectCalls.append((group: group, proxyName: proxyName))
        guard let existing = snapshot.groups[group] else { return }
        var updatedGroups = snapshot.groups
        updatedGroups[group] = ProxyGroup(
            name: existing.name,
            type: existing.type,
            now: proxyName,
            all: existing.all,
            hidden: existing.hidden,
            icon: existing.icon
        )
        snapshot = ProxiesSnapshot(nodes: snapshot.nodes, groups: updatedGroups)
    }
}

@MainActor
final class ClashPulseViewModelRegressionTests: XCTestCase {
    private static let longGroup = String(repeating: "跨境电商超长专用策略组", count: 8)
    private static let longNode = "HK-01 " + String(repeating: "香港高速节点", count: 5)

    private func makeSnapshot() -> ProxiesSnapshot {
        let names = ["a0", "a1", "b0", "b1", Self.longNode, "HK-02"]
        let nodes = Dictionary(uniqueKeysWithValues: names.map { ($0, ProxyNode(name: $0, type: "Shadowsocks")) })
        return ProxiesSnapshot(
            nodes: nodes,
            groups: [
                "A": ProxyGroup(name: "A", type: "Selector", now: "a0", all: ["a0", "a1"]),
                "B": ProxyGroup(name: "B", type: "Selector", now: "b0", all: ["b0", "b1"]),
                Self.longGroup: ProxyGroup(name: Self.longGroup, type: "Selector", now: Self.longNode, all: [Self.longNode, "HK-02"]),
                "AUTO": ProxyGroup(name: "AUTO", type: "URLTest", now: Self.longNode, all: [Self.longNode, "HK-02"])
            ]
        )
    }

    private func makeVM(api: any MihomoAPI, snapshot: ProxiesSnapshot, selected: String) -> ClashPulseViewModel {
        let vm = ClashPulseViewModel(settingsStore: SettingsStore(userDefaults: InMemoryDefaults()))
        vm.isProbingPaused = true
        vm.installTestConnection(client: api, snapshot: snapshot, selectedGroupName: selected)
        return vm
    }

    func testLateReadBackFromGroupADoesNotRollBackGroupB() async {
        let snapshot = makeSnapshot()
        let api = ControllableMockMihomoAPI(snapshot: snapshot, blockedFetches: [1])
        let vm = makeVM(api: api, snapshot: snapshot, selected: "B")

        let switchA = Task { await vm.selectNode("a1", inGroup: "A") }
        await api.waitForFetch(1)

        // Duplicate on A is rejected while A is in-flight.
        let dup = await vm.selectNode("a0", inGroup: "A", trigger: .auto(viewScope: "overall"))
        guard case .rejected(.switchInProgress) = dup else {
            return XCTFail("Expected switchInProgress rejection, got \(dup)")
        }

        // B switches and confirms b1 before A's read-back returns stale b0.
        let outcomeB = await vm.selectNode("b1", inGroup: "B")
        guard case .confirmed = outcomeB else {
            return XCTFail("Expected B confirmed, got \(outcomeB)")
        }
        XCTAssertEqual(vm.testLatestSnapshot?.groups["B"]?.now, "b1")

        // Release A's late read-back carrying b0 -> B must remain b1.
        await api.releaseFetch(1)
        let outcomeA = await switchA.value
        guard case .confirmed = outcomeA else {
            return XCTFail("Expected A confirmed, got \(outcomeA)")
        }
        XCTAssertEqual(vm.testLatestSnapshot?.groups["A"]?.now, "a1")
        XCTAssertEqual(vm.testLatestSnapshot?.groups["B"]?.now, "b1")
        let controllerB = await api.currentSnapshot().groups["B"]?.now
        XCTAssertEqual(controllerB, "b1")
    }

    func testLatePrePutRefreshDoesNotConsumePendingAutoSwitch() async {
        let snapshot = makeSnapshot()
        let api = ControllableMockMihomoAPI(snapshot: snapshot, blockedFetches: [1], failedFetches: [2])
        let vm = makeVM(api: api, snapshot: snapshot, selected: "A")
        vm.isProbingPaused = false
        vm.groupFailoverPolicies = ["A": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)]

        // Refresh 1 starts before PUT and blocks with a0.
        let prePutRefresh = Task { await vm.refreshNow() }
        await api.waitForFetch(1)

        // Auto-switch PUT succeeds (a1), read-back 2 times out -> records pending.
        let autoOutcome = await vm.selectNode("a1", inGroup: "A", trigger: .auto(viewScope: "overall"))
        guard case .readBackFailed = autoOutcome else {
            return XCTFail("Expected readBackFailed, got \(autoOutcome)")
        }
        XCTAssertTrue(vm.testHasPendingAutoSwitch(forGroup: "A"))

        // Pre-PUT refresh returns late with a0 -> pending MUST NOT be consumed!
        await api.releaseFetch(1)
        await prePutRefresh.value
        XCTAssertTrue(vm.testHasPendingAutoSwitch(forGroup: "A"))
        XCTAssertNil(vm.lastAutoSwitchAtByGroup["A"])

        // Post-PUT refresh returns a1 -> reconciles pending and records cooldown.
        await vm.refreshNow()
        XCTAssertFalse(vm.testHasPendingAutoSwitch(forGroup: "A"))
        XCTAssertEqual(vm.currentNodeName, "a1")
        XCTAssertNotNil(vm.lastAutoSwitchAtByGroup["A"])
    }

    func testPauseDuringAutoSwitchPreflightPreventsPut() async {
        let snapshot = makeSnapshot()
        let api = ControllableMockMihomoAPI(snapshot: snapshot, blockedFetches: [1])
        let vm = makeVM(api: api, snapshot: snapshot, selected: "A")

        let guardProfile = vm.enabledProfiles[0]
        vm.isProbingPaused = false
        vm.profiles = [guardProfile]
        vm.starredNodes = ["a0", "a1"]
        vm.failoverSettings.alertsEnabled = false
        vm.failoverSettings.consecutiveFailuresForSwitch = 1
        vm.groupFailoverPolicies = ["A": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: guardProfile.id)]

        let scheduler = ProbeScheduler(client: api, config: .init(), profiles: [guardProfile], starredNodes: ["a0", "a1"])
        _ = await scheduler.probeNode("a0", profile: guardProfile)
        _ = await scheduler.probeNode("a1", profile: guardProfile)
        vm.installTestConnection(client: api, snapshot: snapshot, selectedGroupName: "A", scheduler: scheduler)

        let evalTask = Task {
            await vm.testEvaluateGuardedGroup(
                "A",
                preTickNode: "a0",
                probedNodesByProfile: [guardProfile.id: Set(["a0", "a1"])]
            )
        }
        await api.waitForFetch(1)

        // Pause while preflight GET is blocked.
        vm.toggleProbingPaused()
        XCTAssertTrue(vm.isProbingPaused)

        await api.releaseFetch(1)
        await evalTask.value

        let selects = await api.recordedSelectCalls()
        XCTAssertTrue(selects.isEmpty, "Paused guard must not emit PUT after preflight completes")
        let controllerNode = await api.currentSnapshot().groups["A"]?.now
        XCTAssertEqual(controllerNode, "a0")
        XCTAssertNil(vm.lastAutoSwitchAtByGroup["A"])
    }

    func testTogglingAutoSwitchPreservesDisabledSavedProbeScopeId() {
        let snapshot = makeSnapshot()
        let vm = makeVM(api: ControllableMockMihomoAPI(snapshot: snapshot), snapshot: snapshot, selected: Self.longGroup)
        let profileId = vm.enabledProfiles[0].id
        var disabledProfile = vm.enabledProfiles[0]
        disabledProfile.isEnabled = false
        vm.profiles = [disabledProfile]
        vm.groupFailoverPolicies = [
            Self.longGroup: GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: profileId)
        ]

        vm.setGroupAutoSwitch(false, forGroup: Self.longGroup)
        XCTAssertEqual(vm.groupFailoverPolicies[Self.longGroup]?.probeScopeId, profileId)
        XCTAssertEqual(vm.groupFailoverPolicies[Self.longGroup]?.autoSwitchEnabled, false)

        vm.setGroupAutoSwitch(true, forGroup: Self.longGroup)
        XCTAssertEqual(vm.groupFailoverPolicies[Self.longGroup]?.probeScopeId, profileId)
        XCTAssertEqual(vm.groupFailoverPolicies[Self.longGroup]?.autoSwitchEnabled, true)
    }

    func testDisconnectedRefreshDeduplicatesWithoutFlashingConnecting() async {
        let vm = ClashPulseViewModel(settingsStore: SettingsStore(userDefaults: InMemoryDefaults()))
        vm.profiles = []
        vm.isProbingPaused = true

        // Trigger invalid override -> auth/config disconnected state with allowsAutoRetry == false.
        _ = await vm.applyControllerOverride(ControllerOverride(mode: .unixSocket, unixSocketPath: "/tmp/clashpulse-missing-\(UUID().uuidString).sock"))
        guard case .disconnected = vm.connectionState else {
            return XCTFail("Expected disconnected state")
        }

        // Calling refreshNow while disconnected uses silent retry path (never switches to .connecting).
        let refreshTask = Task { await vm.refreshNow() }
        try? await Task.sleep(nanoseconds: 5_000_000)
        if case .connecting = vm.connectionState {
            XCTFail("Disconnected refresh must stay silent without flashing .connecting")
        }
        await refreshTask.value
        guard case .disconnected = vm.connectionState else {
            return XCTFail("Expected disconnected state after failed retry")
        }
    }

    func testStaleBoundGroupReportsFallbackAndCanBeCleared() {
        let snapshot = makeSnapshot()
        let vm = makeVM(api: ControllableMockMihomoAPI(snapshot: snapshot), snapshot: snapshot, selected: "A")
        var profile = ProbeProfile.defaultPresets[0]
        profile.boundGroupName = "AUTO" // read-only group -> invalid override, falls back to main group A
        vm.profiles = [profile]
        vm.viewMode = .profile(profile.id)

        XCTAssertFalse(vm.isUsingBoundGroupOverride)
        XCTAssertTrue(vm.isUsingStaleBoundGroupFallback)
        XCTAssertEqual(vm.activeProfileSavedBoundGroupName, "AUTO")
        XCTAssertEqual(vm.effectiveGroupName, "A")

        vm.setActiveProfileBoundGroup(nil)
        XCTAssertFalse(vm.isUsingStaleBoundGroupFallback)
        XCTAssertNil(vm.activeProfileSavedBoundGroupName)
    }

    func testOffscreen396ptPopoverStaysCompactWithLongGroupAndProfileNames() {
        let snapshot = makeSnapshot()
        let vm = makeVM(api: ControllableMockMihomoAPI(snapshot: snapshot), snapshot: snapshot, selected: Self.longGroup)
        var profile = ProbeProfile.defaultPresets[0]
        profile.boundGroupName = Self.longGroup
        var second = ProbeProfile.defaultPresets[1]
        second.name = String(repeating: "诊断场景", count: 16)
        vm.profiles = [profile, second]
        vm.starredNodes = [Self.longNode]
        vm.groupFailoverPolicies = [Self.longGroup: GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "deleted")]
        vm.viewMode = .profile(profile.id)
        vm.toast = nil

        let staleMetric = NodeProfileMetrics(
            nodeName: Self.longNode,
            profileId: profile.id,
            p50Ms: 27,
            p95Ms: 31,
            jitterMs: 4,
            successRate: 1,
            consecutiveTrailingFailures: 0,
            healthScore: 94,
            healthLevel: .good,
            recentSamples: [ProbeSample(timestamp: Date(timeIntervalSinceNow: -1000), latencyMs: 27)]
        )
        let freshMetric = NodeProfileMetrics(
            nodeName: Self.longNode,
            profileId: second.id,
            p50Ms: 31,
            p95Ms: 39,
            jitterMs: 8,
            successRate: 1,
            consecutiveTrailingFailures: 0,
            healthScore: 87,
            healthLevel: .good,
            recentSamples: [ProbeSample(latencyMs: 31)]
        )
        let summary = NodeOverallSummary(
            nodeName: Self.longNode,
            overallScore: 87,
            overallLevel: .good,
            perProfileMetrics: [profile.id: staleMetric, second.id: freshMetric],
            bottleneckProfileId: second.id
        )
        vm.testSetMetrics([staleMetric], overallSummary: summary)

        let boundHosting = NSHostingView(rootView: PopoverRootView(viewModel: vm).preferredColorScheme(.light))
        let boundSize = boundHosting.fittingSize
        let diagLong = NSHostingView(rootView: DiagnosisCardView(viewModel: vm).frame(width: 372)).fittingSize
        XCTAssertLessThanOrEqual(boundSize.width, 397, "Bound popover width overflowed: \(boundSize)")
        XCTAssertLessThan(boundSize.height, 660, "Bound popover height blew up: \(boundSize)")

        // Compare against a short-name baseline to confirm long names don't inflate height multi-line.
        let baselineVM = makeVM(api: ControllableMockMihomoAPI(snapshot: snapshot), snapshot: snapshot, selected: "A")
        var shortProfile = ProbeProfile.defaultPresets[0]
        shortProfile.boundGroupName = "A"
        baselineVM.profiles = [shortProfile]
        baselineVM.starredNodes = ["a0"]
        baselineVM.groupFailoverPolicies = ["A": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "deleted")]
        baselineVM.viewMode = .profile(shortProfile.id)
        baselineVM.toast = nil
        let baselineMetric = NodeProfileMetrics(
            nodeName: "a0",
            profileId: shortProfile.id,
            p50Ms: 27,
            p95Ms: 31,
            jitterMs: 4,
            successRate: 1,
            consecutiveTrailingFailures: 0,
            healthScore: 94,
            healthLevel: .good,
            recentSamples: [ProbeSample(timestamp: Date(timeIntervalSinceNow: -1000), latencyMs: 27)]
        )
        let baselineSummary = NodeOverallSummary(
            nodeName: "a0",
            overallScore: 87,
            overallLevel: .good,
            perProfileMetrics: [shortProfile.id: baselineMetric],
            bottleneckProfileId: shortProfile.id
        )
        baselineVM.testSetMetrics([baselineMetric], overallSummary: baselineSummary)
        let baselineSize = NSHostingView(rootView: PopoverRootView(viewModel: baselineVM).preferredColorScheme(.light)).fittingSize
        let diagBase = NSHostingView(rootView: DiagnosisCardView(viewModel: baselineVM).frame(width: 372)).fittingSize
        XCTAssertLessThanOrEqual(
            boundSize.height,
            baselineSize.height + 24,
            "Long group/profile names inflated height: long=\(boundSize) (diag=\(diagLong)), baseline=\(baselineSize) (diag=\(diagBase))"
        )

        vm.viewMode = .overall
        vm.isProbingPaused = false
        let overallHosting = NSHostingView(rootView: PopoverRootView(viewModel: vm).preferredColorScheme(.light))
        let overallSize = overallHosting.fittingSize
        XCTAssertLessThanOrEqual(overallSize.width, 397, "Overall popover width overflowed: \(overallSize)")
        XCTAssertLessThan(overallSize.height, 660, "Overall popover height blew up: \(overallSize)")
    }

    func testLateReadBackDoesNotResurrectDeletedGroupOrRestoreBoundOverride() async {
        let snapshot = makeSnapshot()
        let api = ControllableMockMihomoAPI(snapshot: snapshot, blockedFetches: [1])
        let vm = makeVM(api: api, snapshot: snapshot, selected: "A")
        var profile = vm.enabledProfiles[0]
        profile.boundGroupName = "B"
        vm.profiles = [profile]
        vm.viewMode = .profile(profile.id)

        // Start switch on A; its read-back (#1) captures snapshot containing B and blocks.
        let switchA = Task { await vm.selectNode("a1", inGroup: "A") }
        await api.waitForFetch(1)

        // Controller deletes B; newer refresh observes deletion and falls back to main group A.
        await api.dropGroup("B")
        await vm.refreshNow()
        XCTAssertNil(vm.testLatestSnapshot?.groups["B"])
        XCTAssertTrue(vm.isUsingStaleBoundGroupFallback)
        XCTAssertFalse(vm.isUsingBoundGroupOverride)
        XCTAssertEqual(vm.effectiveGroupName, "A")

        // Late read-back for A arrives still carrying B -> must NOT resurrect B or re-bind override.
        await api.releaseFetch(1)
        let outcomeA = await switchA.value
        guard case .confirmed = outcomeA else {
            return XCTFail("Expected A confirmed, got \(outcomeA)")
        }
        XCTAssertNil(vm.testLatestSnapshot?.groups["B"])
        XCTAssertTrue(vm.isUsingStaleBoundGroupFallback)
        XCTAssertFalse(vm.isUsingBoundGroupOverride)
        XCTAssertEqual(vm.effectiveGroupName, "A")

        // Selecting a node in deleted group B must be rejected without sending PUT.
        let selectsBefore = await api.recordedSelectCalls().filter { $0.group == "B" }.count
        let deletedSwitch = await vm.selectNode("b1", inGroup: "B")
        guard case .rejected(.groupUnavailable) = deletedSwitch else {
            return XCTFail("Expected groupUnavailable for deleted group B, got \(deletedSwitch)")
        }
        let selectsAfter = await api.recordedSelectCalls().filter { $0.group == "B" }.count
        XCTAssertEqual(selectsBefore, selectsAfter)
    }

    func testShorteningProbeIntervalWhilePausedImmediatelyMarksNowStaleSample() async {
        let snapshot = makeSnapshot()
        let api = ControllableMockMihomoAPI(snapshot: snapshot)
        let vm = makeVM(api: api, snapshot: snapshot, selected: "A")
        let profileId = vm.enabledProfiles[0].id
        vm.viewMode = .profile(profileId)
        vm.profiles = [vm.enabledProfiles[0]]
        vm.setProbeInterval(60) // threshold 270s (1 profile)

        func makeSample(age: TimeInterval) -> NodeProfileMetrics {
            NodeProfileMetrics(
                nodeName: "a0",
                profileId: profileId,
                p50Ms: 27,
                p95Ms: 31,
                jitterMs: 4,
                successRate: 1,
                consecutiveTrailingFailures: 0,
                healthScore: 94,
                healthLevel: .good,
                recentSamples: [ProbeSample(timestamp: Date(timeIntervalSinceNow: -age), latencyMs: 27)]
            )
        }
        func makeSummary(_ m: NodeProfileMetrics) -> NodeOverallSummary {
            NodeOverallSummary(nodeName: "a0", overallScore: 94, overallLevel: .good, perProfileMetrics: [m.profileId: m], bottleneckProfileId: nil)
        }

        // Part 1: already past 135s when interval shortens from 60s to 5s.
        let crossing = makeSample(age: 134.85)
        vm.testSetBoundaryState(profileMetrics: [crossing], overallSummary: makeSummary(crossing))
        XCTAssertFalse(vm.profileFreshness(for: crossing).isStale)
        try? await Task.sleep(for: .milliseconds(240))
        vm.setProbeInterval(5) // new threshold = 135s; sample is now >135s old
        XCTAssertTrue(vm.profileFreshness(for: crossing).isStale, "Shortening interval must immediately update popoverReferenceDate")

        // Part 2: still fresh immediately after shortening, then transitions via rescheduled boundary task.
        vm.setProbeInterval(60)
        let upcoming = makeSample(age: 134.45)
        vm.testSetBoundaryState(profileMetrics: [upcoming], overallSummary: makeSummary(upcoming))
        vm.setProbeInterval(5)
        XCTAssertFalse(vm.profileFreshness(for: upcoming).isStale)
        try? await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(vm.profileFreshness(for: upcoming).isStale, "Boundary task must flip freshness once new threshold passes")

        let fetches = await api.recordedFetchCount()
        XCTAssertEqual(fetches, 0)
        vm.onPopoverDisappear()
    }

    func testDisablingOrDeletingEnabledProfileWhilePausedImmediatelyRecomputesFreshness() {
        let snapshot = makeSnapshot()
        let api = ControllableMockMihomoAPI(snapshot: snapshot)
        let p1 = ProbeProfile(id: "p1", name: "P1", url: "https://example.com/1", isEnabled: true)
        let p2 = ProbeProfile(id: "p2", name: "P2", url: "https://example.com/2", isEnabled: true)
        let p3 = ProbeProfile(id: "p3", name: "P3", url: "https://example.com/3", isEnabled: true)
        let pCustom = ProbeProfile.custom(id: "c4", name: "C4", url: "https://example.com/4", isEnabled: true)
        let sample = NodeProfileMetrics(
            nodeName: "a0",
            profileId: p1.id,
            p50Ms: 27,
            p95Ms: 31,
            jitterMs: 4,
            successRate: 1,
            consecutiveTrailingFailures: 0,
            healthScore: 94,
            healthLevel: .good,
            recentSamples: [ProbeSample(timestamp: Date(timeIntervalSinceNow: -280), latencyMs: 27)]
        )
        let summary = NodeOverallSummary(nodeName: "a0", overallScore: 94, overallLevel: .good, perProfileMetrics: [p1.id: sample], bottleneckProfileId: nil)

        let store = SettingsStore(userDefaults: InMemoryDefaults())
        store.probeProfiles = [p1, p2, p3, pCustom]
        let syncedVM = ClashPulseViewModel(settingsStore: store)
        syncedVM.isProbingPaused = true
        syncedVM.installTestConnection(client: api, snapshot: snapshot, selectedGroupName: "A")
        syncedVM.viewMode = .profile(p1.id)
        syncedVM.setProbeInterval(60) // 4 enabled * 60s = 240s -> *1.5 = 360s threshold
        syncedVM.testSetBoundaryState(profileMetrics: [sample], overallSummary: summary)
        XCTAssertEqual(syncedVM.sampleStaleThresholdSeconds, 360)
        XCTAssertFalse(syncedVM.profileFreshness(for: sample).isStale)

        // Disabling p2 drops 4 -> 3 enabled profiles (threshold 360s -> 270s); 280s sample becomes stale immediately.
        syncedVM.toggleProfileEnabled(id: p2.id)
        XCTAssertEqual(syncedVM.sampleStaleThresholdSeconds, 270)
        XCTAssertTrue(syncedVM.profileFreshness(for: sample).isStale)

        // Re-enabling p2 restores threshold 360s -> fresh again.
        syncedVM.toggleProfileEnabled(id: p2.id)
        XCTAssertEqual(syncedVM.sampleStaleThresholdSeconds, 360)
        XCTAssertFalse(syncedVM.profileFreshness(for: sample).isStale)

        // Deleting enabled custom profile c4 drops 4 -> 3 enabled (threshold 270s) -> stale immediately.
        syncedVM.deleteProfile(id: pCustom.id)
        XCTAssertEqual(syncedVM.sampleStaleThresholdSeconds, 270)
        XCTAssertTrue(syncedVM.profileFreshness(for: sample).isStale)

        // Crossing 270s while paused, then disabling an enabled profile updates reference time atomically.
        let boundaryStore = SettingsStore(userDefaults: InMemoryDefaults())
        boundaryStore.probeProfiles = [p1, p2, p3, pCustom]
        let boundaryVM = ClashPulseViewModel(settingsStore: boundaryStore)
        boundaryVM.isProbingPaused = true
        boundaryVM.installTestConnection(client: api, snapshot: snapshot, selectedGroupName: "A")
        boundaryVM.viewMode = .profile(p1.id)
        boundaryVM.setProbeInterval(60)
        let crossingSample = NodeProfileMetrics(
            nodeName: "a0",
            profileId: p1.id,
            p50Ms: 27,
            p95Ms: 31,
            jitterMs: 4,
            successRate: 1,
            consecutiveTrailingFailures: 0,
            healthScore: 94,
            healthLevel: .good,
            recentSamples: [ProbeSample(timestamp: Date(timeIntervalSinceNow: -269.85), latencyMs: 27)]
        )
        let crossingSummary = NodeOverallSummary(nodeName: "a0", overallScore: 94, overallLevel: .good, perProfileMetrics: [p1.id: crossingSample], bottleneckProfileId: nil)
        boundaryVM.testSetBoundaryState(profileMetrics: [crossingSample], overallSummary: crossingSummary)
        XCTAssertFalse(boundaryVM.profileFreshness(for: crossingSample).isStale)
        Thread.sleep(forTimeInterval: 0.25)
        boundaryVM.toggleProfileEnabled(id: p2.id) // 360s -> 270s while real sample age > 270s
        XCTAssertEqual(boundaryVM.sampleStaleThresholdSeconds, 270)
        XCTAssertTrue(boundaryVM.profileFreshness(for: crossingSample).isStale)

        syncedVM.onPopoverDisappear()
        boundaryVM.onPopoverDisappear()
    }
}
