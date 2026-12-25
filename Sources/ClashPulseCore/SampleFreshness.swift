import Foundation

public enum SampleFreshnessState: Equatable, Hashable, Sendable {
    case noData
    case fresh
    case partiallyStale(staleCount: Int, totalScoredCount: Int)
    case allStale
}

public struct ProfileSampleFreshness: Equatable, Hashable, Sendable {
    public let latestSampleAt: Date?
    public let isStale: Bool
    public let state: SampleFreshnessState

    public init(latestSampleAt: Date?, isStale: Bool, state: SampleFreshnessState) {
        self.latestSampleAt = latestSampleAt
        self.isStale = isStale
        self.state = state
    }
}

public struct OverallSampleFreshness: Equatable, Hashable, Sendable {
    public let state: SampleFreshnessState
    public let latestSampleAt: Date?
    public let oldestScoredSampleAt: Date?
    public let staleProfileIds: Set<String>
    public let scoredProfileCount: Int
    public let perProfileLatestAt: [String: Date]

    public init(
        state: SampleFreshnessState,
        latestSampleAt: Date?,
        oldestScoredSampleAt: Date?,
        staleProfileIds: Set<String>,
        scoredProfileCount: Int,
        perProfileLatestAt: [String: Date]
    ) {
        self.state = state
        self.latestSampleAt = latestSampleAt
        self.oldestScoredSampleAt = oldestScoredSampleAt
        self.staleProfileIds = staleProfileIds
        self.scoredProfileCount = scoredProfileCount
        self.perProfileLatestAt = perProfileLatestAt
    }
}

public enum SampleFreshnessEvaluator {
    private static let formatterLock = NSLock()
    private static let shortFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private static let detailedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    public static func staleThresholdSeconds(
        probeIntervalSeconds: Int,
        enabledProfileCount: Int
    ) -> TimeInterval {
        let activeInterval = TimeInterval(max(5, probeIntervalSeconds))
        let bgInterval = max(90.0, activeInterval * 3.0)
        let roundRobinCycle = activeInterval * TimeInterval(max(1, enabledProfileCount))
        return max(bgInterval, roundRobinCycle) * 1.5
    }

    public static func evaluateProfile(
        _ metrics: NodeProfileMetrics?,
        thresholdSeconds: TimeInterval,
        at now: Date = Date()
    ) -> ProfileSampleFreshness {
        guard let metrics,
              metrics.healthLevel != .unknown,
              let latest = metrics.recentSamples.last?.timestamp else {
            return ProfileSampleFreshness(
                latestSampleAt: nil,
                isStale: false,
                state: .noData
            )
        }

        let age = now.timeIntervalSince(latest)
        let isStale = age >= thresholdSeconds
        return ProfileSampleFreshness(
            latestSampleAt: latest,
            isStale: isStale,
            state: isStale ? .allStale : .fresh
        )
    }

    public static func evaluateOverall(
        _ summary: NodeOverallSummary?,
        enabledProfileIds: [String],
        thresholdSeconds: TimeInterval,
        at now: Date = Date()
    ) -> OverallSampleFreshness {
        guard let summary else {
            return OverallSampleFreshness(
                state: .noData,
                latestSampleAt: nil,
                oldestScoredSampleAt: nil,
                staleProfileIds: [],
                scoredProfileCount: 0,
                perProfileLatestAt: [:]
            )
        }

        var perProfileLatestAt: [String: Date] = [:]
        var staleProfileIds: Set<String> = []
        for profileId in enabledProfileIds {
            guard let metric = summary.perProfileMetrics[profileId],
                  metric.healthLevel != .unknown,
                  let latest = metric.recentSamples.last?.timestamp else {
                continue
            }
            perProfileLatestAt[profileId] = latest
            if now.timeIntervalSince(latest) >= thresholdSeconds {
                staleProfileIds.insert(profileId)
            }
        }

        guard !perProfileLatestAt.isEmpty else {
            return OverallSampleFreshness(
                state: .noData,
                latestSampleAt: nil,
                oldestScoredSampleAt: nil,
                staleProfileIds: [],
                scoredProfileCount: 0,
                perProfileLatestAt: [:]
            )
        }

        let latestSampleAt = perProfileLatestAt.values.max()
        let oldestScoredSampleAt = perProfileLatestAt.values.min()
        let scoredCount = perProfileLatestAt.count
        let state: SampleFreshnessState
        if staleProfileIds.isEmpty {
            state = .fresh
        } else if staleProfileIds.count == scoredCount {
            state = .allStale
        } else {
            state = .partiallyStale(staleCount: staleProfileIds.count, totalScoredCount: scoredCount)
        }

        return OverallSampleFreshness(
            state: state,
            latestSampleAt: latestSampleAt,
            oldestScoredSampleAt: oldestScoredSampleAt,
            staleProfileIds: staleProfileIds,
            scoredProfileCount: scoredCount,
            perProfileLatestAt: perProfileLatestAt
        )
    }

    public static func shortTimeString(_ date: Date) -> String {
        formatterLock.withLock {
            shortFormatter.string(from: date)
        }
    }

    public static func detailedTimeString(_ date: Date) -> String {
        formatterLock.withLock {
            detailedFormatter.string(from: date)
        }
    }

    public static func thresholdDescription(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let remainingSeconds = total % 60
        if minutes == 0 {
            return "\(remainingSeconds) 秒"
        }
        if remainingSeconds == 0 {
            return "\(minutes) 分钟"
        }
        return "\(minutes) 分 \(remainingSeconds) 秒"
    }

    public static func nextVisualBoundaryDate(
        sampleDates: [Date],
        staleThresholdSeconds: TimeInterval,
        cooldownStartDates: [Date],
        cooldownSeconds: Int,
        at now: Date = Date()
    ) -> Date? {
        var earliest: Date?

        if staleThresholdSeconds > 0 {
            for sampleDate in sampleDates {
                let expiry = sampleDate.addingTimeInterval(staleThresholdSeconds)
                if expiry > now, earliest == nil || expiry < earliest! {
                    earliest = expiry
                }
            }
        }

        if cooldownSeconds > 0 {
            let cooldownInterval = TimeInterval(cooldownSeconds)
            for startDate in cooldownStartDates {
                let expiry = startDate.addingTimeInterval(cooldownInterval)
                if expiry > now, earliest == nil || expiry < earliest! {
                    earliest = expiry
                }
            }
        }

        return earliest
    }
}
