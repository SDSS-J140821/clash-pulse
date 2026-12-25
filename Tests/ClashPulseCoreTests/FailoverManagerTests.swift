import XCTest
@testable import ClashPulseCore

final class FailoverManagerTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func snapshot(
        _ name: String,
        score: Int,
        level: HealthLevel,
        p95Ms: Int? = 120,
        slowThresholdMs: Int? = 800,
        trailingFailures: Int = 0
    ) -> FailoverNodeSnapshot {
        FailoverNodeSnapshot(
            nodeName: name,
            healthScore: score,
            healthLevel: level,
            p95Ms: p95Ms,
            slowThresholdMs: slowThresholdMs,
            consecutiveTrailingFailures: trailingFailures
        )
    }

    func testUnknownNodeNeverTriggersAlertOrSwitch() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        let current = snapshot("JP-01", score: 0, level: .unknown, p95Ms: nil)
        let candidate = snapshot("SG-01", score: 96, level: .good, p95Ms: 70)

        for cycle in 0..<5 {
            let action = manager.evaluate(
                current: current,
                candidates: [candidate],
                at: baseDate.addingTimeInterval(Double(cycle * 30))
            )
            XCTAssertEqual(action, .none)
        }
        XCTAssertEqual(manager.consecutiveDegradedCycles, 0)
    }

    func testAlertTriggersOnSecondDegradedCycleAndRespectsCooldown() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: false),
            alertCooldownSeconds: 300
        )
        let bad = snapshot("JP-01", score: 48, level: .bad, p95Ms: 1200)
        let good = snapshot("SG-01", score: 92, level: .good, p95Ms: 80)

        let c1 = manager.evaluate(current: bad, candidates: [good], at: baseDate)
        XCTAssertEqual(c1, .none)

        let c2 = manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(30))
        guard case .alert(let currentNode, let recommendedNode, let reason) = c2 else {
            return XCTFail("Expected alert on 2nd degraded cycle, got \(c2)")
        }
        XCTAssertEqual(currentNode, "JP-01")
        XCTAssertEqual(recommendedNode, "SG-01")
        XCTAssertFalse(reason.isEmpty)

        // Within 300s cooldown: suppressed.
        let c3 = manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(60))
        XCTAssertEqual(c3, .none)
        let c4 = manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(329))
        XCTAssertEqual(c4, .none)

        // At 300s after last alert (t = 330): fires again.
        let c5 = manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(330))
        guard case .alert = c5 else {
            return XCTFail("Expected alert after cooldown elapsed, got \(c5)")
        }
    }

    func testDegradationDetectsConsecutiveFailuresAndSlowP95() {
        // Case A: consecutiveTrailingFailures >= 2 even with artificial score >= 60.
        var failManager = FailoverManager(settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: false))
        let failing = snapshot("US-01", score: 72, level: .bad, p95Ms: 120, slowThresholdMs: 800, trailingFailures: 2)
        let backup = snapshot("SG-01", score: 90, level: .good, p95Ms: 90)

        XCTAssertEqual(failManager.evaluate(current: failing, candidates: [backup], at: baseDate), .none)
        let failAction = failManager.evaluate(current: failing, candidates: [backup], at: baseDate.addingTimeInterval(30))
        guard case .alert(_, let recA, let reasonA) = failAction else {
            return XCTFail("Expected alert for consecutive failures, got \(failAction)")
        }
        XCTAssertEqual(recA, "SG-01")
        XCTAssertTrue(reasonA.contains("连续失败 2 次"))

        // Case B: P95 > slowThresholdMs even with score 70 and 0 trailing failures.
        var slowManager = FailoverManager(settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: false))
        let slowP95 = snapshot("HK-01", score: 70, level: .warn, p95Ms: 950, slowThresholdMs: 800, trailingFailures: 0)

        XCTAssertEqual(slowManager.evaluate(current: slowP95, candidates: [backup], at: baseDate), .none)
        let slowAction = slowManager.evaluate(current: slowP95, candidates: [backup], at: baseDate.addingTimeInterval(30))
        guard case .alert(_, let recB, let reasonB) = slowAction else {
            return XCTFail("Expected alert for P95 over threshold, got \(slowAction)")
        }
        XCTAssertEqual(recB, "SG-01")
        XCTAssertTrue(reasonB.contains("950ms"))
    }

    func testRecoveryResetsConsecutiveDegradedStreak() {
        var manager = FailoverManager(settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true))
        let bad = snapshot("JP-01", score: 45, level: .bad, p95Ms: 1200)
        let healthy = snapshot("JP-01", score: 90, level: .good, p95Ms: 90)
        let backup = snapshot("SG-01", score: 95, level: .good, p95Ms: 60)

        XCTAssertEqual(manager.evaluate(current: bad, candidates: [backup], at: baseDate), .none)
        XCTAssertEqual(manager.consecutiveDegradedCycles, 1)

        XCTAssertEqual(manager.evaluate(current: healthy, candidates: [backup], at: baseDate.addingTimeInterval(30)), .none)
        XCTAssertEqual(manager.consecutiveDegradedCycles, 0)

        XCTAssertEqual(manager.evaluate(current: bad, candidates: [backup], at: baseDate.addingTimeInterval(60)), .none)
        XCTAssertEqual(manager.consecutiveDegradedCycles, 1)
    }

    func testAutoSwitchRequiresFlagAndThreeConsecutiveCycles() {
        let bad = snapshot("JP-01", score: 50, level: .bad, p95Ms: 1100)
        let good = snapshot("SG-01", score: 92, level: .good, p95Ms: 70)

        // Flag OFF: never emits .autoSwitch across 4 degraded cycles.
        var disabledManager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: false)
        )
        for cycle in 0..<4 {
            let action = disabledManager.evaluate(
                current: bad,
                candidates: [good],
                at: baseDate.addingTimeInterval(Double(cycle * 30))
            )
            if case .autoSwitch = action {
                return XCTFail("autoSwitch must not fire when autoSwitchEnabled is false")
            }
        }

        // Flag ON: cycle 1 -> .none, cycle 2 -> .alert, cycle 3 -> .autoSwitch.
        var enabledManager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        XCTAssertEqual(enabledManager.evaluate(current: bad, candidates: [good], at: baseDate), .none)

        let c2 = enabledManager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(30))
        guard case .alert("JP-01", "SG-01", _) = c2 else {
            return XCTFail("Expected alert on 2nd cycle, got \(c2)")
        }

        let c3 = enabledManager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(60))
        guard case .autoSwitch(let target, let reason) = c3 else {
            return XCTFail("Expected autoSwitch on 3rd cycle, got \(c3)")
        }
        XCTAssertEqual(target, "SG-01")
        XCTAssertFalse(reason.isEmpty)
        // Decision must not prematurely commit cooldown or trackedNodeName.
        XCTAssertNil(enabledManager.lastAutoSwitchAt)
        XCTAssertEqual(enabledManager.trackedNodeName, "JP-01")

        let switchTime = baseDate.addingTimeInterval(60)
        enabledManager.recordAutoSwitchSuccess(to: target, at: switchTime)
        XCTAssertEqual(enabledManager.trackedNodeName, "SG-01")
        XCTAssertEqual(enabledManager.consecutiveDegradedCycles, 0)
        XCTAssertEqual(enabledManager.lastAutoSwitchAt, switchTime)
    }

    func testAutoSwitchRequiresGoodCandidateAndTwentyPointGap() {
        // 1. Candidate score 84 (.warn) even with +34 gap -> blocked.
        var warnManager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: false, autoSwitchEnabled: true)
        )
        let bad = snapshot("JP-01", score: 50, level: .bad, p95Ms: 1200)
        let warnCandidate = snapshot("SG-Warn", score: 84, level: .warn, p95Ms: 180)
        for cycle in 0..<3 {
            let action = warnManager.evaluate(
                current: bad,
                candidates: [warnCandidate],
                at: baseDate.addingTimeInterval(Double(cycle * 30))
            )
            XCTAssertEqual(action, .none)
        }

        // 2. Current degraded by P95 (score 68) + .good candidate (score 86, gap +18 < 20) -> blocked.
        var smallGapManager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: false, autoSwitchEnabled: true)
        )
        let slowCurrent = snapshot("HK-01", score: 68, level: .warn, p95Ms: 1000, slowThresholdMs: 800)
        let goodSmallGap = snapshot("SG-86", score: 86, level: .good, p95Ms: 90)
        for cycle in 0..<3 {
            let action = smallGapManager.evaluate(
                current: slowCurrent,
                candidates: [goodSmallGap],
                at: baseDate.addingTimeInterval(Double(cycle * 30))
            )
            XCTAssertEqual(action, .none)
        }

        // 3. Candidate score 88 (.good, gap +20) -> triggers .autoSwitch.
        let goodExactGap = snapshot("SG-88", score: 88, level: .good, p95Ms: 80)
        let triggered = smallGapManager.evaluate(
            current: slowCurrent,
            candidates: [goodExactGap],
            at: baseDate.addingTimeInterval(90)
        )
        guard case .autoSwitch("SG-88", _) = triggered else {
            return XCTFail("Expected autoSwitch at +20 score gap, got \(triggered)")
        }
    }

    func testAutoSwitchRespectsFiveMinuteCooldown() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: false, autoSwitchEnabled: true, cooldownSeconds: 300)
        )
        let jpBad = snapshot("JP-01", score: 45, level: .bad, p95Ms: 1200)
        let sgGood = snapshot("SG-01", score: 92, level: .good, p95Ms: 70)

        // First auto-switch fires at t = 60.
        XCTAssertEqual(manager.evaluate(current: jpBad, candidates: [sgGood], at: baseDate), .none)
        XCTAssertEqual(manager.evaluate(current: jpBad, candidates: [sgGood], at: baseDate.addingTimeInterval(30)), .none)
        let firstSwitch = manager.evaluate(current: jpBad, candidates: [sgGood], at: baseDate.addingTimeInterval(60))
        guard case .autoSwitch("SG-01", _) = firstSwitch else {
            return XCTFail("Expected first autoSwitch at t=60, got \(firstSwitch)")
        }
        manager.recordAutoSwitchSuccess(to: "SG-01", at: baseDate.addingTimeInterval(60))

        // New node degrades for 3 cycles during cooldown -> blocked.
        let sgBad = snapshot("SG-01", score: 40, level: .bad, p95Ms: 1400)
        let twGood = snapshot("TW-01", score: 95, level: .good, p95Ms: 60)

        XCTAssertEqual(manager.evaluate(current: sgBad, candidates: [twGood], at: baseDate.addingTimeInterval(90)), .none)
        XCTAssertEqual(manager.evaluate(current: sgBad, candidates: [twGood], at: baseDate.addingTimeInterval(120)), .none)
        XCTAssertEqual(manager.evaluate(current: sgBad, candidates: [twGood], at: baseDate.addingTimeInterval(150)), .none)

        // At t = 359 (299s since t = 60): still blocked.
        XCTAssertEqual(manager.evaluate(current: sgBad, candidates: [twGood], at: baseDate.addingTimeInterval(359)), .none)

        // At t = 360 (300s since t = 60): triggers auto-switch.
        let secondSwitch = manager.evaluate(current: sgBad, candidates: [twGood], at: baseDate.addingTimeInterval(360))
        guard case .autoSwitch("TW-01", _) = secondSwitch else {
            return XCTFail("Expected second autoSwitch at t=360, got \(secondSwitch)")
        }
    }

    func testAutoSwitchEligibleNodesRestrictsPool() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: false, autoSwitchEnabled: true)
        )
        let bad = snapshot("JP-01", score: 50, level: .bad, p95Ms: 1200)
        let unstarredBest = snapshot("US-Unstarred", score: 98, level: .good, p95Ms: 40)
        let starredGood = snapshot("SG-Starred", score: 90, level: .good, p95Ms: 70)
        let eligible = Set(["SG-Starred", "JP-01"])

        // When only unstarred candidate is available, autoSwitch must not trigger.
        for cycle in 0..<3 {
            let action = manager.evaluate(
                current: bad,
                candidates: [unstarredBest],
                autoSwitchEligibleNodes: eligible,
                at: baseDate.addingTimeInterval(Double(cycle * 30))
            )
            XCTAssertEqual(action, .none)
        }

        // Once starred .good (+40) node is present, it is selected over unstarred node.
        let action = manager.evaluate(
            current: bad,
            candidates: [unstarredBest, starredGood],
            autoSwitchEligibleNodes: eligible,
            at: baseDate.addingTimeInterval(90)
        )
        guard case .autoSwitch("SG-Starred", _) = action else {
            return XCTFail("Expected starred node SG-Starred, got \(action)")
        }
    }

    func testOverallSummaryEvaluationTriggersOnSlowBottleneck() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        let thresholds = ["preset.openai": 800, "preset.github": 800]

        let currentOpenAI = NodeProfileMetrics(
            nodeName: "HK-01",
            profileId: "preset.openai",
            p50Ms: 180,
            p95Ms: 1150,
            jitterMs: 120,
            successRate: 1.0,
            consecutiveTrailingFailures: 0,
            healthScore: 62,
            healthLevel: .warn,
            recentSamples: []
        )
        let currentGitHub = NodeProfileMetrics(
            nodeName: "HK-01",
            profileId: "preset.github",
            p50Ms: 90,
            p95Ms: 140,
            jitterMs: 10,
            successRate: 1.0,
            consecutiveTrailingFailures: 0,
            healthScore: 86,
            healthLevel: .good,
            recentSamples: []
        )
        let currentSummary = HealthScorer.overallSummary(
            nodeName: "HK-01",
            metricsByProfile: [
                "preset.openai": currentOpenAI,
                "preset.github": currentGitHub
            ]
        )

        let goodSummary = NodeOverallSummary(
            nodeName: "SG-01",
            overallScore: 93,
            overallLevel: .good,
            perProfileMetrics: [:],
            bottleneckProfileId: nil
        )

        XCTAssertEqual(
            manager.evaluate(
                currentSummary: currentSummary,
                candidateSummaries: [goodSummary],
                slowThresholdsByProfileId: thresholds,
                at: baseDate
            ),
            .none
        )

        let second = manager.evaluate(
            currentSummary: currentSummary,
            candidateSummaries: [goodSummary],
            slowThresholdsByProfileId: thresholds,
            at: baseDate.addingTimeInterval(30)
        )
        guard case .alert("HK-01", "SG-01", let reason) = second else {
            return XCTFail("Expected overall alert on 2nd cycle, got \(second)")
        }
        XCTAssertTrue(reason.contains("1150ms"))

        let third = manager.evaluate(
            currentSummary: currentSummary,
            candidateSummaries: [goodSummary],
            slowThresholdsByProfileId: thresholds,
            at: baseDate.addingTimeInterval(60)
        )
        guard case .autoSwitch("SG-01", _) = third else {
            return XCTFail("Expected overall autoSwitch on 3rd cycle, got \(third)")
        }
    }

    func testEmptyStarredSetBlocksAutoSwitchWhilePreservingAlert() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        let bad = snapshot("JP-01", score: 45, level: .bad, p95Ms: 1200)
        let unstarredBest = snapshot("SG-Unstarred", score: 96, level: .good, p95Ms: 60)
        let emptyStarred = Set<String>()

        XCTAssertEqual(
            manager.evaluate(
                current: bad,
                candidates: [unstarredBest],
                autoSwitchEligibleNodes: emptyStarred,
                at: baseDate
            ),
            .none
        )

        let second = manager.evaluate(
            current: bad,
            candidates: [unstarredBest],
            autoSwitchEligibleNodes: emptyStarred,
            at: baseDate.addingTimeInterval(30)
        )
        guard case .alert("JP-01", "SG-Unstarred", _) = second else {
            return XCTFail("Expected alert with recommendation on 2nd cycle, got \(second)")
        }

        for cycle in 2..<4 {
            let action = manager.evaluate(
                current: bad,
                candidates: [unstarredBest],
                autoSwitchEligibleNodes: emptyStarred,
                at: baseDate.addingTimeInterval(Double(cycle * 30))
            )
            XCTAssertEqual(action, .none, "Empty starred set must block autoSwitch on cycle \(cycle + 1)")
        }
    }

    func testFailedAutoSwitchDoesNotBurnCooldown() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: false, autoSwitchEnabled: true, cooldownSeconds: 300)
        )
        let bad = snapshot("JP-01", score: 45, level: .bad, p95Ms: 1200)
        let good = snapshot("SG-01", score: 92, level: .good, p95Ms: 70)

        XCTAssertEqual(manager.evaluate(current: bad, candidates: [good], at: baseDate), .none)
        XCTAssertEqual(manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(30)), .none)
        let attempt1 = manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(60))
        guard case .autoSwitch("SG-01", _) = attempt1 else {
            return XCTFail("Expected first autoSwitch attempt, got \(attempt1)")
        }

        // Simulate selectProxy failure: do NOT call recordAutoSwitchSuccess.
        XCTAssertNil(manager.lastAutoSwitchAt)
        let attempt2 = manager.evaluate(current: bad, candidates: [good], at: baseDate.addingTimeInterval(90))
        guard case .autoSwitch("SG-01", _) = attempt2 else {
            return XCTFail("Expected retry autoSwitch without burning cooldown, got \(attempt2)")
        }

        // Now simulate success: cooldown engages and blocks switching within 300s.
        manager.recordAutoSwitchSuccess(to: "SG-01", at: baseDate.addingTimeInterval(90))
        let sgBad = snapshot("SG-01", score: 40, level: .bad, p95Ms: 1400)
        let twGood = snapshot("TW-01", score: 95, level: .good, p95Ms: 60)
        for cycle in 0..<3 {
            let action = manager.evaluate(
                current: sgBad,
                candidates: [twGood],
                at: baseDate.addingTimeInterval(Double(120 + cycle * 30))
            )
            XCTAssertEqual(action, .none)
        }
    }

    func testGroupAndViewScopeChangeResetsStreak() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        let bad = snapshot("JP-01", score: 45, level: .bad, p95Ms: 1200)
        let good = snapshot("SG-01", score: 92, level: .good, p95Ms: 70)

        XCTAssertEqual(
            manager.evaluate(current: bad, candidates: [good], groupName: "PROXY", viewScope: "overall", at: baseDate),
            .none
        )
        _ = manager.evaluate(
            current: bad,
            candidates: [good],
            groupName: "PROXY",
            viewScope: "overall",
            at: baseDate.addingTimeInterval(30)
        )
        XCTAssertEqual(manager.consecutiveDegradedCycles, 2)

        // Same node, changed groupName -> streak resets and increments from 0 to 1.
        let groupChanged = manager.evaluate(
            current: bad,
            candidates: [good],
            groupName: "AIGC",
            viewScope: "overall",
            at: baseDate.addingTimeInterval(60)
        )
        XCTAssertEqual(groupChanged, .none)
        XCTAssertEqual(manager.consecutiveDegradedCycles, 1)

        // Build streak to 2 in AIGC/overall, then change viewScope -> resets to 1.
        _ = manager.evaluate(
            current: bad,
            candidates: [good],
            groupName: "AIGC",
            viewScope: "overall",
            at: baseDate.addingTimeInterval(90)
        )
        XCTAssertEqual(manager.consecutiveDegradedCycles, 2)

        let scopeChanged = manager.evaluate(
            current: bad,
            candidates: [good],
            groupName: "AIGC",
            viewScope: "profile:preset.openai",
            at: baseDate.addingTimeInterval(120)
        )
        XCTAssertEqual(scopeChanged, .none)
        XCTAssertEqual(manager.consecutiveDegradedCycles, 1)
    }

    func testConsecutiveTimeoutsFromHealthyNodeAlertOnSecondAndSwitchOnThird() {
        var manager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        let profileId = "preset.openai"
        let threshold = 800
        let healthyCandidate = NodeProfileMetrics(
            nodeName: "SG-01",
            profileId: profileId,
            p50Ms: 80,
            p95Ms: 90,
            jitterMs: 5,
            successRate: 1.0,
            consecutiveTrailingFailures: 0,
            healthScore: 98,
            healthLevel: .good,
            recentSamples: []
        )

        var samples = (0..<10).map { i in
            ProbeSample.success(latencyMs: 80, at: baseDate.addingTimeInterval(Double(i * 10)))
        }

        // 1st timeout -> primes streak to 1, no alert yet.
        samples.append(.failure(error: "timeout", at: baseDate.addingTimeInterval(100)))
        let m1 = HealthScorer.scoreProfile(nodeName: "JP-01", profileId: profileId, samples: samples, slowThresholdMs: threshold)
        XCTAssertEqual(m1.consecutiveTrailingFailures, 1)
        let a1 = manager.evaluate(
            currentMetrics: m1,
            candidateMetrics: [healthyCandidate],
            slowThresholdMs: threshold,
            at: baseDate.addingTimeInterval(100)
        )
        XCTAssertEqual(a1, .none)
        XCTAssertEqual(manager.consecutiveDegradedCycles, 1)

        // 2nd consecutive timeout -> alert.
        samples.append(.failure(error: "timeout", at: baseDate.addingTimeInterval(130)))
        let m2 = HealthScorer.scoreProfile(nodeName: "JP-01", profileId: profileId, samples: samples, slowThresholdMs: threshold)
        XCTAssertEqual(m2.consecutiveTrailingFailures, 2)
        let a2 = manager.evaluate(
            currentMetrics: m2,
            candidateMetrics: [healthyCandidate],
            slowThresholdMs: threshold,
            at: baseDate.addingTimeInterval(130)
        )
        guard case .alert("JP-01", "SG-01", let reason2) = a2 else {
            return XCTFail("Expected alert on 2nd consecutive timeout, got \(a2)")
        }
        XCTAssertTrue(reason2.contains("连续失败 2 次"))

        // 3rd consecutive timeout -> autoSwitch.
        samples.append(.failure(error: "timeout", at: baseDate.addingTimeInterval(160)))
        let m3 = HealthScorer.scoreProfile(nodeName: "JP-01", profileId: profileId, samples: samples, slowThresholdMs: threshold)
        XCTAssertEqual(m3.consecutiveTrailingFailures, 3)
        let a3 = manager.evaluate(
            currentMetrics: m3,
            candidateMetrics: [healthyCandidate],
            slowThresholdMs: threshold,
            at: baseDate.addingTimeInterval(160)
        )
        guard case .autoSwitch("SG-01", _) = a3 else {
            return XCTFail("Expected autoSwitch on 3rd consecutive timeout, got \(a3)")
        }

        // Recovery after a single timeout resets streak back to 0.
        var recoveryManager = FailoverManager(
            settings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: true)
        )
        var recoverySamples = (0..<10).map { i in
            ProbeSample.success(latencyMs: 80, at: baseDate.addingTimeInterval(Double(i * 10)))
        }
        recoverySamples.append(.failure(error: "timeout", at: baseDate.addingTimeInterval(100)))
        let r1 = HealthScorer.scoreProfile(nodeName: "JP-01", profileId: profileId, samples: recoverySamples, slowThresholdMs: threshold)
        XCTAssertEqual(
            recoveryManager.evaluate(currentMetrics: r1, candidateMetrics: [healthyCandidate], slowThresholdMs: threshold, at: baseDate.addingTimeInterval(100)),
            .none
        )
        XCTAssertEqual(recoveryManager.consecutiveDegradedCycles, 1)

        recoverySamples.append(.success(latencyMs: 80, at: baseDate.addingTimeInterval(130)))
        let r2 = HealthScorer.scoreProfile(nodeName: "JP-01", profileId: profileId, samples: recoverySamples, slowThresholdMs: threshold)
        XCTAssertEqual(
            recoveryManager.evaluate(currentMetrics: r2, candidateMetrics: [healthyCandidate], slowThresholdMs: threshold, at: baseDate.addingTimeInterval(130)),
            .none
        )
        XCTAssertEqual(recoveryManager.consecutiveDegradedCycles, 0)
    }

    // MARK: - MultiGroupFailoverCoordinator

    func testMultiGroupCoordinatorIsolatesStreaksAcrossGroups() {
        var coordinator = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: false)
        )
        let proxyBad = snapshot("HK-01", score: 45, level: .bad, p95Ms: 1200)
        let proxyGood = snapshot("SG-01", score: 92, level: .good, p95Ms: 70)
        let openAIHealthy = snapshot("US-01", score: 95, level: .good, p95Ms: 80)
        let openAIBad = snapshot("US-01", score: 42, level: .bad, p95Ms: 1400)
        let openAIGood = snapshot("JP-01", score: 93, level: .good, p95Ms: 65)

        // PROXY degrades 2 cycles while OpenAI is healthy.
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "PROXY",
                current: proxyBad,
                candidates: [proxyGood],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: baseDate
            ),
            .none
        )
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "OpenAI",
                current: openAIHealthy,
                candidates: [openAIGood],
                viewScope: "profile:preset.openai",
                autoSwitchEnabled: true,
                at: baseDate
            ),
            .none
        )
        let proxyAlert = coordinator.evaluate(
            groupName: "PROXY",
            current: proxyBad,
            candidates: [proxyGood],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: baseDate.addingTimeInterval(30)
        )
        guard case .alert("HK-01", "SG-01", _) = proxyAlert else {
            return XCTFail("Expected alert for PROXY on cycle 2, got \(proxyAlert)")
        }
        // OpenAI degrades once -> streak must be 1, independent from PROXY's 2.
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "OpenAI",
                current: openAIBad,
                candidates: [openAIGood],
                viewScope: "profile:preset.openai",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(30)
            ),
            .none
        )
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 2)
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "OpenAI"), 1)

        // PROXY hits cycle 3 -> autoSwitch; OpenAI streak remains 1.
        let proxySwitch = coordinator.evaluate(
            groupName: "PROXY",
            current: proxyBad,
            candidates: [proxyGood],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: baseDate.addingTimeInterval(60)
        )
        guard case .autoSwitch("SG-01", _) = proxySwitch else {
            return XCTFail("Expected autoSwitch for PROXY on cycle 3, got \(proxySwitch)")
        }
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "OpenAI"), 1)
    }

    func testMultiGroupCoordinatorCooldownIsIsolatedPerGroup() {
        var coordinator = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: false, cooldownSeconds: 300)
        )
        let hkBad = snapshot("HK-01", score: 40, level: .bad, p95Ms: 1300)
        let sgGood = snapshot("SG-01", score: 94, level: .good, p95Ms: 65)
        let sgBad = snapshot("SG-01", score: 42, level: .bad, p95Ms: 1200)
        let twGood = snapshot("TW-01", score: 95, level: .good, p95Ms: 60)
        let usBad = snapshot("US-01", score: 38, level: .bad, p95Ms: 1500)
        let jpGood = snapshot("JP-01", score: 96, level: .good, p95Ms: 55)

        // PROXY switches at t=60.
        for step in [0.0, 30.0] {
            XCTAssertEqual(
                coordinator.evaluate(
                    groupName: "PROXY",
                    current: hkBad,
                    candidates: [sgGood],
                    viewScope: "overall",
                    autoSwitchEnabled: true,
                    at: baseDate.addingTimeInterval(step)
                ),
                .none
            )
        }
        let proxySwitch = coordinator.evaluate(
            groupName: "PROXY",
            current: hkBad,
            candidates: [sgGood],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: baseDate.addingTimeInterval(60)
        )
        guard case .autoSwitch("SG-01", _) = proxySwitch else {
            return XCTFail("Expected PROXY autoSwitch at t=60, got \(proxySwitch)")
        }
        coordinator.recordAutoSwitchSuccess(
            groupName: "PROXY",
            to: "SG-01",
            viewScope: "overall",
            at: baseDate.addingTimeInterval(60)
        )
        XCTAssertEqual(coordinator.lastAutoSwitchAt(forGroup: "PROXY"), baseDate.addingTimeInterval(60))
        XCTAssertNil(coordinator.lastAutoSwitchAt(forGroup: "OpenAI"))

        // During PROXY's cooldown window (t=90..150), PROXY is blocked while OpenAI auto-switches freely.
        for step in [90.0, 120.0, 150.0] {
            XCTAssertEqual(
                coordinator.evaluate(
                    groupName: "PROXY",
                    current: sgBad,
                    candidates: [twGood],
                    viewScope: "overall",
                    autoSwitchEnabled: true,
                    at: baseDate.addingTimeInterval(step)
                ),
                .none
            )
        }
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "OpenAI",
                current: usBad,
                candidates: [jpGood],
                viewScope: "profile:preset.openai",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(90)
            ),
            .none
        )
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "OpenAI",
                current: usBad,
                candidates: [jpGood],
                viewScope: "profile:preset.openai",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(120)
            ),
            .none
        )
        let openAISwitch = coordinator.evaluate(
            groupName: "OpenAI",
            current: usBad,
            candidates: [jpGood],
            viewScope: "profile:preset.openai",
            autoSwitchEnabled: true,
            at: baseDate.addingTimeInterval(150)
        )
        guard case .autoSwitch("JP-01", _) = openAISwitch else {
            return XCTFail("Expected OpenAI autoSwitch despite PROXY cooldown, got \(openAISwitch)")
        }
    }

    func testMultiGroupCoordinatorResetStreakOnlyAffectsTargetGroup() {
        var coordinator = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: false)
        )
        let badA = snapshot("HK-01", score: 40, level: .bad, p95Ms: 1200)
        let goodA = snapshot("SG-01", score: 94, level: .good, p95Ms: 60)
        let badB = snapshot("US-01", score: 45, level: .bad, p95Ms: 1300)
        let goodB = snapshot("JP-01", score: 93, level: .good, p95Ms: 65)

        // Commit a cooldown timestamp on PROXY first.
        coordinator.recordAutoSwitchSuccess(groupName: "PROXY", to: "HK-01", at: baseDate)

        for step in [30.0, 60.0] {
            _ = coordinator.evaluate(
                groupName: "PROXY",
                current: badA,
                candidates: [goodA],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(step)
            )
            _ = coordinator.evaluate(
                groupName: "OpenAI",
                current: badB,
                candidates: [goodB],
                viewScope: "profile:preset.openai",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(step)
            )
        }
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 2)
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "OpenAI"), 2)

        coordinator.resetStreak(forGroup: "PROXY")
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 0)
        XCTAssertEqual(coordinator.lastAutoSwitchAt(forGroup: "PROXY"), baseDate)
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "OpenAI"), 2)
        XCTAssertEqual(coordinator.trackedNodeName(forGroup: "OpenAI"), "US-01")

        coordinator.resetAll()
        XCTAssertNil(coordinator.state(forGroup: "PROXY"))
        XCTAssertNil(coordinator.state(forGroup: "OpenAI"))
    }

    func testMultiGroupCoordinatorPerGroupAutoSwitchIsolation() {
        var coordinator = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: true, autoSwitchEnabled: false)
        )
        let bad = snapshot("HK-01", score: 45, level: .bad, p95Ms: 1200)
        let good = snapshot("SG-01", score: 93, level: .good, p95Ms: 70)

        var openAIActions: [FailoverAction] = []
        var proxyActions: [FailoverAction] = []
        for cycle in 0..<3 {
            let timestamp = baseDate.addingTimeInterval(Double(cycle * 30))
            proxyActions.append(
                coordinator.evaluate(
                    groupName: "PROXY",
                    current: bad,
                    candidates: [good],
                    viewScope: "overall",
                    autoSwitchEnabled: true,
                    alertsEnabled: true,
                    at: timestamp
                )
            )
            openAIActions.append(
                coordinator.evaluate(
                    groupName: "OpenAI",
                    current: bad,
                    candidates: [good],
                    viewScope: "profile:preset.openai",
                    autoSwitchEnabled: false,
                    alertsEnabled: true,
                    at: timestamp
                )
            )
        }

        guard case .autoSwitch("SG-01", _) = proxyActions[2] else {
            return XCTFail("Expected PROXY to autoSwitch on cycle 3, got \(proxyActions)")
        }
        guard case .alert("HK-01", "SG-01", _) = openAIActions[1] else {
            return XCTFail("Expected OpenAI to emit alert on cycle 2, got \(openAIActions)")
        }
        for action in openAIActions {
            if case .autoSwitch = action {
                return XCTFail("OpenAI with autoSwitchEnabled=false must never autoSwitch")
            }
        }
    }

    func testMultiGroupCoordinatorPerGroupStarredPoolFiltering() {
        var coordinator = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(alertsEnabled: false)
        )
        let current = snapshot("HK-Bad", score: 40, level: .bad, p95Ms: 1300)
        let sgA = snapshot("SG-A", score: 90, level: .good, p95Ms: 70)
        let usB = snapshot("US-B", score: 92, level: .good, p95Ms: 65)
        let unstarredBest = snapshot("JP-Best", score: 99, level: .good, p95Ms: 35)
        let candidates = [unstarredBest, usB, sgA]

        let proxyEligible: Set<String> = ["HK-Bad", "SG-A"]
        let openAIEligible: Set<String> = ["HK-Bad", "US-B"]

        for step in [0.0, 30.0] {
            XCTAssertEqual(
                coordinator.evaluate(
                    groupName: "PROXY",
                    current: current,
                    candidates: candidates,
                    viewScope: "overall",
                    autoSwitchEnabled: true,
                    autoSwitchEligibleNodes: proxyEligible,
                    at: baseDate.addingTimeInterval(step)
                ),
                .none
            )
            XCTAssertEqual(
                coordinator.evaluate(
                    groupName: "OpenAI",
                    current: current,
                    candidates: candidates,
                    viewScope: "profile:preset.openai",
                    autoSwitchEnabled: true,
                    autoSwitchEligibleNodes: openAIEligible,
                    at: baseDate.addingTimeInterval(step)
                ),
                .none
            )
        }

        let proxySwitch = coordinator.evaluate(
            groupName: "PROXY",
            current: current,
            candidates: candidates,
            viewScope: "overall",
            autoSwitchEnabled: true,
            autoSwitchEligibleNodes: proxyEligible,
            at: baseDate.addingTimeInterval(60)
        )
        let openAISwitch = coordinator.evaluate(
            groupName: "OpenAI",
            current: current,
            candidates: candidates,
            viewScope: "profile:preset.openai",
            autoSwitchEnabled: true,
            autoSwitchEligibleNodes: openAIEligible,
            at: baseDate.addingTimeInterval(60)
        )

        guard case .autoSwitch("SG-A", _) = proxySwitch else {
            return XCTFail("Expected PROXY to switch to SG-A, got \(proxySwitch)")
        }
        guard case .autoSwitch("US-B", _) = openAISwitch else {
            return XCTFail("Expected OpenAI to switch to US-B, got \(openAISwitch)")
        }
    }

    func testResetStreakClearsAlertsOnlyStreakWhilePreservingSwitchCooldown() {
        var coordinator = MultiGroupFailoverCoordinator(
            baseSettings: FailoverSettings(
                alertsEnabled: true,
                autoSwitchEnabled: false,
                consecutiveFailuresForAlert: 2,
                consecutiveFailuresForSwitch: 3,
                cooldownSeconds: 300
            )
        )
        let badHK = snapshot("HK-01", score: 40, level: .bad, p95Ms: 1300)
        let goodSG = snapshot("SG-01", score: 94, level: .good, p95Ms: 60)
        let badSG = snapshot("SG-01", score: 42, level: .bad, p95Ms: 1250)
        let goodJP = snapshot("JP-01", score: 95, level: .good, p95Ms: 55)

        // Accumulate 2 degraded cycles in alerts-only mode.
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "PROXY",
                current: badHK,
                candidates: [goodSG],
                viewScope: "overall",
                autoSwitchEnabled: false,
                at: baseDate
            ),
            .none
        )
        let alertsOnlyAlert = coordinator.evaluate(
            groupName: "PROXY",
            current: badHK,
            candidates: [goodSG],
            viewScope: "overall",
            autoSwitchEnabled: false,
            at: baseDate.addingTimeInterval(30)
        )
        guard case .alert("HK-01", "SG-01", _) = alertsOnlyAlert else {
            return XCTFail("Expected alerts-only alert on cycle 2, got \(alertsOnlyAlert)")
        }
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 2)

        // Simulate enabling auto-switch: resetStreak clears the stale alerts-only streak.
        coordinator.resetStreak(forGroup: "PROXY")
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 0)

        // Next 2 cycles must not auto-switch; cycle 3 triggers auto-switch.
        XCTAssertEqual(
            coordinator.evaluate(
                groupName: "PROXY",
                current: badHK,
                candidates: [goodSG],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: baseDate.addingTimeInterval(60)
            ),
            .none
        )
        let freshAlert = coordinator.evaluate(
            groupName: "PROXY",
            current: badHK,
            candidates: [goodSG],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: baseDate.addingTimeInterval(90)
        )
        guard case .alert("HK-01", "SG-01", _) = freshAlert else {
            return XCTFail("Expected fresh alert on cycle 2 after reset, got \(freshAlert)")
        }
        let switchTime = baseDate.addingTimeInterval(120)
        let firstSwitch = coordinator.evaluate(
            groupName: "PROXY",
            current: badHK,
            candidates: [goodSG],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: switchTime
        )
        guard case .autoSwitch("SG-01", _) = firstSwitch else {
            return XCTFail("Expected autoSwitch on cycle 3 after reset, got \(firstSwitch)")
        }

        coordinator.recordAutoSwitchSuccess(
            groupName: "PROXY",
            to: "SG-01",
            viewScope: "overall",
            at: switchTime
        )

        // Build 2 degraded cycles on SG-01, then resetStreak (e.g. toggle off/on).
        for offset in [30.0, 60.0] {
            _ = coordinator.evaluate(
                groupName: "PROXY",
                current: badSG,
                candidates: [goodJP],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: switchTime.addingTimeInterval(offset)
            )
        }
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 2)

        coordinator.resetStreak(forGroup: "PROXY")
        XCTAssertEqual(coordinator.consecutiveDegradedCycles(forGroup: "PROXY"), 0)
        XCTAssertEqual(coordinator.lastAutoSwitchAt(forGroup: "PROXY"), switchTime)

        // Inside the 300s cooldown window, 3 degraded cycles must NOT auto-switch.
        for offset in [90.0, 120.0, 150.0] {
            let action = coordinator.evaluate(
                groupName: "PROXY",
                current: badSG,
                candidates: [goodJP],
                viewScope: "overall",
                autoSwitchEnabled: true,
                at: switchTime.addingTimeInterval(offset)
            )
            if case .autoSwitch = action {
                return XCTFail("Expected cooldown to block autoSwitch at +\(offset)s")
            }
        }

        // Once past cooldown (>300s), the next degraded cycle auto-switches.
        let postCooldown = coordinator.evaluate(
            groupName: "PROXY",
            current: badSG,
            candidates: [goodJP],
            viewScope: "overall",
            autoSwitchEnabled: true,
            at: switchTime.addingTimeInterval(305)
        )
        guard case .autoSwitch("JP-01", _) = postCooldown else {
            return XCTFail("Expected autoSwitch after cooldown elapsed, got \(postCooldown)")
        }
    }
}
