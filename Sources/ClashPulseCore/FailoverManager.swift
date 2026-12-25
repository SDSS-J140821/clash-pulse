import Foundation

public struct FailoverNodeSnapshot: Equatable, Hashable, Sendable {
    public let nodeName: String
    public let healthScore: Int
    public let healthLevel: HealthLevel
    public let p95Ms: Int?
    public let slowThresholdMs: Int?
    public let consecutiveTrailingFailures: Int

    public init(
        nodeName: String,
        healthScore: Int,
        healthLevel: HealthLevel,
        p95Ms: Int? = nil,
        slowThresholdMs: Int? = nil,
        consecutiveTrailingFailures: Int = 0
    ) {
        self.nodeName = nodeName
        self.healthScore = healthScore
        self.healthLevel = healthLevel
        self.p95Ms = p95Ms
        self.slowThresholdMs = slowThresholdMs
        self.consecutiveTrailingFailures = consecutiveTrailingFailures
    }

    public init(metrics: NodeProfileMetrics, slowThresholdMs: Int) {
        self.init(
            nodeName: metrics.nodeName,
            healthScore: metrics.healthScore,
            healthLevel: metrics.healthLevel,
            p95Ms: metrics.p95Ms,
            slowThresholdMs: slowThresholdMs,
            consecutiveTrailingFailures: metrics.consecutiveTrailingFailures
        )
    }

    public init(summary: NodeOverallSummary, slowThresholdsByProfileId: [String: Int]) {
        let maxTrailingFailures = summary.perProfileMetrics.values
            .map(\.consecutiveTrailingFailures)
            .max() ?? 0

        let breached = summary.perProfileMetrics.compactMap { entry -> (profileId: String, p95: Int, threshold: Int, excess: Int)? in
            let (profileId, metric) = entry
            guard metric.healthLevel != .unknown,
                  let p95 = metric.p95Ms,
                  let threshold = slowThresholdsByProfileId[profileId],
                  p95 > threshold else {
                return nil
            }
            return (profileId: profileId, p95: p95, threshold: threshold, excess: p95 - threshold)
        }
        let worstSlow = breached.max { lhs, rhs in
            if lhs.excess != rhs.excess {
                return lhs.excess < rhs.excess
            }
            return lhs.profileId > rhs.profileId
        }

        self.init(
            nodeName: summary.nodeName,
            healthScore: summary.overallScore,
            healthLevel: summary.overallLevel,
            p95Ms: worstSlow?.p95,
            slowThresholdMs: worstSlow?.threshold,
            consecutiveTrailingFailures: maxTrailingFailures
        )
    }
}

public enum FailoverAction: Equatable, Hashable, Sendable {
    case none
    case alert(currentNode: String, recommendedNode: String?, reason: String)
    case autoSwitch(to: String, reason: String)
}

public struct FailoverManager: Sendable {
    public var settings: FailoverSettings
    public var alertCooldownSeconds: TimeInterval
    public private(set) var trackedNodeName: String?
    public private(set) var trackedGroupName: String?
    public private(set) var trackedViewScope: String?
    public private(set) var consecutiveDegradedCycles: Int = 0
    public private(set) var lastAlertAt: Date?
    public private(set) var lastAutoSwitchAt: Date?

    public init(
        settings: FailoverSettings = FailoverSettings(),
        alertCooldownSeconds: TimeInterval = 300
    ) {
        self.settings = settings
        self.alertCooldownSeconds = max(0, alertCooldownSeconds)
    }

    public static func degradationReason(for snapshot: FailoverNodeSnapshot) -> String? {
        guard snapshot.healthLevel != .unknown else { return nil }

        var reasons: [String] = []
        if snapshot.consecutiveTrailingFailures >= 2 {
            reasons.append("连续失败 \(snapshot.consecutiveTrailingFailures) 次")
        }
        if let p95 = snapshot.p95Ms, let threshold = snapshot.slowThresholdMs, p95 > threshold {
            reasons.append("P95 延迟 \(p95)ms 超过阈值 \(threshold)ms")
        }
        if snapshot.healthScore < 60 {
            reasons.append("健康分 \(snapshot.healthScore) 低于 60")
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: "，")
    }

