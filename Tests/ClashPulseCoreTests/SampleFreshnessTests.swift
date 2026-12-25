import XCTest
@testable import ClashPulseCore

private actor StaticDelayMockClient: MihomoAPI {
    private let delayMs: Int

    init(delayMs: Int = 60) {
        self.delayMs = delayMs
    }

    func fetchVersion() async throws -> MihomoVersion {
        MihomoVersion(version: "1.19.0")
    }

    func fetchProxies() async throws -> ProxiesSnapshot {
        ProxiesSnapshot(nodes: [:], groups: [:])
    }

    func testDelay(proxyName: String, url: String, timeoutMs: Int) async throws -> Int {
        delayMs
    }

    func selectProxy(group: String, proxyName: String) async throws {}
}

final class SampleFreshnessTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func metric(
        node: String,
        profileId: String,
        score: Int = 90,
        level: HealthLevel = .good,
        sampleAt: Date?
    ) -> NodeProfileMetrics {
        let samples = sampleAt.map { [ProbeSample.success(latencyMs: 80, at: $0)] } ?? []
        return NodeProfileMetrics(
            nodeName: node,
            profileId: profileId,
            p50Ms: sampleAt == nil ? nil : 80,
            p95Ms: sampleAt == nil ? nil : 90,
            jitterMs: sampleAt == nil ? nil : 5,
            successRate: sampleAt == nil ? 0 : 1,
            consecutiveTrailingFailures: 0,
            healthScore: sampleAt == nil ? 0 : score,
            healthLevel: sampleAt == nil ? .unknown : level,
            recentSamples: samples
        )
    }

    func testAdaptiveStaleThresholdScalesForLowFrequencyAndRoundRobin() {
        // 15s, 1 or 4 profiles: max(90, 15*4)=90 -> 90*1.5 = 135s
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 15, enabledProfileCount: 0), 135)
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 15, enabledProfileCount: 4), 135)

        // 30s, 4 profiles: max(90, 120)=120 -> 120*1.5 = 180s
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 30, enabledProfileCount: 1), 135)
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 30, enabledProfileCount: 4), 180)
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 30, enabledProfileCount: 6), 270)

        // 60s, 4 profiles: max(180, 240)=240 -> 240*1.5 = 360s (does not falsely flag 240s round-robin cycle!)
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 60, enabledProfileCount: 1), 270)
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 60, enabledProfileCount: 4), 360)
        XCTAssertEqual(SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 60, enabledProfileCount: 6), 540)

        XCTAssertEqual(SampleFreshnessEvaluator.thresholdDescription(seconds: 180), "3 分钟")
        XCTAssertEqual(SampleFreshnessEvaluator.thresholdDescription(seconds: 135), "2 分 15 秒")
        XCTAssertEqual(SampleFreshnessEvaluator.thresholdDescription(seconds: 45), "45 秒")
    }

    func testSingleProfileFreshnessHandlesNoDataClockSkewAndBoundary() {
        let threshold: TimeInterval = 180

        let noData = SampleFreshnessEvaluator.evaluateProfile(nil, thresholdSeconds: threshold, at: baseDate)
        XCTAssertEqual(noData.state, .noData)
        XCTAssertNil(noData.latestSampleAt)
        XCTAssertFalse(noData.isStale)

        let unknownMetric = metric(node: "HK-01", profileId: "p1", sampleAt: nil)
        XCTAssertEqual(
            SampleFreshnessEvaluator.evaluateProfile(unknownMetric, thresholdSeconds: threshold, at: baseDate).state,
            .noData
        )

        // Negative clock skew (sample slightly in the future) is treated as fresh.
        let futureMetric = metric(node: "HK-01", profileId: "p1", sampleAt: baseDate.addingTimeInterval(5))
        let futureFreshness = SampleFreshnessEvaluator.evaluateProfile(futureMetric, thresholdSeconds: threshold, at: baseDate)
        XCTAssertEqual(futureFreshness.state, .fresh)
        XCTAssertFalse(futureFreshness.isStale)

        // Just under threshold is fresh.
        let nearBoundary = metric(node: "HK-01", profileId: "p1", sampleAt: baseDate.addingTimeInterval(-179))
        XCTAssertEqual(
            SampleFreshnessEvaluator.evaluateProfile(nearBoundary, thresholdSeconds: threshold, at: baseDate).state,
            .fresh
        )

        // Exact threshold and past threshold are stale.
        let exactBoundary = metric(node: "HK-01", profileId: "p1", sampleAt: baseDate.addingTimeInterval(-180))
        let exactFreshness = SampleFreshnessEvaluator.evaluateProfile(exactBoundary, thresholdSeconds: threshold, at: baseDate)
        XCTAssertEqual(exactFreshness.state, .allStale)
        XCTAssertTrue(exactFreshness.isStale)
        XCTAssertEqual(exactFreshness.latestSampleAt, baseDate.addingTimeInterval(-180))
    }

    func testOverallFreshnessDistinguishesNoDataFreshPartialAndAllStale() {
        let threshold: TimeInterval = 180
        let enabledIds = ["p1", "p2", "p3"]

        // No data
        XCTAssertEqual(
            SampleFreshnessEvaluator.evaluateOverall(nil, enabledProfileIds: enabledIds, thresholdSeconds: threshold, at: baseDate).state,
            .noData
        )

        // Mixed: p1 fresh (-20s), p2 stale (-400s), p3 unknown (excluded from scored total), pDisabled stale (excluded).
        let freshDate = baseDate.addingTimeInterval(-20)
        let staleDate = baseDate.addingTimeInterval(-400)
        let partialSummary = NodeOverallSummary(
            nodeName: "SG-01",
            overallScore: 88,
            overallLevel: .good,
            perProfileMetrics: [
                "p1": metric(node: "SG-01", profileId: "p1", sampleAt: freshDate),
                "p2": metric(node: "SG-01", profileId: "p2", sampleAt: staleDate),
                "p3": metric(node: "SG-01", profileId: "p3", sampleAt: nil),
                "pDisabled": metric(node: "SG-01", profileId: "pDisabled", sampleAt: staleDate)
            ],
            bottleneckProfileId: "p2"
        )
        let partial = SampleFreshnessEvaluator.evaluateOverall(
            partialSummary,
            enabledProfileIds: enabledIds,
            thresholdSeconds: threshold,
            at: baseDate
        )
        XCTAssertEqual(partial.state, .partiallyStale(staleCount: 1, totalScoredCount: 2))
        XCTAssertEqual(partial.staleProfileIds, Set(["p2"]))
        XCTAssertEqual(partial.scoredProfileCount, 2)
        XCTAssertEqual(partial.latestSampleAt, freshDate)
        XCTAssertEqual(partial.oldestScoredSampleAt, staleDate)

        // All stale
        let olderDate = baseDate.addingTimeInterval(-600)
        let allStaleSummary = NodeOverallSummary(
            nodeName: "SG-01",
            overallScore: 88,
            overallLevel: .good,
            perProfileMetrics: [
                "p1": metric(node: "SG-01", profileId: "p1", sampleAt: staleDate),
                "p2": metric(node: "SG-01", profileId: "p2", sampleAt: olderDate)
            ],
            bottleneckProfileId: "p2"
        )
        let allStale = SampleFreshnessEvaluator.evaluateOverall(
            allStaleSummary,
            enabledProfileIds: enabledIds,
            thresholdSeconds: threshold,
            at: baseDate
        )
        XCTAssertEqual(allStale.state, .allStale)
        XCTAssertEqual(allStale.staleProfileIds, Set(["p1", "p2"]))
        XCTAssertEqual(allStale.latestSampleAt, staleDate)
        XCTAssertEqual(allStale.oldestScoredSampleAt, olderDate)

        // Low-frequency 60s x 4 profile scenario: 240s old sample is still fresh under 360s threshold.
        let lowFreqThreshold = SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 60, enabledProfileCount: 4)
        let lowFreqSummary = NodeOverallSummary(
            nodeName: "JP-01",
            overallScore: 92,
            overallLevel: .good,
            perProfileMetrics: [
                "p1": metric(node: "JP-01", profileId: "p1", sampleAt: baseDate.addingTimeInterval(-240))
            ],
            bottleneckProfileId: "p1"
        )
        let lowFreqFreshness = SampleFreshnessEvaluator.evaluateOverall(
            lowFreqSummary,
            enabledProfileIds: ["p1", "p2", "p3", "p4"],
            thresholdSeconds: lowFreqThreshold,
            at: baseDate
        )
        XCTAssertEqual(lowFreqFreshness.state, .fresh)
    }

    func testFreshnessEvaluationDoesNotAlterScoresOrRankingOrder() async {
        final class MutableClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date

            init(_ initial: Date) {
                self.value = initial
            }

            func get() -> Date {
                lock.withLock { value }
            }

            func set(_ date: Date) {
                lock.withLock { value = date }
            }
        }

        let clock = MutableClock(baseDate)
        let profile = ProbeProfile(
            id: "p1",
            name: "OpenAI",
            url: "https://api.openai.com/v1/models",
            slowThresholdMs: 800,
            isEnabled: true
        )
        let scheduler = ProbeScheduler(
            client: StaticDelayMockClient(delayMs: 60),
            profiles: [profile],
            nowProvider: { clock.get() }
        )

        // Probe NodeA early (becomes stale) and NodeB later (stays fresh).
        _ = await scheduler.probeNode("NodeA", profile: profile)
        clock.set(baseDate.addingTimeInterval(250))
        _ = await scheduler.probeNode("NodeB", profile: profile)

        let beforeRanked = await scheduler.rankedOverall(candidateNodes: ["NodeA", "NodeB"])
        let threshold = SampleFreshnessEvaluator.staleThresholdSeconds(probeIntervalSeconds: 30, enabledProfileCount: 1)
        let freshnessA = SampleFreshnessEvaluator.evaluateOverall(
            beforeRanked.first(where: { $0.nodeName == "NodeA" }),
            enabledProfileIds: ["p1"],
            thresholdSeconds: threshold,
            at: clock.get()
        )
        let freshnessB = SampleFreshnessEvaluator.evaluateOverall(
            beforeRanked.first(where: { $0.nodeName == "NodeB" }),
            enabledProfileIds: ["p1"],
            thresholdSeconds: threshold,
            at: clock.get()
        )
        let afterRanked = await scheduler.rankedOverall(candidateNodes: ["NodeA", "NodeB"])

        XCTAssertEqual(freshnessA.state, .allStale)
        XCTAssertEqual(freshnessB.state, .fresh)
        XCTAssertEqual(beforeRanked, afterRanked)
        XCTAssertEqual(beforeRanked.map(\.nodeName), ["NodeA", "NodeB"])
        XCTAssertEqual(beforeRanked[0].overallScore, beforeRanked[1].overallScore)
    }

    func testNextVisualBoundaryDateSelectsEarliestFutureExpiry() {
        let now = baseDate
        let alreadyStale = now.addingTimeInterval(-200)
        let soonStale = now.addingTimeInterval(-150) // expires at +30s with threshold 180s
        let laterStale = now.addingTimeInterval(-60) // expires at +120s

        let expiredCooldown = now.addingTimeInterval(-310)
        let soonCooldown = now.addingTimeInterval(-290) // expires at +10s with cooldown 300s

        let earliest = SampleFreshnessEvaluator.nextVisualBoundaryDate(
            sampleDates: [alreadyStale, soonStale, laterStale],
            staleThresholdSeconds: 180,
            cooldownStartDates: [expiredCooldown, soonCooldown],
            cooldownSeconds: 300,
            at: now
        )
        XCTAssertEqual(earliest, now.addingTimeInterval(10))

        let onlySampleExpiry = SampleFreshnessEvaluator.nextVisualBoundaryDate(
            sampleDates: [alreadyStale, soonStale],
            staleThresholdSeconds: 180,
            cooldownStartDates: [expiredCooldown],
            cooldownSeconds: 300,
            at: now
        )
        XCTAssertEqual(onlySampleExpiry, now.addingTimeInterval(30))

        let noneUpcoming = SampleFreshnessEvaluator.nextVisualBoundaryDate(
            sampleDates: [alreadyStale],
            staleThresholdSeconds: 180,
            cooldownStartDates: [expiredCooldown],
            cooldownSeconds: 300,
            at: now
        )
        XCTAssertNil(noneUpcoming)
    }
}
