import XCTest
@testable import ClashPulseCore

private actor MockSwitchMihomoClient: MihomoAPI {
    enum WriteBehavior: Sendable {
        case succeed
        case fail(String)
        case waitThenSucceed(CheckedContinuation<Void, Never>)
    }

    enum FetchBehavior: Sendable {
        case snapshot(ProxiesSnapshot)
        case fail(String)
        case waitThenSnapshot(ProxiesSnapshot)
    }

    private(set) var selectCalls: [(group: String, proxyName: String)] = []
    private(set) var fetchCount: Int = 0
    private var defaultSnapshot: ProxiesSnapshot
    private var writeErrorByGroup: [String: String] = [:]
    private var fetchError: String?
    private var overrideNowByGroup: [String: String?] = [:]
    private var selectHook: (@Sendable (String, String) async -> Void)?
    private var fetchHook: (@Sendable () async -> Void)?

    init(snapshot: ProxiesSnapshot) {
        self.defaultSnapshot = snapshot
    }

    func setWriteError(_ message: String?, forGroup group: String) {
        writeErrorByGroup[group] = message
    }

    func setFetchError(_ message: String?) {
        fetchError = message
    }

    func setOverrideNow(_ now: String?, forGroup group: String) {
        overrideNowByGroup[group] = now
    }

    func setSelectHook(_ hook: (@Sendable (String, String) async -> Void)?) {
        selectHook = hook
    }

    func setFetchHook(_ hook: (@Sendable () async -> Void)?) {
        fetchHook = hook
    }

    func recordedSelectCalls() -> [(group: String, proxyName: String)] {
        selectCalls
    }

    func recordedFetchCount() -> Int {
        fetchCount
    }

    func fetchVersion() async throws -> MihomoVersion {
        MihomoVersion(version: "1.19.0")
    }

    func fetchProxies() async throws -> ProxiesSnapshot {
        fetchCount += 1
        if let fetchHook {
            await fetchHook()
        }
        if let fetchError {
            throw MihomoClientError.connectionFailed(fetchError)
        }
        if overrideNowByGroup.isEmpty {
            return defaultSnapshot
        }
        var updatedGroups = defaultSnapshot.groups
        for (groupName, nowOverride) in overrideNowByGroup {
            if let existing = updatedGroups[groupName] {
                updatedGroups[groupName] = ProxyGroup(
                    name: existing.name,
                    type: existing.type,
                    now: nowOverride,
                    all: existing.all,
                    hidden: existing.hidden,
                    icon: existing.icon
                )
            }
        }
        return ProxiesSnapshot(nodes: defaultSnapshot.nodes, groups: updatedGroups)
    }

    func testDelay(proxyName: String, url: String, timeoutMs: Int) async throws -> Int {
        50
    }

    func selectProxy(group: String, proxyName: String) async throws {
        selectCalls.append((group: group, proxyName: proxyName))
        if let selectHook {
            await selectHook(group, proxyName)
        }
        if let error = writeErrorByGroup[group] {
            throw MihomoClientError.httpError(statusCode: 500, message: error)
        }
        if overrideNowByGroup[group] == nil, let existing = defaultSnapshot.groups[group] {
            var updatedGroups = defaultSnapshot.groups
            updatedGroups[group] = ProxyGroup(
                name: existing.name,
                type: existing.type,
                now: proxyName,
                all: existing.all,
                hidden: existing.hidden,
                icon: existing.icon
            )
            defaultSnapshot = ProxiesSnapshot(nodes: defaultSnapshot.nodes, groups: updatedGroups)
        }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor GenerationBox {
    private var value: UInt64

    init(_ initial: UInt64) {
        self.value = initial
    }

    func get() -> UInt64 {
        value
    }

    func set(_ newValue: UInt64) {
        value = newValue
    }
}

final class NodeSwitchCoordinatorTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeSnapshot(
        proxyNow: String = "HK-01",
        aiNow: String = "US-01",
        autoNow: String = "SG-01"
    ) -> ProxiesSnapshot {
        let nodes: [String: ProxyNode] = [
            "HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks"),
            "SG-01": ProxyNode(name: "SG-01", type: "Shadowsocks"),
            "JP-01": ProxyNode(name: "JP-01", type: "Shadowsocks"),
            "US-01": ProxyNode(name: "US-01", type: "Shadowsocks")
        ]
        let groups: [String: ProxyGroup] = [
            "PROXY": ProxyGroup(name: "PROXY", type: "Selector", now: proxyNow, all: ["HK-01", "SG-01", "JP-01"]),
            "AI": ProxyGroup(name: "AI", type: "Selector", now: aiNow, all: ["US-01", "SG-01", "JP-01"]),
            "AUTO": ProxyGroup(name: "AUTO", type: "URLTest", now: autoNow, all: ["SG-01", "JP-01"])
        ]
        return ProxiesSnapshot(nodes: nodes, groups: groups)
    }

    func testLocalRejectionsSendZeroWriteRequests() {
        var machine = NodeSwitchStateMachine()
        let snapshot = makeSnapshot()

        XCTAssertEqual(
            machine.beginSwitch(groupName: "MISSING", targetNode: "SG-01", currentSnapshot: snapshot, trigger: .manual, connectionGeneration: 1),
            .failure(.groupUnavailable)
        )
        XCTAssertEqual(
            machine.beginSwitch(groupName: "AUTO", targetNode: "JP-01", currentSnapshot: snapshot, trigger: .manual, connectionGeneration: 1),
            .failure(.readOnlyGroup)
        )
        XCTAssertEqual(
            machine.beginSwitch(groupName: "PROXY", targetNode: "HK-01", currentSnapshot: snapshot, trigger: .manual, connectionGeneration: 1),
            .failure(.alreadyCurrent(nodeName: "HK-01"))
        )
        XCTAssertTrue(machine.inFlightByGroup.isEmpty)
    }

    func testExecutorCoversAllFourWriteAndReadBackStates() async {
        let initial = makeSnapshot(proxyNow: "HK-01")

        // 1. writeFailed
        let failWriteClient = MockSwitchMihomoClient(snapshot: initial)
        await failWriteClient.setWriteError("controller down", forGroup: "PROXY")
        let writeOutcome = await NodeSwitchExecutor.performWriteAndReadBack(
            client: failWriteClient,
            groupName: "PROXY",
            targetNode: "SG-01",
            isGenerationCurrent: { true }
        )
        guard case .writeFailed(let writeMsg) = writeOutcome else {
            return XCTFail("Expected writeFailed, got \(writeOutcome)")
        }
        XCTAssertTrue(writeMsg.contains("controller down"))
        let failWriteFetches = await failWriteClient.recordedFetchCount()
        XCTAssertEqual(failWriteFetches, 0)

        // 2. confirmed
        let confirmClient = MockSwitchMihomoClient(snapshot: initial)
        let confirmOutcome = await NodeSwitchExecutor.performWriteAndReadBack(
            client: confirmClient,
            groupName: "PROXY",
            targetNode: "SG-01",
            isGenerationCurrent: { true }
        )
        guard case .confirmed(let confirmedSnapshot, "SG-01", _) = confirmOutcome else {
            return XCTFail("Expected confirmed, got \(confirmOutcome)")
        }
        XCTAssertEqual(confirmedSnapshot.groups["PROXY"]?.now, "SG-01")

        // 3. readBackMismatch
        let mismatchClient = MockSwitchMihomoClient(snapshot: initial)
        await mismatchClient.setOverrideNow("HK-01", forGroup: "PROXY")
        let mismatchOutcome = await NodeSwitchExecutor.performWriteAndReadBack(
            client: mismatchClient,
            groupName: "PROXY",
            targetNode: "SG-01",
            isGenerationCurrent: { true }
        )
        guard case .readBackMismatch(let mismatchSnapshot, "SG-01", "HK-01", _) = mismatchOutcome else {
            return XCTFail("Expected readBackMismatch, got \(mismatchOutcome)")
        }
        XCTAssertEqual(mismatchSnapshot.groups["PROXY"]?.now, "HK-01")

        // 4. readBackFailed
        let readBackFailClient = MockSwitchMihomoClient(snapshot: initial)
        await readBackFailClient.setFetchError("socket reset")
        let readBackOutcome = await NodeSwitchExecutor.performWriteAndReadBack(
            client: readBackFailClient,
            groupName: "PROXY",
            targetNode: "SG-01",
            isGenerationCurrent: { true }
        )
        guard case .readBackFailed("SG-01", let readBackMsg, _) = readBackOutcome else {
            return XCTFail("Expected readBackFailed, got \(readBackOutcome)")
        }
        XCTAssertTrue(readBackMsg.contains("socket reset"))
    }

    func testPerGroupDeduplicationAllowsCrossGroupConcurrency() async {
        var machine = NodeSwitchStateMachine()
        let snapshot = makeSnapshot(proxyNow: "HK-01", aiNow: "US-01")

        guard case .success(let proxyFlight) = machine.beginSwitch(
            groupName: "PROXY",
            targetNode: "SG-01",
            currentSnapshot: snapshot,
            trigger: .manual,
            connectionGeneration: 1
        ) else {
            return XCTFail("Expected PROXY flight to begin")
        }

        // Duplicate manual or auto switch on PROXY is blocked.
        XCTAssertEqual(
            machine.beginSwitch(
                groupName: "PROXY",
                targetNode: "JP-01",
                currentSnapshot: snapshot,
                trigger: .manual,
                connectionGeneration: 1
            ),
            .failure(.switchInProgress(groupName: "PROXY", activeTargetNode: "SG-01"))
        )
        XCTAssertEqual(
            machine.beginSwitch(
                groupName: "PROXY",
                targetNode: "JP-01",
                currentSnapshot: snapshot,
                trigger: .auto(viewScope: "overall"),
                connectionGeneration: 1
            ),
            .failure(.switchInProgress(groupName: "PROXY", activeTargetNode: "SG-01"))
        )

        // Independent switch on AI proceeds concurrently.
        guard case .success(let aiFlight) = machine.beginSwitch(
            groupName: "AI",
            targetNode: "JP-01",
            currentSnapshot: snapshot,
            trigger: .auto(viewScope: "profile:preset.openai"),
            connectionGeneration: 1
        ) else {
            return XCTFail("Expected AI flight to proceed concurrently")
        }

        XCTAssertEqual(machine.switchingNodeByGroup, ["PROXY": "SG-01", "AI": "JP-01"])

        // Finishing AI does not release PROXY.
        machine.finishSwitch(aiFlight)
        XCTAssertEqual(machine.switchingNodeByGroup, ["PROXY": "SG-01"])

        // Stale token cannot release PROXY.
        let staleFlight = InFlightNodeSwitch(
            groupName: "PROXY",
            targetNode: "SG-01",
            trigger: .manual,
            connectionGeneration: 1,
            token: proxyFlight.token + 99
        )
        machine.finishSwitch(staleFlight)
        XCTAssertTrue(machine.isSwitching(group: "PROXY"))

        machine.finishSwitch(proxyFlight)
        XCTAssertTrue(machine.switchingNodeByGroup.isEmpty)
    }

    func testPendingAutoSwitchReconcilesTargetOnceAndEngagesCooldownAtInitiatedAt() {
        var machine = NodeSwitchStateMachine()
        var failover = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: false, cooldownSeconds: 300)
        )

        let initiatedAt = baseDate
        machine.recordPendingAutoSwitch(
            groupName: "PROXY",
            fromNode: "HK-01",
            targetNode: "SG-01",
            viewScope: "overall",
            connectionGeneration: 3,
            at: initiatedAt
        )

        // Duplicate auto-switch on PROXY is blocked, while AI remains unaffected.
        let initialSnapshot = makeSnapshot(proxyNow: "HK-01", aiNow: "US-01")
        XCTAssertEqual(
            machine.beginSwitch(
                groupName: "PROXY",
                targetNode: "JP-01",
                currentSnapshot: initialSnapshot,
                trigger: .auto(viewScope: "overall"),
                connectionGeneration: 3
            ),
            .failure(.pendingAutoSwitchReconciliation(groupName: "PROXY", targetNode: "SG-01"))
        )
        guard case .success = machine.beginSwitch(
            groupName: "AI",
            targetNode: "JP-01",
            currentSnapshot: initialSnapshot,
            trigger: .auto(viewScope: "profile:preset.openai"),
            connectionGeneration: 3
        ) else {
            return XCTFail("Expected AI auto switch to remain unblocked by PROXY pending state")
        }

        // Next healthy snapshot shows PROXY at target SG-01 -> single-shot confirmedRecordCooldown.
        let reconciledSnapshot = makeSnapshot(proxyNow: "SG-01")
        let resolutions = machine.reconcilePendingAutoSwitches(
            with: reconciledSnapshot,
            connectionGeneration: 3,
            maxPendingAgeSeconds: 300,
            at: initiatedAt.addingTimeInterval(30)
        )
        XCTAssertEqual(resolutions.count, 1)
        guard case .confirmedRecordCooldown(let pending) = resolutions[0] else {
            return XCTFail("Expected confirmedRecordCooldown, got \(resolutions)")
        }
        XCTAssertEqual(pending.initiatedAt, initiatedAt)
        failover.recordAutoSwitchSuccess(
            groupName: pending.groupName,
            to: pending.targetNode,
            viewScope: pending.viewScope,
            at: pending.initiatedAt
        )
        XCTAssertEqual(failover.lastAutoSwitchAt(forGroup: "PROXY"), initiatedAt)

        // Subsequent snapshots emit nothing (single-shot).
        let second = machine.reconcilePendingAutoSwitches(
            with: reconciledSnapshot,
            connectionGeneration: 3,
            maxPendingAgeSeconds: 300,
            at: initiatedAt.addingTimeInterval(60)
        )
        XCTAssertTrue(second.isEmpty)

        // Cooldown anchored at initiatedAt blocks another auto-switch at +150s, allows at +300s.
        let badSG = FailoverNodeSnapshot(nodeName: "SG-01", healthScore: 40, healthLevel: .bad, p95Ms: 1300, slowThresholdMs: 800)
        let goodJP = FailoverNodeSnapshot(nodeName: "JP-01", healthScore: 95, healthLevel: .good, p95Ms: 60, slowThresholdMs: 800)
        for offset in [60.0, 90.0, 120.0, 150.0] {
            let action = failover.evaluate(
                groupName: "PROXY",
                current: badSG,
                candidates: [goodJP],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: initiatedAt.addingTimeInterval(offset)
            )
            XCTAssertEqual(action, .none)
        }
        let afterCooldown = failover.evaluate(
            groupName: "PROXY",
            current: badSG,
            candidates: [goodJP],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: initiatedAt.addingTimeInterval(300)
        )
        guard case .autoSwitch("JP-01", _) = afterCooldown else {
            return XCTFail("Expected autoSwitch once cooldown from initiatedAt expires, got \(afterCooldown)")
        }
    }

    func testPendingAutoSwitchNotAppliedOrExternalNodeResetsStreakWithoutCooldown() {
        var machine = NodeSwitchStateMachine()
        var failover = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: false, cooldownSeconds: 300)
        )
        let badHK = FailoverNodeSnapshot(nodeName: "HK-01", healthScore: 40, healthLevel: .bad, p95Ms: 1300, slowThresholdMs: 800)
        let goodSG = FailoverNodeSnapshot(nodeName: "SG-01", healthScore: 94, healthLevel: .good, p95Ms: 60, slowThresholdMs: 800)

        for offset in [0.0, 30.0, 60.0] {
            _ = failover.evaluate(
                groupName: "PROXY",
                current: badHK,
                candidates: [goodSG],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(offset)
            )
        }
        XCTAssertEqual(failover.consecutiveDegradedCycles(forGroup: "PROXY"), 3)

        // Case A: still on original node HK-01 -> reset streak, no cooldown.
        machine.recordPendingAutoSwitch(
            groupName: "PROXY",
            fromNode: "HK-01",
            targetNode: "SG-01",
            viewScope: "overall",
            connectionGeneration: 1,
            at: baseDate.addingTimeInterval(60)
        )
        let stayedResolutions = machine.reconcilePendingAutoSwitches(
            with: makeSnapshot(proxyNow: "HK-01"),
            connectionGeneration: 1,
            maxPendingAgeSeconds: 300,
            at: baseDate.addingTimeInterval(90)
        )
        guard case .notAppliedResetStreak(let stayedPending, "HK-01") = stayedResolutions.first else {
            return XCTFail("Expected notAppliedResetStreak for HK-01, got \(stayedResolutions)")
        }
        failover.resetStreak(forGroup: stayedPending.groupName)
        XCTAssertEqual(failover.consecutiveDegradedCycles(forGroup: "PROXY"), 0)
        XCTAssertNil(failover.lastAutoSwitchAt(forGroup: "PROXY"))

        // Immediately after reset, next degraded cycle only reaches streak 1 (no instant re-fire).
        XCTAssertEqual(
            failover.evaluate(
                groupName: "PROXY",
                current: badHK,
                candidates: [goodSG],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(90)
            ),
            .none
        )
        XCTAssertEqual(failover.consecutiveDegradedCycles(forGroup: "PROXY"), 1)

        // Case B: external switch moved group to JP-01 -> no cooldown recorded, streak reset.
        machine.recordPendingAutoSwitch(
            groupName: "PROXY",
            fromNode: "HK-01",
            targetNode: "SG-01",
            viewScope: "overall",
            connectionGeneration: 1,
            at: baseDate.addingTimeInterval(120)
        )
        let externalResolutions = machine.reconcilePendingAutoSwitches(
            with: makeSnapshot(proxyNow: "JP-01"),
            connectionGeneration: 1,
            maxPendingAgeSeconds: 300,
            at: baseDate.addingTimeInterval(150)
        )
        guard case .notAppliedResetStreak(_, "JP-01") = externalResolutions.first else {
            return XCTFail("Expected notAppliedResetStreak for JP-01, got \(externalResolutions)")
        }
        XCTAssertNil(failover.lastAutoSwitchAt(forGroup: "PROXY"))
    }

    func testManualSwitchClearsPendingAutoSwitchAndExpiredOrStaleEntriesAreDiscarded() {
        var machine = NodeSwitchStateMachine()
        let snapshot = makeSnapshot(proxyNow: "HK-01")

        // Manual switch on same group clears pending auto-switch before issuing new flight.
        machine.recordPendingAutoSwitch(
            groupName: "PROXY",
            fromNode: "HK-01",
            targetNode: "SG-01",
            viewScope: "overall",
            connectionGeneration: 2,
            at: baseDate
        )
        guard case .success = machine.beginSwitch(
            groupName: "PROXY",
            targetNode: "JP-01",
            currentSnapshot: snapshot,
            trigger: .manual,
            connectionGeneration: 2
        ) else {
            return XCTFail("Expected manual switch to override pending auto-switch")
        }
        XCTAssertFalse(machine.hasPendingAutoSwitch(forGroup: "PROXY"))

        // Expired pending entry is discarded rather than confirming cooldown.
        machine.recordPendingAutoSwitch(
            groupName: "AI",
            fromNode: "US-01",
            targetNode: "SG-01",
            viewScope: "profile:preset.openai",
            connectionGeneration: 2,
            at: baseDate
        )
        let expiredResolutions = machine.reconcilePendingAutoSwitches(
            with: makeSnapshot(aiNow: "SG-01"),
            connectionGeneration: 2,
            maxPendingAgeSeconds: 300,
            at: baseDate.addingTimeInterval(300)
        )
        guard case .discarded = expiredResolutions.first else {
            return XCTFail("Expected expired pending switch to be discarded, got \(expiredResolutions)")
        }

        // Generation change discards old pending and old in-flight entries.
        machine.recordPendingAutoSwitch(
            groupName: "AI",
            fromNode: "US-01",
            targetNode: "SG-01",
            viewScope: "profile:preset.openai",
            connectionGeneration: 2,
            at: baseDate
        )
        machine.invalidateForGenerationChange(newGeneration: 3)
        XCTAssertTrue(machine.inFlightByGroup.isEmpty)
        XCTAssertTrue(machine.pendingAutoSwitchByGroup.isEmpty)
    }

    func testStaleGenerationDuringInFlightWriteOrReadBackReturnsStaleGeneration() async {
        let writeGate = AsyncGate()
        let generation = GenerationBox(1)
        let client = MockSwitchMihomoClient(snapshot: makeSnapshot(proxyNow: "HK-01"))
        await client.setSelectHook { _, _ in
            await writeGate.wait()
        }

        let writeTask = Task {
            await NodeSwitchExecutor.performWriteAndReadBack(
                client: client,
                groupName: "PROXY",
                targetNode: "SG-01",
                isGenerationCurrent: { await generation.get() == 1 }
            )
        }

        // Simulate reconnect bumping generation while PUT is in flight.
        try? await Task.sleep(nanoseconds: 20_000_000)
        await generation.set(2)
        await writeGate.open()

        let writeResult = await writeTask.value
        XCTAssertEqual(writeResult, .staleGeneration)
        let fetchesAfterStaleWrite = await client.recordedFetchCount()
        XCTAssertEqual(fetchesAfterStaleWrite, 0)

        // Now simulate generation bump while read-back fetchProxies is in flight.
        let fetchGate = AsyncGate()
        let gen2 = GenerationBox(10)
        let readBackClient = MockSwitchMihomoClient(snapshot: makeSnapshot(proxyNow: "HK-01"))
        await readBackClient.setFetchHook {
            await fetchGate.wait()
        }

        let readBackTask = Task {
            await NodeSwitchExecutor.performWriteAndReadBack(
                client: readBackClient,
                groupName: "PROXY",
                targetNode: "SG-01",
                isGenerationCurrent: { await gen2.get() == 10 }
            )
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
        await gen2.set(11)
        await fetchGate.open()

        let readBackResult = await readBackTask.value
        XCTAssertEqual(readBackResult, .staleGeneration)
    }

    func testMergeFreshSnapshotDoesNotRollBackNewerConfirmedGroup() {
        var machine = NodeSwitchStateMachine()
        let initial = makeSnapshot(proxyNow: "HK-01", aiNow: "US-01")
        let seqInitial = machine.allocateFetchSequence()
        let appliedInitial = machine.mergeFreshSnapshot(initial, fetchSequence: seqInitial, current: nil)
        XCTAssertEqual(appliedInitial.groups["AI"]?.now, "US-01")

        // Group PROXY write completes and launches fetch A (stale AI=US-01).
        _ = machine.markGroupWriteCompleted(groupName: "PROXY")
        let seqFetchA = machine.allocateFetchSequence()

        // Group AI write completes and fetch B finishes first with AI=JP-01.
        _ = machine.markGroupWriteCompleted(groupName: "AI")
        let seqFetchB = machine.allocateFetchSequence()
        let snapB = makeSnapshot(proxyNow: "SG-01", aiNow: "JP-01")
        let afterB = machine.mergeFreshSnapshot(snapB, fetchSequence: seqFetchB, current: appliedInitial)
        XCTAssertEqual(afterB.groups["PROXY"]?.now, "SG-01")
        XCTAssertEqual(afterB.groups["AI"]?.now, "JP-01")

        // Late fetch A arrives carrying stale AI=US-01 -> must NOT roll back AI from JP-01.
        let snapA = makeSnapshot(proxyNow: "SG-01", aiNow: "US-01")
        let afterLateA = machine.mergeFreshSnapshot(snapA, fetchSequence: seqFetchA, current: afterB)
        XCTAssertEqual(afterLateA.groups["PROXY"]?.now, "SG-01")
        XCTAssertEqual(afterLateA.groups["AI"]?.now, "JP-01")
    }

    func testPendingAutoSwitchIgnoresPreWriteSnapshotsAndReconcilesPostWriteSnapshot() {
        var machine = NodeSwitchStateMachine()
        let initial = makeSnapshot(proxyNow: "HK-01")
        let seq1 = machine.allocateFetchSequence()
        _ = machine.mergeFreshSnapshot(initial, fetchSequence: seq1, current: nil)

        // Pre-PUT refresh allocated seq2.
        let seqPreWriteRefresh = machine.allocateFetchSequence()

        // Auto-switch PUT completes at seq3, read-back fails -> pending anchored at writeCompletedSequence = 3.
        let writeSeq = machine.markGroupWriteCompleted(groupName: "PROXY")
        machine.recordPendingAutoSwitch(
            groupName: "PROXY",
            fromNode: "HK-01",
            targetNode: "SG-01",
            viewScope: "overall",
            connectionGeneration: 1,
            at: baseDate,
            writeCompletedSequence: writeSeq
        )

        // Pre-PUT refresh returns late with HK-01 -> MUST NOT consume pending!
        let lateResolutions = machine.reconcilePendingAutoSwitches(
            with: initial,
            fetchSequence: seqPreWriteRefresh,
            connectionGeneration: 1,
            maxPendingAgeSeconds: 300,
            at: baseDate.addingTimeInterval(5)
        )
        XCTAssertTrue(lateResolutions.isEmpty)
        XCTAssertTrue(machine.hasPendingAutoSwitch(forGroup: "PROXY"))

        // Post-PUT refresh allocated seq4 returns SG-01 -> consumes pending and confirms cooldown once.
        let seqPostWrite = machine.allocateFetchSequence()
        XCTAssertGreaterThan(seqPostWrite, writeSeq)
        let confirmedResolutions = machine.reconcilePendingAutoSwitches(
            with: makeSnapshot(proxyNow: "SG-01"),
            fetchSequence: seqPostWrite,
            connectionGeneration: 1,
            maxPendingAgeSeconds: 300,
            at: baseDate.addingTimeInterval(15)
        )
        guard case .confirmedRecordCooldown(let pending) = confirmedResolutions.first else {
            return XCTFail("Expected confirmedRecordCooldown, got \(confirmedResolutions)")
        }
        XCTAssertEqual(pending.initiatedAt, baseDate)
        XCTAssertFalse(machine.hasPendingAutoSwitch(forGroup: "PROXY"))
    }

    func testInvalidateForGenerationChangeKeepsMonotonicSequenceAndClearsPerGroupMaps() {
        var machine = NodeSwitchStateMachine()
        let seq1 = machine.allocateFetchSequence()
        let writeSeq = machine.markGroupWriteCompleted(groupName: "PROXY")
        let snap = makeSnapshot(proxyNow: "SG-01")
        _ = machine.mergeFreshSnapshot(snap, fetchSequence: writeSeq, current: snap)
        XCTAssertGreaterThan(machine.logicalSequence, seq1)
        XCTAssertFalse(machine.lastWriteCompletedSequenceByGroup.isEmpty)

        let priorLogical = machine.logicalSequence
        machine.invalidateForGenerationChange(newGeneration: 2)
        XCTAssertTrue(machine.lastWriteCompletedSequenceByGroup.isEmpty)
        XCTAssertTrue(machine.lastConfirmedSequenceByGroup.isEmpty)
        XCTAssertEqual(machine.lastAppliedFetchSequence, priorLogical)
        XCTAssertGreaterThan(machine.allocateFetchSequence(), priorLogical)
    }

    func testLateSnapshotDoesNotResurrectDeletedGroupWhileAllowingLaterRecreation() {
        var machine = NodeSwitchStateMachine()
        let initial = makeSnapshot(proxyNow: "HK-01", aiNow: "US-01")
        let seq1 = machine.allocateFetchSequence()
        let applied1 = machine.mergeFreshSnapshot(initial, fetchSequence: seq1, current: nil)
        XCTAssertNotNil(applied1.groups["AI"])

        // Group PROXY write completes and read-back allocates seqLate capturing stale AI.
        _ = machine.markGroupWriteCompleted(groupName: "PROXY")
        let seqLate = machine.allocateFetchSequence()
        let lateSnapWithAI = makeSnapshot(proxyNow: "SG-01", aiNow: "US-01")

        // Newer full snapshot arrives without AI (controller switched PROXY to SG-01 and deleted AI).
        let seqDrop = machine.allocateFetchSequence()
        var droppedGroups = initial.groups.filter { $0.key != "AI" }
        droppedGroups["PROXY"] = ProxyGroup(name: "PROXY", type: "Selector", now: "SG-01", all: ["HK-01", "SG-01", "JP-01"])
        let snapWithoutAI = ProxiesSnapshot(nodes: initial.nodes, groups: droppedGroups)
        let afterDrop = machine.mergeFreshSnapshot(snapWithoutAI, fetchSequence: seqDrop, current: applied1)
        XCTAssertNil(afterDrop.groups["AI"])
        XCTAssertEqual(machine.lastDeletedSequenceByGroup["AI"], seqDrop)

        // Late snapshot arrives containing deleted AI -> MUST NOT resurrect AI.
        let afterLate = machine.mergeFreshSnapshot(lateSnapWithAI, fetchSequence: seqLate, current: afterDrop)
        XCTAssertNil(afterLate.groups["AI"])
        XCTAssertEqual(afterLate.groups["PROXY"]?.now, "SG-01")

        // Later strictly newer snapshot recreates AI -> accepted legitimately.
        let seqRecreate = machine.allocateFetchSequence()
        let recreated = machine.mergeFreshSnapshot(lateSnapWithAI, fetchSequence: seqRecreate, current: afterLate)
        XCTAssertEqual(recreated.groups["AI"]?.now, "US-01")
        XCTAssertNil(machine.lastDeletedSequenceByGroup["AI"])
    }
}
