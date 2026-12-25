import XCTest
@testable import ClashPulseCore

private actor MockMihomoAPI: MihomoAPI {
    private var activeCount = 0
    private(set) var peakConcurrency = 0
    private(set) var delayCalls: [(node: String, url: String)] = []
    private let delayResponses: [String: Int]
    private let failingNodes: Set<String>
    private let sleepNanoseconds: UInt64

    init(
        delayResponses: [String: Int] = [:],
        failingNodes: Set<String> = [],
        sleepNanoseconds: UInt64 = 0
    ) {
        self.delayResponses = delayResponses
        self.failingNodes = failingNodes
        self.sleepNanoseconds = sleepNanoseconds
    }

    func fetchVersion() async throws -> MihomoVersion {
        MihomoVersion(version: "v1.19.mock", meta: true)
    }

    func fetchProxies() async throws -> ProxiesSnapshot {
        ProxiesSnapshot(nodes: [:], groups: [:])
    }

    func testDelay(proxyName: String, url: String, timeoutMs: Int) async throws -> Int {
        activeCount += 1
        if activeCount > peakConcurrency {
            peakConcurrency = activeCount
        }
        delayCalls.append((node: proxyName, url: url))
        defer { activeCount -= 1 }

        if sleepNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: sleepNanoseconds)
        }
        if failingNodes.contains(proxyName) {
            throw MihomoClientError.timeout
        }
        return delayResponses["\(proxyName)|\(url)"] ?? delayResponses[proxyName] ?? 80
    }

    func selectProxy(group: String, proxyName: String) async throws {}

    func resetCalls() {
        delayCalls.removeAll()
        peakConcurrency = 0
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

final class ProbeSchedulerTests: XCTestCase {
    func testSlidingWindowCapAndAgePruning() async {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let mock = MockMihomoAPI(delayResponses: ["JP-01": 75])
        let profile = ProbeProfile.defaultPresets[0]
        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(maxHistorySamples: 60, maxHistoryAgeSeconds: 1800),
            profiles: [profile],
            nowProvider: { clock.now() }
        )

        // Insert 70 samples spaced 10s apart (all within 30 min) -> capped to 60.
        for _ in 0..<70 {
            await scheduler.probeNode("JP-01", profile: profile)
            clock.advance(by: 10)
        }
        let capped = await scheduler.samples(forNode: "JP-01", profileId: profile.id)
        XCTAssertEqual(capped.count, 60)

        // Advance 2000s (> 1800s) -> old samples expire when queried or new sample arrives.
        clock.advance(by: 2000)
        let expired = await scheduler.samples(forNode: "JP-01", profileId: profile.id)
        XCTAssertTrue(expired.isEmpty)

        await scheduler.probeNode("JP-01", profile: profile)
        let fresh = await scheduler.samples(forNode: "JP-01", profileId: profile.id)
        XCTAssertEqual(fresh.count, 1)
    }

    func testBatchProbeRespectsMaxConcurrencyLimit() async {
        let mock = MockMihomoAPI(sleepNanoseconds: 35_000_000)
        let profile = ProbeProfile.defaultPresets[0]
        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(maxConcurrency: 3),
            profiles: [profile]
        )

        let nodes = (1...12).map { "Node-\($0)" }
        let results = await scheduler.probeBatch(nodes: nodes, profile: profile, maxConcurrency: 3)

        XCTAssertEqual(results.count, 12)
        let peak = await mock.peakConcurrency
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertGreaterThanOrEqual(peak, 2)
    }

    func testStarredPoolAndCurrentNodeFiltering() async {
        let mock = MockMihomoAPI()
        let profile = ProbeProfile.defaultPresets[0]
        let scheduler = ProbeScheduler(
            client: mock,
            profiles: [profile],
            starredNodes: ["JP-01", "SG-01"]
        )
        await scheduler.setCurrentNode("HK-03")

        let pool = await scheduler.monitoredPoolNodes()
        XCTAssertEqual(pool, ["HK-03", "JP-01", "SG-01"])

        let results = await scheduler.probeMonitoredPool(profile: profile)
        XCTAssertEqual(Set(results.keys), Set(["HK-03", "JP-01", "SG-01"]))

        await scheduler.toggleStarredNode("JP-01")
        let updatedPool = await scheduler.monitoredPoolNodes()
        XCTAssertEqual(updatedPool, ["HK-03", "SG-01"])
    }

    func testActiveVsBackgroundProfileCadence() async {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let mock = MockMihomoAPI()
        let active = ProbeProfile.defaultPresets[0]
        let background = ProbeProfile.defaultPresets[1]
        var disabled = ProbeProfile.defaultPresets[2]
        disabled.isEnabled = false

        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(
                activeProfileIntervalSeconds: 30,
                backgroundProfileIntervalSeconds: 90
            ),
            profiles: [active, background, disabled],
            starredNodes: ["JP-01"],
            nowProvider: { clock.now() }
        )
        await scheduler.setActiveProfile(id: active.id)

        // Initially both enabled profiles are due.
        let tick0 = await scheduler.runScheduledTick()
        XCTAssertEqual(Set(tick0.keys), Set([active.id, background.id]))

        // At +35s only active profile is due.
        clock.advance(by: 35)
        let tick1 = await scheduler.runScheduledTick()
        XCTAssertEqual(Set(tick1.keys), Set([active.id]))

        // At +95s from start (60s after tick1) both are due again.
        clock.advance(by: 60)
        let tick2 = await scheduler.runScheduledTick()
        XCTAssertEqual(Set(tick2.keys), Set([active.id, background.id]))
    }

    func testMultiProfileAggregationAndRanking() async {
        let p1 = ProbeProfile.defaultPresets[0] // Antigravity
        let p2 = ProbeProfile.defaultPresets[1] // OpenAI
        let mock = MockMihomoAPI(
            delayResponses: [
                "Balanced|\(p1.url)": 90,
                "Balanced|\(p2.url)": 95,
                "Lopsided|\(p1.url)": 60,
                "Lopsided|\(p2.url)": 2200
            ]
        )
        let scheduler = ProbeScheduler(
            client: mock,
            profiles: [p1, p2],
            starredNodes: ["Balanced", "Lopsided"]
        )

        for _ in 0..<5 {
            await scheduler.probeBatch(nodes: ["Balanced", "Lopsided"], profile: p1)
            await scheduler.probeBatch(nodes: ["Balanced", "Lopsided"], profile: p2)
        }

        let ranked = await scheduler.rankedOverall()
        XCTAssertEqual(ranked.map(\.nodeName), ["Balanced", "Lopsided"])
        XCTAssertEqual(ranked.last?.bottleneckProfileId, p2.id)
    }

    func testScanAllNodesExcludesBuiltins() async {
        let mock = MockMihomoAPI()
        let profile = ProbeProfile.defaultPresets[0]
        let scheduler = ProbeScheduler(client: mock, profiles: [profile])
        let snapshot = ProxiesSnapshot(
            nodes: [
                "JP-01": ProxyNode(name: "JP-01", type: "Shadowsocks"),
                "SG-01": ProxyNode(name: "SG-01", type: "Vless"),
                "DIRECT": ProxyNode(name: "DIRECT", type: "Direct"),
                "PASS-RULE": ProxyNode(name: "PASS-RULE", type: "PassRule")
            ],
            groups: [
                "PROXY": ProxyGroup(
                    name: "PROXY",
                    type: "Selector",
                    now: "JP-01",
                    all: ["JP-01", "SG-01", "DIRECT", "REJECT", "PASS-RULE"]
                )
            ]
        )

        let results = await scheduler.scanAllNodes(inGroup: "PROXY", snapshot: snapshot, profile: profile)
        XCTAssertEqual(Set(results.keys), Set(["JP-01", "SG-01"]))
    }

    func testGuardedActiveCadenceOverridesBackgroundInterval() async {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let mock = MockMihomoAPI()
        let p1 = ProbeProfile.defaultPresets[0]
        let p2 = ProbeProfile.defaultPresets[1]
        let p3 = ProbeProfile.defaultPresets[3]

        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(
                activeProfileIntervalSeconds: 30,
                backgroundProfileIntervalSeconds: 90
            ),
            profiles: [p1, p2, p3],
            starredNodes: ["JP-01"],
            nowProvider: { clock.now() }
        )
        await scheduler.setActiveProfile(id: p1.id)

        // Probe all three at t=0.
        let initial = await scheduler.runScheduledTick()
        XCTAssertEqual(Set(initial.keys), Set([p1.id, p2.id, p3.id]))

        // At +35s, guarded cadence elevates p2 to active interval while p3 stays deferred until +90s.
        clock.advance(by: 35)
        let dueAt35 = await scheduler.dueProfiles(
            at: clock.now(),
            activeCadenceProfileIds: [p2.id]
        )
        XCTAssertEqual(Set(dueAt35.map(\.id)), Set([p1.id, p2.id]))

        // At +95s total, p3 is due as well.
        clock.advance(by: 60)
        let dueAt95 = await scheduler.dueProfiles(
            at: clock.now(),
            activeCadenceProfileIds: [p2.id]
        )
        XCTAssertEqual(Set(dueAt95.map(\.id)), Set([p1.id, p2.id, p3.id]))
    }

    func testProbeBatchWithoutRecordingTimestampDoesNotSuppressDueProfiles() async {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableClock(start)
        let mock = MockMihomoAPI(delayResponses: ["JP-01": 65, "SG-01": 90])
        let p1 = ProbeProfile.defaultPresets[0]
        let p2 = ProbeProfile.defaultPresets[1]

        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(
                activeProfileIntervalSeconds: 30,
                backgroundProfileIntervalSeconds: 90
            ),
            profiles: [p1, p2],
            starredNodes: ["JP-01", "SG-01"],
            nowProvider: { clock.now() }
        )

        // Partial ad-hoc probe records sample without setting lastProfileProbeAt.
        let initialPartial = await scheduler.probeBatch(
            nodes: ["JP-01"],
            profile: p1,
            recordProfileTimestamp: false
        )
        XCTAssertEqual(initialPartial.count, 1)
        let jpSamples = await scheduler.samples(forNode: "JP-01", profileId: p1.id)
        XCTAssertEqual(jpSamples.count, 1)
        let p1LastBefore = await scheduler.lastProbeDate(forProfileId: p1.id)
        XCTAssertNil(p1LastBefore)
        let dueInitially = await scheduler.dueProfiles(
            at: clock.now(),
            activeCadenceProfileIds: [p1.id]
        )
        XCTAssertTrue(dueInitially.contains(where: { $0.id == p1.id }))

        // Empty batch with recordProfileTimestamp: false also leaves lastProfileProbeAt nil.
        let emptyResult = await scheduler.probeBatch(
            nodes: [],
            profile: p2,
            recordProfileTimestamp: false
        )
        XCTAssertTrue(emptyResult.isEmpty)
        let p2Last = await scheduler.lastProbeDate(forProfileId: p2.id)
        XCTAssertNil(p2Last)

        // Scheduled tick (recordProfileTimestamp: true) sets lastProfileProbeAt to start.
        _ = await scheduler.probeBatch(
            nodes: ["JP-01", "SG-01"],
            profile: p1,
            recordProfileTimestamp: true
        )
        let recordedAtT0 = await scheduler.lastProbeDate(forProfileId: p1.id)
        XCTAssertEqual(recordedAtT0, start)

        // Advance past active interval and run another partial ad-hoc probe.
        clock.advance(by: 35)
        _ = await scheduler.probeBatch(
            nodes: ["SG-01"],
            profile: p1,
            recordProfileTimestamp: false
        )
        let sgSamples = await scheduler.samples(forNode: "SG-01", profileId: p1.id)
        XCTAssertEqual(sgSamples.count, 2)
        let recordedAfterPartial = await scheduler.lastProbeDate(forProfileId: p1.id)
        XCTAssertEqual(recordedAfterPartial, start)
        let dueAfterPartial = await scheduler.dueProfiles(
            at: clock.now(),
            activeCadenceProfileIds: [p1.id]
        )
        XCTAssertTrue(dueAfterPartial.contains(where: { $0.id == p1.id }))
    }

    func testNextDueDelayAndHasDueProfilesPreventUnnecessaryPolling() async {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableClock(start)
        let mock = MockMihomoAPI(delayResponses: ["JP-01": 60])
        let p1 = ProbeProfile.defaultPresets[0]
        let p2 = ProbeProfile.defaultPresets[1]
        var disabled = ProbeProfile.defaultPresets[2]
        disabled.isEnabled = false

        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(
                activeProfileIntervalSeconds: 30,
                backgroundProfileIntervalSeconds: 90
            ),
            profiles: [p1, p2, disabled],
            starredNodes: ["JP-01"],
            nowProvider: { clock.now() }
        )
        await scheduler.setActiveProfile(id: p1.id)

        // Initially never probed -> due immediately.
        let initialHasDue = await scheduler.hasDueProfiles(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        let initialDelay = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        XCTAssertTrue(initialHasDue)
        XCTAssertEqual(initialDelay, 0)

        // Probe both enabled profiles at t=0.
        _ = await scheduler.probeBatch(nodes: ["JP-01"], profile: p1, recordProfileTimestamp: true)
        _ = await scheduler.probeBatch(nodes: ["JP-01"], profile: p2, recordProfileTimestamp: true)

        let hasDueAt0 = await scheduler.hasDueProfiles(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        let delayAt0 = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        XCTAssertFalse(hasDueAt0)
        XCTAssertEqual(delayAt0, 30.0, accuracy: 0.001)

        // At t+10s, active p1 has 20s left; background p2 has 80s left unless guarded.
        clock.advance(by: 10)
        let hasDueAt10 = await scheduler.hasDueProfiles(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        let delayAt10 = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        let bgDelayAt10 = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            consideredProfileIds: [p2.id],
            at: clock.now()
        )
        let guardedDelayAt10 = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [p2.id],
            consideredProfileIds: [p2.id],
            at: clock.now()
        )
        XCTAssertFalse(hasDueAt10)
        XCTAssertEqual(delayAt10, 20.0, accuracy: 0.001)
        XCTAssertEqual(bgDelayAt10, 80.0, accuracy: 0.001)
        XCTAssertEqual(guardedDelayAt10, 20.0, accuracy: 0.001)

        // At t+30s, p1 is due again.
        clock.advance(by: 20)
        let hasDueAt30 = await scheduler.hasDueProfiles(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        let delayAt30 = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            at: clock.now()
        )
        XCTAssertTrue(hasDueAt30)
        XCTAssertEqual(delayAt30, 0)

        // Empty considered set or disabled-only profile never triggers polling.
        let emptyHasDue = await scheduler.hasDueProfiles(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            consideredProfileIds: [],
            at: clock.now()
        )
        let emptyDelay = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            consideredProfileIds: [],
            at: clock.now()
        )
        let disabledDelay = await scheduler.nextDueDelay(
            activeProfileId: p1.id,
            guardedProfileIds: [],
            consideredProfileIds: [disabled.id],
            at: clock.now()
        )
        XCTAssertFalse(emptyHasDue)
        XCTAssertEqual(emptyDelay, .infinity)
        XCTAssertEqual(disabledDelay, .infinity)
    }

    func testPruneProfilesRemovesDeletedProfileHistoryAndTimestamps() async {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableClock(start)
        let mock = MockMihomoAPI(delayResponses: ["JP-01": 65, "SG-01": 85])
        let p1 = ProbeProfile.defaultPresets[0]
        let custom = ProbeProfile.custom(
            id: "custom.deleted",
            name: "Custom",
            url: "https://example.com"
        )

        let scheduler = ProbeScheduler(
            client: mock,
            config: ProbeSchedulerConfig(maxHistorySamples: 60, maxHistoryAgeSeconds: 600),
            profiles: [p1, custom],
            starredNodes: ["JP-01", "SG-01"],
            nowProvider: { clock.now() }
        )
        await scheduler.setActiveProfile(id: custom.id)
        _ = await scheduler.probeBatch(nodes: ["JP-01", "SG-01"], profile: p1, recordProfileTimestamp: true)
        _ = await scheduler.probeBatch(nodes: ["JP-01"], profile: custom, recordProfileTimestamp: true)

        await scheduler.pruneProfiles(keeping: [p1.id])

        let deletedSamples = await scheduler.samples(forNode: "JP-01", profileId: custom.id)
        let deletedLast = await scheduler.lastProbeDate(forProfileId: custom.id)
        let activeIdAfterPrune = await scheduler.getActiveProfileId()
        let keptSamples = await scheduler.samples(forNode: "JP-01", profileId: p1.id)
        let keptLast = await scheduler.lastProbeDate(forProfileId: p1.id)

        XCTAssertTrue(deletedSamples.isEmpty)
        XCTAssertNil(deletedLast)
        XCTAssertNil(activeIdAfterPrune)
        XCTAssertEqual(keptSamples.count, 1)
        XCTAssertEqual(keptLast, start)

        // Verify updateProfiles automatically prunes deleted profiles' history & timestamps.
        let custom2 = ProbeProfile.custom(
            id: "custom.temp",
            name: "Temp",
            url: "https://example.org"
        )
        await scheduler.updateProfiles([p1, custom2])
        _ = await scheduler.probeBatch(nodes: ["JP-01"], profile: custom2, recordProfileTimestamp: true)
        await scheduler.updateProfiles([p1])

        let tempSamples = await scheduler.samples(forNode: "JP-01", profileId: custom2.id)
        let tempLast = await scheduler.lastProbeDate(forProfileId: custom2.id)
        XCTAssertTrue(tempSamples.isEmpty)
        XCTAssertNil(tempLast)

        // Verify pruneStaleHistory drops removed nodes and expired samples.
        await scheduler.pruneStaleHistory(at: clock.now(), keepingNodes: ["JP-01"])
        let removedNodeSamples = await scheduler.samples(forNode: "SG-01", profileId: p1.id)
        let keptNodeSamples = await scheduler.samples(forNode: "JP-01", profileId: p1.id)
        XCTAssertTrue(removedNodeSamples.isEmpty)
        XCTAssertEqual(keptNodeSamples.count, 1)

        clock.advance(by: 601)
        await scheduler.pruneStaleHistory(at: clock.now())
        let expiredSamples = await scheduler.samples(forNode: "JP-01", profileId: p1.id)
        XCTAssertTrue(expiredSamples.isEmpty)
    }
}