    public mutating func evaluate(
        current: FailoverNodeSnapshot,
        candidates: [FailoverNodeSnapshot],
        groupName: String? = nil,
        viewScope: String? = nil,
        autoSwitchEligibleNodes: Set<String>? = nil,
        at now: Date = Date()
    ) -> FailoverAction {
        if trackedNodeName != current.nodeName
            || trackedGroupName != groupName
            || trackedViewScope != viewScope {
            trackedNodeName = current.nodeName
            trackedGroupName = groupName
            trackedViewScope = viewScope
            consecutiveDegradedCycles = 0
            lastAlertAt = nil
        }

        guard current.healthLevel != .unknown else {
            return .none
        }

        guard let reason = Self.degradationReason(for: current) else {
            if current.consecutiveTrailingFailures == 1 {
                consecutiveDegradedCycles = 1
            } else {
                consecutiveDegradedCycles = 0
            }
            return .none
        }

        consecutiveDegradedCycles += 1

        let rankedAlternatives = candidates
            .filter { $0.nodeName != current.nodeName && $0.healthLevel != .unknown }
            .sorted { lhs, rhs in
                if lhs.healthScore != rhs.healthScore {
                    return lhs.healthScore > rhs.healthScore
                }
                if lhs.healthLevel != rhs.healthLevel {
                    return lhs.healthLevel > rhs.healthLevel
                }
                let lhsP95 = lhs.p95Ms ?? Int.max
                let rhsP95 = rhs.p95Ms ?? Int.max
                if lhsP95 != rhsP95 {
                    return lhsP95 < rhsP95
                }
                return lhs.nodeName < rhs.nodeName
            }

        let switchCooldownElapsed: Bool
        if let lastAutoSwitchAt {
            switchCooldownElapsed = now.timeIntervalSince(lastAutoSwitchAt) >= TimeInterval(settings.cooldownSeconds)
        } else {
            switchCooldownElapsed = true
        }

        if settings.autoSwitchEnabled,
           consecutiveDegradedCycles >= settings.consecutiveFailuresForSwitch,
           switchCooldownElapsed {
            let eligibleCandidates: [FailoverNodeSnapshot]
            if let autoSwitchEligibleNodes {
                eligibleCandidates = rankedAlternatives.filter { autoSwitchEligibleNodes.contains($0.nodeName) }
            } else {
                eligibleCandidates = rankedAlternatives
            }

            if let best = eligibleCandidates.first(where: { candidate in
                candidate.healthLevel == .good
                    && candidate.healthScore >= 85
                    && (candidate.healthScore - current.healthScore) >= settings.minScoreAdvantageToSwitch
            }) {
                return .autoSwitch(to: best.nodeName, reason: reason)
            }
        }

        let alertCooldownElapsed: Bool
        if let lastAlertAt {
            alertCooldownElapsed = now.timeIntervalSince(lastAlertAt) >= alertCooldownSeconds
        } else {
            alertCooldownElapsed = true
        }

        if settings.alertsEnabled,
           consecutiveDegradedCycles >= settings.consecutiveFailuresForAlert,
           alertCooldownElapsed {
            let recommended = rankedAlternatives.first { candidate in
                candidate.healthScore > current.healthScore && candidate.healthLevel != .bad
            }?.nodeName
            lastAlertAt = now
            return .alert(currentNode: current.nodeName, recommendedNode: recommended, reason: reason)
        }

        return .none
    }

    public mutating func evaluate(
        currentMetrics: NodeProfileMetrics,
        candidateMetrics: [NodeProfileMetrics],
        slowThresholdMs: Int,
        groupName: String? = nil,
        viewScope: String? = nil,
        autoSwitchEligibleNodes: Set<String>? = nil,
        at now: Date = Date()
    ) -> FailoverAction {
        let current = FailoverNodeSnapshot(metrics: currentMetrics, slowThresholdMs: slowThresholdMs)
        let candidates = candidateMetrics.map {
            FailoverNodeSnapshot(metrics: $0, slowThresholdMs: slowThresholdMs)
        }
        return evaluate(
            current: current,
            candidates: candidates,
            groupName: groupName,
            viewScope: viewScope,
            autoSwitchEligibleNodes: autoSwitchEligibleNodes,
            at: now
        )
    }

    public mutating func evaluate(
        currentSummary: NodeOverallSummary,
        candidateSummaries: [NodeOverallSummary],
        slowThresholdsByProfileId: [String: Int],
        groupName: String? = nil,
        viewScope: String? = nil,
        autoSwitchEligibleNodes: Set<String>? = nil,
        at now: Date = Date()
    ) -> FailoverAction {
        let current = FailoverNodeSnapshot(
            summary: currentSummary,
            slowThresholdsByProfileId: slowThresholdsByProfileId
        )
        let candidates = candidateSummaries.map {
            FailoverNodeSnapshot(summary: $0, slowThresholdsByProfileId: slowThresholdsByProfileId)
        }
        return evaluate(
            current: current,
            candidates: candidates,
            groupName: groupName,
            viewScope: viewScope,
            autoSwitchEligibleNodes: autoSwitchEligibleNodes,
            at: now
        )
    }

    public mutating func recordAutoSwitchSuccess(
        to nodeName: String,
        groupName: String? = nil,
        viewScope: String? = nil,
        at now: Date = Date()
    ) {
        lastAutoSwitchAt = now
        consecutiveDegradedCycles = 0
        trackedNodeName = nodeName
        if let groupName {
            trackedGroupName = groupName
        }
        if let viewScope {
            trackedViewScope = viewScope
        }
        lastAlertAt = nil
    }

    public mutating func resetStreak() {
        consecutiveDegradedCycles = 0
        trackedNodeName = nil
        trackedGroupName = nil
        trackedViewScope = nil
        lastAlertAt = nil
    }

    public mutating func resetAll() {
        resetStreak()
        lastAutoSwitchAt = nil
    }
}

