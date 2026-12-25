import XCTest
@testable import ClashPulseCore

final class GuardStatusTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeSnapshot() -> ProxiesSnapshot {
        let nodes: [String: ProxyNode] = [
            "HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks"),
            "SG-01": ProxyNode(name: "SG-01", type: "Shadowsocks"),
            "JP-01": ProxyNode(name: "JP-01", type: "Shadowsocks"),
            "US-01": ProxyNode(name: "US-01", type: "Shadowsocks")
        ]
        let groups: [String: ProxyGroup] = [
            "PROXY": ProxyGroup(name: "PROXY", type: "Selector", now: "HK-01", all: ["HK-01", "SG-01", "JP-01"]),
            "AI": ProxyGroup(name: "AI", type: "Selector", now: "US-01", all: ["US-01", "SG-01"]),
            "GitHub": ProxyGroup(name: "GitHub", type: "Selector", now: "JP-01", all: ["JP-01", "HK-01"]),
            "AUTO": ProxyGroup(name: "AUTO", type: "URLTest", now: "SG-01", all: ["SG-01", "JP-01"])
        ]
        return ProxiesSnapshot(nodes: nodes, groups: groups)
    }

    private func makeProfiles(openAIEnabled: Bool = true, githubEnabled: Bool = true) -> [ProbeProfile] {
        [
            ProbeProfile(
                id: "preset.openai",
                name: "OpenAI",
                url: "https://api.openai.com/v1/models",
                slowThresholdMs: 800,
                isEnabled: openAIEnabled,
                isPreset: true
            ),
            ProbeProfile(
                id: "preset.github",
                name: "GitHub",
                url: "https://api.github.com",
                slowThresholdMs: 800,
                isEnabled: githubEnabled,
                isPreset: true
            )
        ]
    }

    func testMixedGroupsExcludeReadOnlyAndCountEffectiveVsInsufficientStars() {
        let snapshot = makeSnapshot()
        let profiles = makeProfiles()
        let policies: [String: GroupFailoverPolicy] = [
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil),
            "AI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "GitHub": GroupFailoverPolicy(autoSwitchEnabled: false, probeScopeId: "preset.github"),
            "AUTO": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)
        ]
        // PROXY has HK-01 & SG-01 starred (2/2 -> effective); AI only has SG-01 starred (1/2 -> insufficient).
        let summary = GuardStatusEvaluator.evaluate(
            snapshot: snapshot,
            savedPolicies: policies,
            profiles: profiles,
            starredNodes: ["HK-01", "SG-01"],
            isProbingPaused: false,
            at: baseDate
        )

        XCTAssertEqual(summary.totalEnabledCount, 2)
        XCTAssertEqual(summary.effectiveCount, 1)
        XCTAssertTrue(summary.hasGuardedGroups)
        XCTAssertFalse(summary.isFullyEffective)
        XCTAssertEqual(summary.groups.map(\.groupName), ["PROXY", "AI"])
        XCTAssertEqual(summary.insufficientStarredGroups.map(\.groupName), ["AI"])

        let proxy = summary.groups[0]
        XCTAssertTrue(proxy.isEffective)
        XCTAssertTrue(proxy.inactiveReasons.isEmpty)

        let ai = summary.groups[1]
        XCTAssertFalse(ai.isEffective)
        XCTAssertEqual(ai.inactiveReasons, [.insufficientStarredNodes(current: 1, required: 2)])
    }

    func testPausedProbingMarksAllGuardedGroupsInactive() {
        let snapshot = makeSnapshot()
        let profiles = makeProfiles()
        let policies: [String: GroupFailoverPolicy] = [
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil),
            "AI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai")
        ]

        let summary = GuardStatusEvaluator.evaluate(
            snapshot: snapshot,
            savedPolicies: policies,
            profiles: profiles,
            starredNodes: ["HK-01", "SG-01", "US-01"],
            isProbingPaused: true,
            at: baseDate
        )

        XCTAssertTrue(summary.isProbingPaused)
        XCTAssertEqual(summary.totalEnabledCount, 2)
        XCTAssertEqual(summary.effectiveCount, 0)
        XCTAssertTrue(summary.groups.allSatisfy { $0.inactiveReasons == [.probingPaused] })

        let tooltip = GuardStatusEvaluator.tooltipText(for: summary, profiles: profiles)
        XCTAssertTrue(tooltip.contains("已暂停"))
        XCTAssertTrue(tooltip.contains("点击进入守护设置"))
    }

    func testZeroEnabledProfilesMarksAllGuardedGroupsInactiveAndPromptsEnabling() {
        let snapshot = makeSnapshot()
        let profiles = makeProfiles(openAIEnabled: false, githubEnabled: false)
        let policies: [String: GroupFailoverPolicy] = [
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil),
            "AI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai")
        ]

        let summary = GuardStatusEvaluator.evaluate(
            snapshot: snapshot,
            savedPolicies: policies,
            profiles: profiles,
            starredNodes: ["HK-01", "SG-01", "US-01"],
            isProbingPaused: false,
            at: baseDate
        )

        XCTAssertFalse(summary.hasEnabledProfiles)
        XCTAssertEqual(summary.totalEnabledCount, 2)
        XCTAssertEqual(summary.effectiveCount, 0)
        XCTAssertTrue(summary.groups.allSatisfy { $0.inactiveReasons.contains(.noEnabledProfiles) })

        let tooltip = GuardStatusEvaluator.tooltipText(for: summary, profiles: profiles)
        XCTAssertTrue(tooltip.contains("无启用探针"))
        XCTAssertTrue(tooltip.contains("点击去启用探针"))
    }

    func testCooldownCountsAsEffectiveAndExpiresAfterCooldownWindow() {
        let snapshot = makeSnapshot()
        let profiles = makeProfiles()
        let policies: [String: GroupFailoverPolicy] = [
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)
        ]
        let switchedAt = baseDate

        let duringCooldown = GuardStatusEvaluator.evaluate(
            snapshot: snapshot,
            savedPolicies: policies,
            profiles: profiles,
            starredNodes: ["HK-01", "SG-01"],
            isProbingPaused: false,
            lastAutoSwitchAtByGroup: ["PROXY": switchedAt],
            cooldownSeconds: 300,
            at: switchedAt.addingTimeInterval(120)
        )
        XCTAssertEqual(duringCooldown.effectiveCount, 1)
        XCTAssertTrue(duringCooldown.isFullyEffective)
        XCTAssertTrue(duringCooldown.groups[0].isEffective)
        XCTAssertTrue(duringCooldown.groups[0].isInCooldown)
        XCTAssertEqual(duringCooldown.groups[0].lastAutoSwitchAt, switchedAt)

        let cooldownTooltip = GuardStatusEvaluator.tooltipText(for: duringCooldown, profiles: profiles)
        XCTAssertTrue(cooldownTooltip.contains("生效"))
        XCTAssertTrue(cooldownTooltip.contains("冷却中"))

        let afterCooldown = GuardStatusEvaluator.evaluate(
            snapshot: snapshot,
            savedPolicies: policies,
            profiles: profiles,
            starredNodes: ["HK-01", "SG-01"],
            isProbingPaused: false,
            lastAutoSwitchAtByGroup: ["PROXY": switchedAt],
            cooldownSeconds: 300,
            at: switchedAt.addingTimeInterval(300)
        )
        XCTAssertTrue(afterCooldown.groups[0].isEffective)
        XCTAssertFalse(afterCooldown.groups[0].isInCooldown)

        let postTooltip = GuardStatusEvaluator.tooltipText(for: afterCooldown, profiles: profiles)
        XCTAssertFalse(postTooltip.contains("冷却中"))
    }

    func testScopeFallbackDistinguishesDisabledVsMissingAndRestoresWhenReEnabled() {
        let snapshot = makeSnapshot()
        let policies: [String: GroupFailoverPolicy] = [
            "AI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "custom.deleted")
        ]

        let disabledProfiles = makeProfiles(openAIEnabled: false, githubEnabled: true)
        let summaryDisabled = GuardStatusEvaluator.evaluate(
            snapshot: snapshot,
            savedPolicies: policies,
            profiles: disabledProfiles,
            starredNodes: ["HK-01", "SG-01", "US-01"],
            isProbingPaused: false,
            at: baseDate
        )

        XCTAssertEqual(summaryDisabled.fallbackGroups.map(\.groupName), ["PROXY", "AI"])
        XCTAssertEqual(
            GuardStatusEvaluator.scopeFallback(forGroup: "AI", savedPolicies: policies, profiles: disabledProfiles),
            .disabledProfile(profileId: "preset.openai", profileName: "OpenAI")
        )
        XCTAssertEqual(
            GuardStatusEvaluator.scopeFallback(forGroup: "PROXY", savedPolicies: policies, profiles: disabledProfiles),
            .missingProfile(profileId: "custom.deleted")
        )
        XCTAssertTrue(summaryDisabled.isFullyEffective)

        let tooltip = GuardStatusEvaluator.tooltipText(for: summaryDisabled, profiles: disabledProfiles)
        XCTAssertTrue(tooltip.contains("原「OpenAI」已禁用"))
        XCTAssertTrue(tooltip.contains("原探针已移除"))
        XCTAssertTrue(tooltip.contains("按综合"))

        // Re-enabling OpenAI clears its fallback while leaving the deleted reference intact.
        let reEnabledProfiles = makeProfiles(openAIEnabled: true, githubEnabled: true)
        XCTAssertNil(
            GuardStatusEvaluator.scopeFallback(forGroup: "AI", savedPolicies: policies, profiles: reEnabledProfiles)
        )
        XCTAssertEqual(
            GuardStatusEvaluator.scopeFallback(forGroup: "PROXY", savedPolicies: policies, profiles: reEnabledProfiles),
            .missingProfile(profileId: "custom.deleted")
        )
    }

    func testGuardedGroupsUsingScopePreservesOrderAndExcludesDisabledAutoSwitch() {
        let policies: [String: GroupFailoverPolicy] = [
            "Zeta": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "Alpha": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "AI": GroupFailoverPolicy(autoSwitchEnabled: false, probeScopeId: "preset.openai"),
            "GitHub": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.github")
        ]

        let affected = GuardStatusEvaluator.guardedGroupsUsingScope(
            profileId: "preset.openai",
            orderedGroupNames: ["PROXY", "AI"],
            savedPolicies: policies
        )
        XCTAssertEqual(affected, ["PROXY", "Alpha", "Zeta"])
    }

    func testUpdatingAutoSwitchPreservesDisabledSavedProbeScopeId() {
        let disabledProfiles = makeProfiles(openAIEnabled: false, githubEnabled: true)
        let saved: [String: GroupFailoverPolicy] = [
            "AI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai")
        ]

        // Turning autoSwitch off and back on must NOT overwrite the saved disabled probeScopeId with nil.
        let turnedOff = GuardStatusEvaluator.updatingAutoSwitch(
            false,
            forGroup: "AI",
            savedPolicies: saved,
            profiles: disabledProfiles
        )
        XCTAssertEqual(turnedOff, GroupFailoverPolicy(autoSwitchEnabled: false, probeScopeId: "preset.openai"))

        let turnedBackOn = GuardStatusEvaluator.updatingAutoSwitch(
            true,
            forGroup: "AI",
            savedPolicies: ["AI": turnedOff],
            profiles: disabledProfiles
        )
        XCTAssertEqual(turnedBackOn, GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"))

        // Re-enabling the profile restores original scope resolution cleanly.
        let restored = GroupFailoverPolicy.resolvedPolicy(
            forGroup: "AI",
            savedPolicies: ["AI": turnedBackOn],
            profiles: makeProfiles(openAIEnabled: true, githubEnabled: true)
        )
        XCTAssertEqual(restored.probeScopeId, "preset.openai")

        // For unsaved groups, generates default policy from bound profile and sets autoSwitchEnabled.
        let unsavedProfiles = [
            ProbeProfile(
                id: "preset.openai",
                name: "OpenAI",
                url: "https://api.openai.com/v1/models",
                boundGroupName: "OpenAI",
                isEnabled: true,
                isPreset: true
            )
        ]
        let created = GuardStatusEvaluator.updatingAutoSwitch(
            true,
            forGroup: "OpenAI",
            savedPolicies: [:],
            profiles: unsavedProfiles
        )
        XCTAssertEqual(created, GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"))
    }
}
