import Foundation

public enum GuardGroupInactiveReason: Equatable, Hashable, Sendable {
    case probingPaused
    case noEnabledProfiles
    case insufficientStarredNodes(current: Int, required: Int)
}

public enum GuardScopeFallback: Equatable, Hashable, Sendable {
    case disabledProfile(profileId: String, profileName: String)
    case missingProfile(profileId: String)
}

public struct GuardGroupState: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { groupName }

    public let groupName: String
    public let resolvedPolicy: GroupFailoverPolicy
    public let starredCount: Int
    public let requiredStarredCount: Int
    public let inactiveReasons: [GuardGroupInactiveReason]
    public let scopeFallback: GuardScopeFallback?
    public let isInCooldown: Bool
    public let lastAutoSwitchAt: Date?

    public init(
        groupName: String,
        resolvedPolicy: GroupFailoverPolicy,
        starredCount: Int,
        requiredStarredCount: Int = GuardStatusEvaluator.minimumStarredNodes,
        inactiveReasons: [GuardGroupInactiveReason] = [],
        scopeFallback: GuardScopeFallback? = nil,
        isInCooldown: Bool = false,
        lastAutoSwitchAt: Date? = nil
    ) {
        self.groupName = groupName
        self.resolvedPolicy = resolvedPolicy
        self.starredCount = starredCount
        self.requiredStarredCount = requiredStarredCount
        self.inactiveReasons = inactiveReasons
        self.scopeFallback = scopeFallback
        self.isInCooldown = isInCooldown
        self.lastAutoSwitchAt = lastAutoSwitchAt
    }

    /// Cooldown is a normal anti-flapping protection state and never marks a guard inactive.
    public var isEffective: Bool {
        inactiveReasons.isEmpty
    }
}

public struct GuardSummary: Equatable, Hashable, Sendable {
    public let isProbingPaused: Bool
    public let hasEnabledProfiles: Bool
    public let groups: [GuardGroupState]

    public init(
        isProbingPaused: Bool,
        hasEnabledProfiles: Bool,
        groups: [GuardGroupState]
    ) {
        self.isProbingPaused = isProbingPaused
        self.hasEnabledProfiles = hasEnabledProfiles
        self.groups = groups
    }

    public var totalEnabledCount: Int {
        groups.count
    }

    public var effectiveCount: Int {
        groups.filter(\.isEffective).count
    }

    public var hasGuardedGroups: Bool {
        !groups.isEmpty
    }

    public var isFullyEffective: Bool {
        hasGuardedGroups && effectiveCount == totalEnabledCount
    }

    public var insufficientStarredGroups: [GuardGroupState] {
        groups.filter { $0.starredCount < $0.requiredStarredCount }
    }

    public var fallbackGroups: [GuardGroupState] {
        groups.filter { $0.scopeFallback != nil }
    }
}

public enum GuardStatusEvaluator {
    public static let minimumStarredNodes = 2

    public static func updatingAutoSwitch(
        _ enabled: Bool,
        forGroup groupName: String,
        savedPolicies: [String: GroupFailoverPolicy],
        profiles: [ProbeProfile]
    ) -> GroupFailoverPolicy {
        var updated = savedPolicies[groupName] ?? GroupFailoverPolicy.resolvedPolicy(
            forGroup: groupName,
            savedPolicies: savedPolicies,
            profiles: profiles
        )
        updated.autoSwitchEnabled = enabled
        return updated
    }

    public static func scopeFallback(
        forGroup groupName: String,
        savedPolicies: [String: GroupFailoverPolicy],
        profiles: [ProbeProfile]
    ) -> GuardScopeFallback? {
        guard let savedScopeId = savedPolicies[groupName]?.probeScopeId,
              !savedScopeId.isEmpty else {
            return nil
        }

        let enabledIds = Set(profiles.filter(\.isEnabled).map(\.id))
        if enabledIds.contains(savedScopeId) {
            return nil
        }

        if let existing = profiles.first(where: { $0.id == savedScopeId }) {
            return .disabledProfile(profileId: existing.id, profileName: existing.name)
        }
        return .missingProfile(profileId: savedScopeId)
    }