public struct MultiGroupFailoverCoordinator: Sendable {
    public var baseSettings: FailoverSettings
    public var alertCooldownSeconds: TimeInterval
    private var managers: [String: FailoverManager] = [:]

    public init(
        baseSettings: FailoverSettings = FailoverSettings(),
        alertCooldownSeconds: TimeInterval = 300
    ) {
        self.baseSettings = baseSettings
        self.alertCooldownSeconds = max(0, alertCooldownSeconds)
    }

    public mutating func evaluate(
        groupName: String,
        current: FailoverNodeSnapshot,
        candidates: [FailoverNodeSnapshot],
        viewScope: String? = nil,
        autoSwitchEnabled: Bool,
        alertsEnabled: Bool? = nil,
        autoSwitchEligibleNodes: Set<String>? = nil,
        at now: Date = Date()
    ) -> FailoverAction {
        var groupSettings = baseSettings
        groupSettings.autoSwitchEnabled = autoSwitchEnabled
        groupSettings.alertsEnabled = alertsEnabled ?? baseSettings.alertsEnabled

        var manager = managers[groupName] ?? FailoverManager(
            settings: groupSettings,
            alertCooldownSeconds: alertCooldownSeconds
        )
        manager.settings = groupSettings
        manager.alertCooldownSeconds = alertCooldownSeconds

        let action = manager.evaluate(
            current: current,
            candidates: candidates,
            groupName: groupName,
            viewScope: viewScope,
            autoSwitchEligibleNodes: autoSwitchEligibleNodes,
            at: now
        )
        managers[groupName] = manager
        return action
    }

    public mutating func evaluate(
        groupName: String,
        currentMetrics: NodeProfileMetrics,
        candidateMetrics: [NodeProfileMetrics],
        slowThresholdMs: Int,
        viewScope: String? = nil,
        autoSwitchEnabled: Bool,
        alertsEnabled: Bool? = nil,
        autoSwitchEligibleNodes: Set<String>? = nil,
        at now: Date = Date()
    ) -> FailoverAction {
        let current = FailoverNodeSnapshot(metrics: currentMetrics, slowThresholdMs: slowThresholdMs)
        let candidates = candidateMetrics.map {
            FailoverNodeSnapshot(metrics: $0, slowThresholdMs: slowThresholdMs)
        }
        return evaluate(
            groupName: groupName,
            current: current,
            candidates: candidates,
            viewScope: viewScope,
            autoSwitchEnabled: autoSwitchEnabled,
            alertsEnabled: alertsEnabled,
            autoSwitchEligibleNodes: autoSwitchEligibleNodes,
            at: now
        )
    }

    public mutating func evaluate(
        groupName: String,
        currentSummary: NodeOverallSummary,
        candidateSummaries: [NodeOverallSummary],
        slowThresholdsByProfileId: [String: Int],
        viewScope: String? = nil,
        autoSwitchEnabled: Bool,
        alertsEnabled: Bool? = nil,
        autoSwitchEligibleNodes: Set<String>? = nil,
        at now: Date = Date()
    ) -> FailoverAction {
        let current = FailoverNodeSnapshot(
            summary: currentSummary,
            slowThresholdsByProfileId: slowThresholdsByProfileId
        )
        let candidates = candidateSummaries.map {
            FailoverNodeSnapshot(summary: $0, slowThresholdsByProfileId: slowThresholdsByProfileId)
        }
        return evaluate(
            groupName: groupName,
            current: current,
            candidates: candidates,
            viewScope: viewScope,
            autoSwitchEnabled: autoSwitchEnabled,
            alertsEnabled: alertsEnabled,
            autoSwitchEligibleNodes: autoSwitchEligibleNodes,
            at: now
        )
    }

    public mutating func recordAutoSwitchSuccess(
        groupName: String,
        to nodeName: String,
        viewScope: String? = nil,
        at now: Date = Date()
    ) {
        var manager = managers[groupName] ?? FailoverManager(
            settings: baseSettings,
            alertCooldownSeconds: alertCooldownSeconds
        )
        manager.recordAutoSwitchSuccess(
            to: nodeName,
            groupName: groupName,
            viewScope: viewScope,
            at: now
        )
        managers[groupName] = manager
    }

    public mutating func resetStreak(forGroup groupName: String) {
        managers[groupName]?.resetStreak()
    }

    public mutating func resetAllStreaks() {
        for key in managers.keys {
            managers[key]?.resetStreak()
        }
    }

    public mutating func resetAll() {
        managers.removeAll()
    }

    public func state(forGroup groupName: String) -> FailoverManager? {
        managers[groupName]
    }

    public func consecutiveDegradedCycles(forGroup groupName: String) -> Int {
        managers[groupName]?.consecutiveDegradedCycles ?? 0
    }

    public func lastAutoSwitchAt(forGroup groupName: String) -> Date? {
        managers[groupName]?.lastAutoSwitchAt
    }

    public func trackedNodeName(forGroup groupName: String) -> String? {
        managers[groupName]?.trackedNodeName
    }
}
