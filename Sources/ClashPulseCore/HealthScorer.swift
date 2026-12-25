import Foundation

public enum HealthScorer {
    public static let defaultWindowSize = 20

    public static func scoreProfile(
        nodeName: String,
        profileId: String,
        samples: [ProbeSample],
        slowThresholdMs: Int = 800,
        windowSize: Int = defaultWindowSize
    ) -> NodeProfileMetrics {
        let window = Array(samples.suffix(max(1, windowSize)))
        guard !window.isEmpty else {
            return NodeProfileMetrics(
                nodeName: nodeName,
                profileId: profileId,
                p50Ms: nil,
                p95Ms: nil,
                jitterMs: nil,
                successRate: 0,
                consecutiveTrailingFailures: 0,
                healthScore: 0,
                healthLevel: .unknown,
                recentSamples: []
            )
        }

        let successLatencies = window.compactMap { sample -> Int? in
            sample.isSuccess ? sample.latencyMs : nil
        }
        let successRate = Double(successLatencies.count) / Double(window.count)

        var consecutiveTrailingFailures = 0
        for sample in window.reversed() {
            if sample.isSuccess {
                break
            }
            consecutiveTrailingFailures += 1
        }

        let sortedLatencies = successLatencies.sorted()
        let p50Ms = percentile(sortedLatencies, p: 0.50)
        let p95Ms = percentile(sortedLatencies, p: 0.95)
        let jitterMs = computeJitter(successLatencies)

        guard let p95 = p95Ms, let jitter = jitterMs else {
            return NodeProfileMetrics(
                nodeName: nodeName,
                profileId: profileId,
                p50Ms: nil,
                p95Ms: nil,
                jitterMs: nil,
                successRate: 0,
                consecutiveTrailingFailures: consecutiveTrailingFailures,
                healthScore: 0,
                healthLevel: .bad,
                recentSamples: window
            )
        }

        let trailingPenalty: Double
        if consecutiveTrailingFailures == 0 {
            trailingPenalty = 0.0
        } else if consecutiveTrailingFailures == 1 {
            trailingPenalty = 15.0
        } else {
            trailingPenalty = min(100.0, 15.0 + Double(consecutiveTrailingFailures - 1) * 25.0)
        }
        let successComponent = max(0.0, successRate * 100.0 - trailingPenalty)

        let threshold = Double(max(1, slowThresholdMs))
        let fastMs = min(150.0, threshold * 0.25)
        let p95Double = Double(p95)
        let latencyComponent: Double
        if p95Double <= fastMs {
            latencyComponent = 100.0
        } else if p95Double <= threshold {
            latencyComponent = 100.0 - 50.0 * ((p95Double - fastMs) / max(1.0, threshold - fastMs))
        } else {
            latencyComponent = max(0.0, 50.0 * (1.0 - (p95Double - threshold) / max(1.0, 1.5 * threshold)))
        }

        let jitterLimit = max(100.0, threshold * 0.4)
        let jitterComponent: Double
        if jitter <= 20.0 {
            jitterComponent = 100.0
        } else {
            jitterComponent = max(0.0, min(100.0, 100.0 * (1.0 - (jitter - 20.0) / max(1.0, jitterLimit - 20.0))))
        }

        var rawScore = 0.45 * successComponent + 0.30 * latencyComponent + 0.25 * jitterComponent
        if consecutiveTrailingFailures >= 3 {
            rawScore = min(rawScore, 35.0)
        } else if consecutiveTrailingFailures == 2 {
            rawScore = min(rawScore, 55.0)
        }

        let healthScore = max(0, min(100, Int(rawScore.rounded())))
        let healthLevel: HealthLevel
        if consecutiveTrailingFailures >= 2 || healthScore < 60 {
            healthLevel = .bad
        } else if healthScore < 85 {
            healthLevel = .warn
        } else {
            healthLevel = .good
        }

        return NodeProfileMetrics(
            nodeName: nodeName,
            profileId: profileId,
            p50Ms: p50Ms,
            p95Ms: p95Ms,
            jitterMs: jitter,
            successRate: successRate,
            consecutiveTrailingFailures: consecutiveTrailingFailures,
            healthScore: healthScore,
            healthLevel: healthLevel,
            recentSamples: window
        )
    }

    public static func overallSummary(
        nodeName: String,
        metricsByProfile: [String: NodeProfileMetrics],
        enabledProfileIds: [String]? = nil
    ) -> NodeOverallSummary {
        let relevantMetrics: [NodeProfileMetrics]
        if let enabledProfileIds {
            relevantMetrics = enabledProfileIds.compactMap { id in
                guard let metric = metricsByProfile[id], metric.healthLevel != .unknown else {
                    return nil
                }
                return metric
            }
        } else {
            relevantMetrics = metricsByProfile.values.filter { $0.healthLevel != .unknown }
        }

        guard !relevantMetrics.isEmpty else {
            return NodeOverallSummary(
                nodeName: nodeName,
                overallScore: 0,
                overallLevel: .unknown,
                perProfileMetrics: metricsByProfile,
                bottleneckProfileId: nil
            )
        }

        let scores = relevantMetrics.map { Double($0.healthScore) }
        let average = scores.reduce(0.0, +) / Double(scores.count)
        let bottleneck = relevantMetrics.min { lhs, rhs in
            if lhs.healthScore != rhs.healthScore {
                return lhs.healthScore < rhs.healthScore
            }
            return lhs.profileId < rhs.profileId
        }
        let minScore = Double(bottleneck?.healthScore ?? 0)
        let overallScore = max(0, min(100, Int((0.5 * average + 0.5 * minScore).rounded())))

        let overallLevel: HealthLevel
        if overallScore >= 85 {
            overallLevel = .good
        } else if overallScore >= 60 {
            overallLevel = .warn
        } else {
            overallLevel = .bad
        }

        return NodeOverallSummary(
            nodeName: nodeName,
            overallScore: overallScore,
            overallLevel: overallLevel,
            perProfileMetrics: metricsByProfile,
            bottleneckProfileId: bottleneck?.profileId
        )
    }

    private static func percentile(_ sorted: [Int], p: Double) -> Int? {
        guard !sorted.isEmpty else { return nil }
        let clampedP = max(0.0, min(1.0, p))
        let rank = Int(ceil(clampedP * Double(sorted.count)))
        let index = min(sorted.count - 1, max(0, rank - 1))
        return sorted[index]
    }

    private static func computeJitter(_ chronologicalLatencies: [Int]) -> Double? {
        guard !chronologicalLatencies.isEmpty else { return nil }
        guard chronologicalLatencies.count > 1 else { return 0.0 }
        var totalDiff = 0.0
        for index in 1..<chronologicalLatencies.count {
            totalDiff += abs(Double(chronologicalLatencies[index] - chronologicalLatencies[index - 1]))
        }
        return totalDiff / Double(chronologicalLatencies.count - 1)
    }
}