    public static func evaluate(
        snapshot: ProxiesSnapshot?,
        savedPolicies: [String: GroupFailoverPolicy],
        profiles: [ProbeProfile],
        starredNodes: Set<String>,
        isProbingPaused: Bool,
        lastAutoSwitchAtByGroup: [String: Date] = [:],
        cooldownSeconds: Int = 300,
        at now: Date = Date()
    ) -> GuardSummary {
        let enabledProfiles = profiles.filter(\.isEnabled)
        let hasEnabledProfiles = !enabledProfiles.isEmpty

        guard let snapshot else {
            return GuardSummary(
                isProbingPaused: isProbingPaused,
                hasEnabledProfiles: hasEnabledProfiles,
                groups: []
            )
        }

        var groupStates: [GuardGroupState] = []
        for group in snapshot.selectorGroups {
            let resolved = GroupFailoverPolicy.resolvedPolicy(
                forGroup: group.name,
                savedPolicies: savedPolicies,
                profiles: profiles
            )
            guard resolved.autoSwitchEnabled else { continue }

            let members = Set(snapshot.probeableMembers(inGroup: group.name))
            let starredCount = members.intersection(starredNodes).count

            var inactiveReasons: [GuardGroupInactiveReason] = []
            if isProbingPaused {
                inactiveReasons.append(.probingPaused)
            }
            if !hasEnabledProfiles {
                inactiveReasons.append(.noEnabledProfiles)
            }
            if starredCount < minimumStarredNodes {
                inactiveReasons.append(
                    .insufficientStarredNodes(current: starredCount, required: minimumStarredNodes)
                )
            }

            let lastAutoSwitchAt = lastAutoSwitchAtByGroup[group.name]
            let isInCooldown: Bool
            if let lastAutoSwitchAt, cooldownSeconds > 0 {
                let elapsed = now.timeIntervalSince(lastAutoSwitchAt)
                isInCooldown = elapsed >= 0 && elapsed < TimeInterval(cooldownSeconds)
            } else {
                isInCooldown = false
            }

            let fallback = scopeFallback(
                forGroup: group.name,
                savedPolicies: savedPolicies,
                profiles: profiles
            )

            groupStates.append(
                GuardGroupState(
                    groupName: group.name,
                    resolvedPolicy: resolved,
                    starredCount: starredCount,
                    requiredStarredCount: minimumStarredNodes,
                    inactiveReasons: inactiveReasons,
                    scopeFallback: fallback,
                    isInCooldown: isInCooldown,
                    lastAutoSwitchAt: lastAutoSwitchAt
                )
            )
        }

        return GuardSummary(
            isProbingPaused: isProbingPaused,
            hasEnabledProfiles: hasEnabledProfiles,
            groups: groupStates
        )
    }

    public static func guardedGroupsUsingScope(
        profileId: String,
        orderedGroupNames: [String],
        savedPolicies: [String: GroupFailoverPolicy]
    ) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []

        for name in orderedGroupNames {
            if savedPolicies[name]?.autoSwitchEnabled == true,
               savedPolicies[name]?.probeScopeId == profileId,
               seen.insert(name).inserted {
                result.append(name)
            }
        }

        let remaining = savedPolicies.keys
            .filter { name in
                !seen.contains(name)
                    && savedPolicies[name]?.autoSwitchEnabled == true
                    && savedPolicies[name]?.probeScopeId == profileId
            }
            .sorted()
        result.append(contentsOf: remaining)
        return result
    }

    public static func tooltipText(
        for summary: GuardSummary,
        profiles: [ProbeProfile]
    ) -> String {
        let enabledProfilesById = Dictionary(
            uniqueKeysWithValues: profiles.filter(\.isEnabled).map { ($0.id, $0) }
        )

        var lines: [String] = []
        for state in summary.groups {
            let scopeName: String
            if let scopeId = state.resolvedPolicy.probeScopeId,
               let profile = enabledProfilesById[scopeId] {
                scopeName = "按 \(profile.name)"
            } else {
                scopeName = "按综合"
            }

            let fallbackSuffix: String
            switch state.scopeFallback {
            case .disabledProfile(_, let name):
                fallbackSuffix = "，原「\(name)」已禁用"
            case .missingProfile:
                fallbackSuffix = "，原探针已移除"
            case nil:
                fallbackSuffix = ""
            }

            if state.isEffective {
                let cooldownSuffix = state.isInCooldown ? " · 冷却中" : ""
                lines.append("• \(state.groupName)：生效（\(scopeName)\(fallbackSuffix)\(cooldownSuffix)）")
            } else {
                let reasonTexts = state.inactiveReasons.map { reason -> String in
                    switch reason {
                    case .probingPaused:
                        return "已暂停"
                    case .noEnabledProfiles:
                        return "无启用探针"
                    case .insufficientStarredNodes(let current, let required):
                        return "缺星 \(current)/\(required)"
                    }
                }
                lines.append("• \(state.groupName)：\(reasonTexts.joined(separator: "、"))（\(scopeName)\(fallbackSuffix)）")
            }
        }

        lines.append(summary.hasEnabledProfiles ? "点击进入守护设置" : "点击去启用探针")
        return lines.joined(separator: "\n")
    }
}
