import XCTest
@testable import ClashPulseCore

final class HealthScorerTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testEmptySamplesReturnUnknownZero() {
        let metrics = HealthScorer.scoreProfile(
            nodeName: "JP-01",
            profileId: "preset.openai",
            samples: []
        )

        XCTAssertEqual(metrics.healthScore, 0)
        XCTAssertEqual(metrics.healthLevel, .unknown)
        XCTAssertEqual(metrics.successRate, 0)
        XCTAssertEqual(metrics.consecutiveTrailingFailures, 0)
        XCTAssertNil(metrics.p50Ms)
        XCTAssertNil(metrics.p95Ms)
        XCTAssertNil(metrics.jitterMs)
        XCTAssertTrue(metrics.recentSamples.isEmpty)
    }

    func testPerfectNodeScoresHighAndGood() {
        let samples = (0..<20).map { i in
            ProbeSample.success(latencyMs: 60 + (i % 2) * 2, at: baseDate.addingTimeInterval(Double(i * 30)))
        }

        let metrics = HealthScorer.scoreProfile(
            nodeName: "JP-01",
            profileId: "preset.openai",
            samples: samples,
            slowThresholdMs: 800
        )

        XCTAssertGreaterThanOrEqual(metrics.healthScore, 95)
        XCTAssertEqual(metrics.healthLevel, .good)
        XCTAssertEqual(metrics.successRate, 1.0, accuracy: 0.0001)
        XCTAssertEqual(metrics.consecutiveTrailingFailures, 0)
        XCTAssertEqual(metrics.p50Ms, 60)
        XCTAssertEqual(metrics.p95Ms, 62)
        XCTAssertEqual(metrics.jitterMs ?? -1, 2.0, accuracy: 0.01)
    }

    func testSlowTailP95PenalizesSlowConnectNode() {
        var samples: [ProbeSample] = (0..<18).map { i in
            ProbeSample.success(latencyMs: 80, at: baseDate.addingTimeInterval(Double(i * 30)))
        }
        samples.append(.success(latencyMs: 2000, at: baseDate.addingTimeInterval(18 * 30)))
        samples.append(.success(latencyMs: 2000, at: baseDate.addingTimeInterval(19 * 30)))

        let metrics = HealthScorer.scoreProfile(
            nodeName: "HK-SlowTail",
            profileId: "preset.antigravity",
            samples: samples,
            slowThresholdMs: 800
        )

        XCTAssertEqual(metrics.p50Ms, 80)
        XCTAssertEqual(metrics.p95Ms, 2000)
        XCTAssertEqual(metrics.successRate, 1.0, accuracy: 0.0001)
        XCTAssertLessThan(metrics.healthScore, 85)
        XCTAssertNotEqual(metrics.healthLevel, .good)
    }

    func testHighJitterNodeScoresSignificantlyLowerThanSteadyNode() {
        let steady = (0..<20).map { i in
            ProbeSample.success(latencyMs: 120, at: baseDate.addingTimeInterval(Double(i * 30)))
        }
        let oscillating = (0..<20).map { i in
            let latency = i.isMultiple(of: 2) ? 60 : 520
            return ProbeSample.success(latencyMs: latency, at: baseDate.addingTimeInterval(Double(i * 30)))
        }

        let steadyMetrics = HealthScorer.scoreProfile(
            nodeName: "Steady",
            profileId: "preset.github",
            samples: steady,
            slowThresholdMs: 800
        )
        let jitterMetrics = HealthScorer.scoreProfile(
            nodeName: "Jittery",
            profileId: "preset.github",
            samples: oscillating,
            slowThresholdMs: 800
        )

        XCTAssertEqual(steadyMetrics.jitterMs ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(jitterMetrics.jitterMs ?? -1, 460.0, accuracy: 0.001)
        XCTAssertGreaterThan(steadyMetrics.healthScore - jitterMetrics.healthScore, 25)
    }

    func testConsecutiveTrailingFailureDecayAndLevelEnforcement() {
        func makeSamples(trailingFailures: Int) -> [ProbeSample] {
            let successes = (0..<(10 - trailingFailures)).map { i in
                ProbeSample.success(latencyMs: 80, at: baseDate.addingTimeInterval(Double(i * 30)))
            }
            let failures = (0..<trailingFailures).map { i in
                ProbeSample.failure(error: "timeout", at: baseDate.addingTimeInterval(Double((10 - trailingFailures + i) * 30)))
            }
            return successes + failures
        }

        let f0 = HealthScorer.scoreProfile(nodeName: "N", profileId: "p", samples: makeSamples(trailingFailures: 0))
        let f1 = HealthScorer.scoreProfile(nodeName: "N", profileId: "p", samples: makeSamples(trailingFailures: 1))
        let f2 = HealthScorer.scoreProfile(nodeName: "N", profileId: "p", samples: makeSamples(trailingFailures: 2))
        let f3 = HealthScorer.scoreProfile(nodeName: "N", profileId: "p", samples: makeSamples(trailingFailures: 3))

        XCTAssertGreaterThan(f0.healthScore, f1.healthScore)
        XCTAssertGreaterThan(f1.healthScore, f2.healthScore)
        XCTAssertGreaterThan(f2.healthScore, f3.healthScore)
        XCTAssertEqual(f0.healthLevel, .good)
        XCTAssertEqual(f2.healthLevel, .bad)
        XCTAssertEqual(f3.healthLevel, .bad)
        XCTAssertLessThanOrEqual(f2.healthScore, 55)
        XCTAssertLessThanOrEqual(f3.healthScore, 35)

        // Non-trailing failures should score higher than the same count of trailing failures.
        var nonTrailing: [ProbeSample] = [
            .failure(error: "timeout", at: baseDate),
            .failure(error: "timeout", at: baseDate.addingTimeInterval(30))
        ]
        nonTrailing.append(contentsOf: (2..<10).map { i in
            ProbeSample.success(latencyMs: 80, at: baseDate.addingTimeInterval(Double(i * 30)))
        })
        let recovered = HealthScorer.scoreProfile(nodeName: "N", profileId: "p", samples: nonTrailing)
        XCTAssertGreaterThan(recovered.healthScore, f2.healthScore)
        XCTAssertEqual(recovered.consecutiveTrailingFailures, 0)
    }

    func testAllFailuresScoreZeroAndBad() {
        let samples = (0..<5).map { i in
            ProbeSample.failure(error: "timeout", at: baseDate.addingTimeInterval(Double(i * 30)))
        }
        let metrics = HealthScorer.scoreProfile(nodeName: "Dead", profileId: "p", samples: samples)
        XCTAssertEqual(metrics.healthScore, 0)
        XCTAssertEqual(metrics.healthLevel, .bad)
        XCTAssertEqual(metrics.consecutiveTrailingFailures, 5)
        XCTAssertEqual(metrics.successRate, 0)
        XCTAssertNil(metrics.p50Ms)
        XCTAssertNil(metrics.p95Ms)
        XCTAssertNil(metrics.jitterMs)
    }

    func testSlidingWindowUsesLatestTwentySamples() {
        var samples: [ProbeSample] = (0..<10).map { i in
            ProbeSample.failure(error: "old timeout", at: baseDate.addingTimeInterval(Double(i * 30)))
        }
        samples.append(contentsOf: (10..<30).map { i in
            ProbeSample.success(latencyMs: 70, at: baseDate.addingTimeInterval(Double(i * 30)))
        })

        let metrics = HealthScorer.scoreProfile(nodeName: "Recovered", profileId: "p", samples: samples)
        XCTAssertEqual(metrics.recentSamples.count, 20)
        XCTAssertEqual(metrics.successRate, 1.0, accuracy: 0.0001)
        XCTAssertEqual(metrics.healthLevel, .good)
    }

    func testOverallBucketWeightedPenaltyAndBottleneck() {
        let openai = NodeProfileMetrics(
            nodeName: "SG-01",
            profileId: "preset.openai",
            p50Ms: 70,
            p95Ms: 90,
            jitterMs: 5,
            successRate: 1.0,
            consecutiveTrailingFailures: 0,
            healthScore: 95,
            healthLevel: .good,
            recentSamples: []
        )
        let github = NodeProfileMetrics(
            nodeName: "SG-01",
            profileId: "preset.github",
            p50Ms: 80,
            p95Ms: 100,
            jitterMs: 8,
            successRate: 1.0,
            consecutiveTrailingFailures: 0,
            healthScore: 95,
            healthLevel: .good,
            recentSamples: []
        )
        let antigravity = NodeProfileMetrics(
            nodeName: "SG-01",
            profileId: "preset.antigravity",
            p50Ms: 400,
            p95Ms: 1500,
            jitterMs: 120,
            successRate: 0.7,
            consecutiveTrailingFailures: 2,
            healthScore: 30,
            healthLevel: .bad,
            recentSamples: []
        )
        let unknown = NodeProfileMetrics(
            nodeName: "SG-01",
            profileId: "preset.gstatic204",
            p50Ms: nil,
            p95Ms: nil,
            jitterMs: nil,
            successRate: 0,
            consecutiveTrailingFailures: 0,
            healthScore: 0,
            healthLevel: .unknown,
            recentSamples: []
        )

        let summary = HealthScorer.overallSummary(
            nodeName: "SG-01",
            metricsByProfile: [
                "preset.openai": openai,
                "preset.github": github,
                "preset.antigravity": antigravity,
                "preset.gstatic204": unknown
            ],
            enabledProfileIds: [
                "preset.openai",
                "preset.github",
                "preset.antigravity",
                "preset.gstatic204"
            ]
        )

        // avg = (95 + 95 + 30) / 3 = 73.333..., min = 30 -> 0.5 * 73.333 + 0.5 * 30 = 51.666 -> 52
        XCTAssertEqual(summary.overallScore, 52)
        XCTAssertEqual(summary.overallLevel, .bad)
        XCTAssertEqual(summary.bottleneckProfileId, "preset.antigravity")
    }
}
