import ClashPulseCore
import Foundation
import Observation

@MainActor
@Observable
final class ClashPulseViewModel {
    enum ConnectionState: Equatable {
        case connecting
        case connected(version: String, endpointLabel: String)
        case disconnected(DisconnectDiagnosis)
    }

    enum ViewMode: Hashable {
        case overall
        case profile(String)
    }

    enum NodePoolFilter: String, CaseIterable, Identifiable {
        case starred = "主力池"
        case all = "全部"

        var id: String { rawValue }
    }

    enum SettingsSectionAnchor: Hashable {
        case profiles
        case groupFailover
        case probingPolicy
        case connection
    }

    struct ToastMessage: Equatable, Identifiable {
        enum Style: Equatable {
            case success
            case info
            case warning
            case error
        }

        let id = UUID()
        let text: String
        let style: Style

        var isError: Bool {
            style == .error
        }
    }

    // MARK: - Observable State

    var connectionState: ConnectionState = .connecting
    var proxiesSnapshot: ProxiesSnapshot?
    var selectedGroupName: String?
    var viewMode: ViewMode = .overall
    var poolFilter: NodePoolFilter = .starred
    var searchText: String = ""

    var profiles: [ProbeProfile]
    var starredNodes: Set<String>
    var failoverSettings: FailoverSettings
    var groupFailoverPolicies: [String: GroupFailoverPolicy]
    var controllerOverride: ControllerOverride
    var probeIntervalSeconds: Int

    var isProbingPaused: Bool = false
    var isRefreshing: Bool = false
    var isFullScanning: Bool = false
    private(set) var isReconnecting: Bool = false
    var fullScanProgressText: String?
    var showingSettings: Bool = false
    var settingsFocusSection: SettingsSectionAnchor?
    var showingQuickAddProfile: Bool = false
    var toast: ToastMessage?
    private(set) var switchingNodeByGroup: [String: String] = [:]
    private(set) var lastAutoSwitchAtByGroup: [String: Date] = [:]
    private(set) var popoverReferenceDate: Date = Date()
    @ObservationIgnored var lastUpdatedAt: Date?

    private(set) var menuBarHealthLevel: HealthLevel = .unknown
    private(set) var isMenuBarDisconnected: Bool = false
    private(set) var menuBarTitle: String = "连接中"

    private(set) var profileMetricsByNode: [String: NodeProfileMetrics] = [:]
    private(set) var overallSummariesByNode: [String: NodeOverallSummary] = [:]
    private(set) var rankedProfileMetrics: [NodeProfileMetrics] = []
    private(set) var rankedOverallSummaries: [NodeOverallSummary] = []

    // MARK: - Dependencies & Internals

    private let settingsStore: SettingsStore
    private let discovery: MihomoDiscovery
    private let notificationBridge: NotificationBridge

    private var client: (any MihomoAPI)?
    private var scheduler: ProbeScheduler?
    private var failoverCoordinator: MultiGroupFailoverCoordinator
    private var nodeSwitchState = NodeSwitchStateMachine()
    private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var monitorSleepTask: Task<Void, Never>?
    @ObservationIgnored private var popoverBoundaryTask: Task<Void, Never>?
    private var adHocProbeTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private struct OverallProbeAccumulator {
        var nodeName: String
        var profileIds: Set<String>
    }

    private var connectionGeneration: UInt64 = 0
    private var hasStarted = false
    @ObservationIgnored private(set) var isPopoverVisible: Bool = false
    @ObservationIgnored private var latestSnapshot: ProxiesSnapshot?
    @ObservationIgnored private var lastProxiesFetchAt: Date?
    @ObservationIgnored private var lastLightweightProbeAt: Date?
    @ObservationIgnored private var lightweightOverallProfileIndex: Int = 0
    @ObservationIgnored private var lastHistoryPruneAt: Date?
    private var overallProbedProfilesByGroup: [String: OverallProbeAccumulator] = [:]
    private var activeAdHocProbeCount: Int = 0
    private var isAdHocProbing: Bool { activeAdHocProbeCount > 0 }

    private var currentSnapshot: ProxiesSnapshot? {
        isPopoverVisible ? proxiesSnapshot : latestSnapshot
    }

    init(
        settingsStore: SettingsStore = SettingsStore(),
        discovery: MihomoDiscovery = MihomoDiscovery(),
        notificationBridge: NotificationBridge? = nil
    ) {
        self.settingsStore = settingsStore
        self.discovery = discovery
        self.notificationBridge = notificationBridge ?? NotificationBridge()

        self.profiles = settingsStore.probeProfiles
        self.starredNodes = settingsStore.starredNodes
        self.selectedGroupName = settingsStore.selectedGroupName
        self.failoverSettings = settingsStore.failoverSettings
        self.groupFailoverPolicies = settingsStore.groupFailoverPolicies
        self.controllerOverride = settingsStore.controllerOverride
        self.probeIntervalSeconds = settingsStore.probeIntervalSeconds
        self.failoverCoordinator = MultiGroupFailoverCoordinator(
            baseSettings: settingsStore.failoverSettings
        )
    }

    // MARK: - Computed Properties

    var enabledProfiles: [ProbeProfile] {
        profiles.filter(\.isEnabled)
    }

    var activeProfile: ProbeProfile? {
        guard case .profile(let id) = viewMode else { return nil }
        return profiles.first(where: { $0.id == id })
    }

    var selectorGroups: [ProxyGroup] {
        currentSnapshot?.selectorGroups ?? []
    }

    var readOnlyGroups: [ProxyGroup] {
        currentSnapshot?.readOnlyGroups ?? []
    }

    var monitorableGroups: [ProxyGroup] {
        currentSnapshot?.monitorableGroups ?? []
    }

    var effectiveGroup: ProxyGroup? {
        guard let name = effectiveGroupName else { return nil }
        return currentSnapshot?.groups[name]
    }

    var isEffectiveGroupSwitchable: Bool {
        effectiveGroup?.isSelector == true
    }

    var effectiveGroupName: String? {
        if let bound = activeProfile?.boundGroupName,
           !bound.isEmpty,
           currentSnapshot?.groups[bound]?.isSelector == true {
            return bound
        }
        return selectedGroupName
    }

    var activeProfileSavedBoundGroupName: String? {
        guard let bound = activeProfile?.boundGroupName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bound.isEmpty else {
            return nil
        }
        return bound
    }

    var isUsingBoundGroupOverride: Bool {
        guard let bound = activeProfileSavedBoundGroupName,
              currentSnapshot?.groups[bound]?.isSelector == true else {
            return false
        }
        return true
    }

    var isUsingStaleBoundGroupFallback: Bool {
        activeProfileSavedBoundGroupName != nil && !isUsingBoundGroupOverride
    }

    private var currentFailoverScopeKey: String {
        switch viewMode {
        case .overall:
            return "overall"
        case .profile(let id):
            return "profile:\(id)"
        }
    }

    var currentNodeName: String? {
        guard let groupName = effectiveGroupName else { return nil }
        return currentSnapshot?.groups[groupName]?.now
    }

    var currentProfileMetrics: NodeProfileMetrics? {
        guard let node = currentNodeName else { return nil }
        return profileMetricsByNode[node]
    }

    var currentOverallSummary: NodeOverallSummary? {
        guard let node = currentNodeName else { return nil }
        return overallSummariesByNode[node]
    }

    func policy(forGroup groupName: String) -> GroupFailoverPolicy {
        GroupFailoverPolicy.resolvedPolicy(
            forGroup: groupName,
            savedPolicies: groupFailoverPolicies,
            profiles: profiles
        )
    }

    var hasEnabledProfiles: Bool {
        !enabledProfiles.isEmpty
    }

    var guardedSelectorGroups: [String] {
        selectorGroups
            .map(\.name)
            .filter { policy(forGroup: $0).autoSwitchEnabled }
    }

    var guardSummary: GuardSummary {
        GuardStatusEvaluator.evaluate(
            snapshot: currentSnapshot,
            savedPolicies: groupFailoverPolicies,
            profiles: profiles,
            starredNodes: starredNodes,
            isProbingPaused: isProbingPaused,
            lastAutoSwitchAtByGroup: lastAutoSwitchAtByGroup,
            cooldownSeconds: failoverSettings.cooldownSeconds,
            at: popoverReferenceDate
        )
    }

    func scopeFallback(forGroup groupName: String) -> GuardScopeFallback? {
        GuardStatusEvaluator.scopeFallback(
            forGroup: groupName,
            savedPolicies: groupFailoverPolicies,
            profiles: profiles
        )
    }

    func isGroupInCooldown(_ groupName: String) -> Bool {
        guard let lastSwitch = lastAutoSwitchAtByGroup[groupName],
              failoverSettings.cooldownSeconds > 0 else {
            return false
        }
        let elapsed = popoverReferenceDate.timeIntervalSince(lastSwitch)
        return elapsed >= 0 && elapsed < TimeInterval(failoverSettings.cooldownSeconds)
    }

    var guardTooltipText: String {
        GuardStatusEvaluator.tooltipText(for: guardSummary, profiles: profiles)
    }

    func switchingNodeName(forGroup groupName: String?) -> String? {
        guard let groupName else { return nil }
        return switchingNodeByGroup[groupName]
    }

    func isSwitchingGroup(_ groupName: String?) -> Bool {
        switchingNodeName(forGroup: groupName) != nil
    }

    func openSettings(focus section: SettingsSectionAnchor? = nil) {
        settingsFocusSection = section
        showingSettings = true
    }

    func consumeSettingsFocusSection() -> SettingsSectionAnchor? {
        let target = settingsFocusSection
        settingsFocusSection = nil
        return target
    }

    func jumpToStarNodes(forGroup groupName: String) {
        if effectiveGroupName != groupName {
            if isUsingBoundGroupOverride {
                viewMode = .overall
            }
            selectGroup(groupName)
        }
        poolFilter = .all
        searchText = ""
        showingSettings = false
    }

    func starredNodeCount(inGroup groupName: String) -> Int {
        guard let snapshot = currentSnapshot else { return 0 }
        let members = Set(snapshot.probeableMembers(inGroup: groupName))
        return members.intersection(starredNodes).count
    }

    var isCurrentGroupStarredPoolInsufficient: Bool {
        guard isEffectiveGroupSwitchable,
              let groupName = effectiveGroupName,
              policy(forGroup: groupName).autoSwitchEnabled else {
            return false
        }
        return starredNodeCount(inGroup: groupName) < 2
    }

    func probeScopeShortName(for policy: GroupFailoverPolicy) -> String {
        if let scopeId = policy.probeScopeId,
           let profile = enabledProfiles.first(where: { $0.id == scopeId }) {
            return UIFormatters.compactNodeName(profile.name, maxLength: 8)
        }
        return "综合"
    }

    func probeScopeTagText(forGroup groupName: String) -> String {
        if scopeFallback(forGroup: groupName) != nil {
            return "回退综合"
        }
        let resolved = policy(forGroup: groupName)
        if let scopeId = resolved.probeScopeId,
           let profile = enabledProfiles.first(where: { $0.id == scopeId }) {
            return "按 \(UIFormatters.compactNodeName(profile.name, maxLength: 8))"
        }
        return "按综合"
    }

    var hasStarredInEffectiveGroup: Bool {
        guard let groupName = effectiveGroupName else { return false }
        return starredNodeCount(inGroup: groupName) > 0
    }

    var filteredProfileRows: [NodeProfileMetrics] {
        let allowed = visibleCandidateNodeSet()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        let base: [NodeProfileMetrics]
        if let allowed {
            base = rankedProfileMetrics.filter { allowed.contains($0.nodeName) }
        } else {
            base = rankedProfileMetrics
        }

        if query.isEmpty {
            return base
        }
        return base.filter { $0.nodeName.localizedCaseInsensitiveContains(query) }
    }

    var filteredOverallRows: [NodeOverallSummary] {
        let allowed = visibleCandidateNodeSet()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        let base: [NodeOverallSummary]
        if let allowed {
            base = rankedOverallSummaries.filter { allowed.contains($0.nodeName) }
        } else {
            base = rankedOverallSummaries
        }

        if query.isEmpty {
            return base
        }
        return base.filter { $0.nodeName.localizedCaseInsensitiveContains(query) }
    }

    var controllerStatusSummary: String {
        switch connectionState {
        case .connecting:
            return "正在探测 Mihomo 控制器…"
        case .connected(let version, let endpointLabel):
            return "v\(version) · \(endpointLabel)"
        case .disconnected(let diagnosis):
            return "\(diagnosis.title)：\(diagnosis.detail)"
        }
    }

    var sampleStaleThresholdSeconds: TimeInterval {
        SampleFreshnessEvaluator.staleThresholdSeconds(
            probeIntervalSeconds: probeIntervalSeconds,
            enabledProfileCount: enabledProfiles.count
        )
    }

    func profileFreshness(for metrics: NodeProfileMetrics?) -> ProfileSampleFreshness {
        SampleFreshnessEvaluator.evaluateProfile(
            metrics,
            thresholdSeconds: sampleStaleThresholdSeconds,
            at: popoverReferenceDate
        )
    }

    func overallFreshness(for summary: NodeOverallSummary?) -> OverallSampleFreshness {
        SampleFreshnessEvaluator.evaluateOverall(
            summary,
            enabledProfileIds: enabledProfiles.map(\.id),
            thresholdSeconds: sampleStaleThresholdSeconds,
            at: popoverReferenceDate
        )
    }

    var notificationsSupportedInCurrentBundle: Bool {
        NotificationBridge.isSupported
    }

    var activeViewTitle: String {
        switch viewMode {
        case .overall:
            return "综合"
        case .profile:
            return activeProfile?.name ?? "场景"
        }
    }

    // MARK: - Lifecycle

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true

        notificationBridge.onSwitchRecommendedNode = { [weak self] groupName, nodeName in
            guard let self else { return }
            Task { @MainActor in
                _ = await self.selectNode(nodeName, inGroup: groupName)
            }
        }
        notificationBridge.configureIfSupported()
        if failoverSettings.alertsEnabled
            || groupFailoverPolicies.values.contains(where: \.autoSwitchEnabled) {
            notificationBridge.requestAuthorizationIfNeeded()
        }

        await connect()
        startMonitorLoop()
    }

    func onPopoverAppear() {
        guard !isPopoverVisible else { return }
        isPopoverVisible = true
        if !Self.areSnapshotsStructurallyEqual(proxiesSnapshot, latestSnapshot) {
            proxiesSnapshot = latestSnapshot
        }
        schedulePopoverBoundaryRefreshIfNeeded()
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isPopoverVisible, generation == self.connectionGeneration else { return }
            await self.refreshCachedMetrics()
            guard self.isPopoverVisible,
                  generation == self.connectionGeneration,
                  case .connected = self.connectionState,
                  !self.isRefreshing,
                  !self.isFullScanning,
                  let client = self.client,
                  let scheduler = self.scheduler else {
                return
            }

            let isSnapshotStale: Bool
            if let lastFetch = self.lastProxiesFetchAt {
                isSnapshotStale = Date().timeIntervalSince(lastFetch) >= 10.0
            } else {
                isSnapshotStale = true
            }

            if isSnapshotStale {
                do {
                    let (snapshot, fetchSeq) = try await self.fetchProxiesSequenced(using: client)
                    guard generation == self.connectionGeneration else { return }
                    let merged = self.applyFreshProxiesSnapshot(
                        snapshot,
                        fetchSequence: fetchSeq,
                        generation: generation
                    )
                    self.reconcileSelectedGroup(with: merged)
                    await scheduler.setCurrentNode(self.currentNodeName)
                    guard generation == self.connectionGeneration else { return }
                    await self.pruneStaleHistoryIfNeeded(for: merged, in: scheduler)
                    await self.refreshCachedMetrics()
                    guard generation == self.connectionGeneration else { return }
                } catch {
                    self.handleConnectionLost(error, generation: generation)
                    return
                }
            }

            if !self.isProbingPaused {
                let hasDue = await scheduler.hasDueProfiles(
                    activeProfileId: self.activeProfileIdForScheduler(),
                    guardedProfileIds: self.guardedActiveProfileIds()
                )
                if hasDue, self.isPopoverVisible, generation == self.connectionGeneration {
                    self.wakeMonitorLoop()
                }
            }
        }
    }

    func onPopoverDisappear() {
        isPopoverVisible = false
        popoverBoundaryTask?.cancel()
        popoverBoundaryTask = nil
    }

    func retryConnectManually() async {
        guard !isReconnecting else { return }
        if case .disconnected = connectionState {
            await connect(silent: true)
        } else {
            await connect(silent: false)
        }
    }

    func connect(silent: Bool = false) async {
        adHocProbeTask?.cancel()
        adHocProbeTask = nil
        popoverBoundaryTask?.cancel()
        popoverBoundaryTask = nil
        connectionGeneration &+= 1
        let generation = connectionGeneration
        nodeSwitchState.invalidateForGenerationChange(newGeneration: generation)
        syncSwitchingState()
        if silent {
            isReconnecting = true
        } else {
            isReconnecting = false
            setConnectionState(.connecting)
        }
        defer {
            if generation == connectionGeneration {
                isReconnecting = false
            }
        }

        var attemptedEndpointLabel: String?
        do {
            let candidate = try await discovery.discoverActive(override: controllerOverride)
            guard generation == connectionGeneration else { return }
            attemptedEndpointLabel = candidate.endpoint.displayDescription

            let mihomoClient = MihomoClient(endpoint: candidate.endpoint)
            let connectFetchSeq = nodeSwitchState.allocateFetchSequence()
            async let versionTask = mihomoClient.fetchVersion()
            async let proxiesTask = mihomoClient.fetchProxies()
            let (version, snapshot) = try await (versionTask, proxiesTask)
            guard generation == connectionGeneration else { return }

            self.client = mihomoClient
            let merged = self.applyFreshProxiesSnapshot(
                snapshot,
                fetchSequence: connectFetchSeq,
                generation: generation
            )
            self.setConnectionState(
                .connected(
                    version: version.version,
                    endpointLabel: candidate.endpoint.displayDescription
                )
            )
            self.lastLightweightProbeAt = nil
            self.lastHistoryPruneAt = nil

            reconcileSelectedGroup(with: merged)
            reconcileViewMode()

            let bgInterval = max(90.0, TimeInterval(probeIntervalSeconds) * 3.0)
            let schedulerConfig = ProbeSchedulerConfig(
                activeProfileIntervalSeconds: TimeInterval(probeIntervalSeconds),
                backgroundProfileIntervalSeconds: bgInterval
            )
            let newScheduler = ProbeScheduler(
                client: mihomoClient,
                config: schedulerConfig,
                profiles: profiles,
                starredNodes: starredNodes
            )
            await newScheduler.setCurrentNode(currentNodeName)
            await newScheduler.setActiveProfile(id: activeProfileIdForScheduler())
            guard generation == connectionGeneration else { return }
            self.scheduler = newScheduler

            failoverCoordinator.baseSettings = failoverSettings
            failoverCoordinator.resetAllStreaks()
            overallProbedProfilesByGroup.removeAll()

            await refreshCachedMetrics()
            guard generation == connectionGeneration else { return }
            if !isProbingPaused {
                if !isPopoverVisible && guardedSelectorGroups.isEmpty && !failoverSettings.alertsEnabled {
                    if let currentNode = currentNodeName,
                       !currentNode.isEmpty,
                       let menuBarProfile = nextLightweightProfile(advance: false) {
                        _ = await newScheduler.probeNode(currentNode, profile: menuBarProfile)
                        guard generation == connectionGeneration else { return }
                        if case .overall = viewMode {
                            lightweightOverallProfileIndex &+= 1
                        }
                        lastLightweightProbeAt = Date()
                        lastUpdatedAt = Date()
                        await syncMenuBarStateFromScheduler()
                    }
                } else {
                    await probeActiveViewImmediately(expectedGeneration: generation)
                }
            }
            if monitorTask != nil {
                wakeMonitorLoop()
            }
        } catch {
            guard generation == connectionGeneration else { return }
            self.client = nil
            self.scheduler = nil
            self.applyProxiesSnapshot(nil, fetchedAt: nil)
            self.lastLightweightProbeAt = nil
            self.lastHistoryPruneAt = nil
            self.clearPopoverMetricCachesIfNeeded()
            let diagnosis = DisconnectClassifier.classify(
                error,
                overrideMode: controllerOverride.mode,
                endpointLabel: attemptedEndpointLabel,
                wasConnectedBefore: false
            )
            self.setConnectionState(.disconnected(diagnosis))
        }
    }

    // MARK: - Navigation & Selection Actions

    func selectViewMode(_ mode: ViewMode, syncProfilesFirst: Bool = false) {
        guard viewMode != mode || syncProfilesFirst else { return }
        let previousEffectiveGroup = effectiveGroupName
        viewMode = mode
        lastLightweightProbeAt = nil
        resetStreakIfUnguarded(forGroup: previousEffectiveGroup)
        if effectiveGroupName != previousEffectiveGroup {
            resetStreakIfUnguarded(forGroup: effectiveGroupName)
        }
        schedulePopoverBoundaryRefreshIfNeeded()
        let generation = connectionGeneration
        let currentProfiles = profiles

        adHocProbeTask?.cancel()
        adHocProbeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, generation == self.connectionGeneration else { return }
            if syncProfilesFirst {
                await self.scheduler?.updateProfiles(currentProfiles)
                guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            }
            await self.scheduler?.setActiveProfile(id: self.activeProfileIdForScheduler())
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.scheduler?.setCurrentNode(self.currentNodeName)
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.refreshCachedMetrics()
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }

            if case .profile(let id) = mode,
               self.viewMode == mode,
               let scheduler = self.scheduler,
               await scheduler.isProfileStale(id),
               !Task.isCancelled,
               generation == self.connectionGeneration,
               !self.isProbingPaused,
               !self.isFullScanning {
                await self.probeSingleProfileById(id, evaluateAfter: true, expectedGeneration: generation)
            }
        }
    }

    func selectGroup(_ groupName: String) {
        guard selectedGroupName != groupName else { return }
        if let snapshot = currentSnapshot, !snapshot.isMonitorableGroup(groupName) {
            return
        }
        let previousGroup = selectedGroupName
        resetStreakIfUnguarded(forGroup: previousGroup)
        selectedGroupName = groupName
        lastLightweightProbeAt = nil
        settingsStore.selectedGroupName = groupName
        schedulePopoverBoundaryRefreshIfNeeded()
        let generation = connectionGeneration

        adHocProbeTask?.cancel()
        adHocProbeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.scheduler?.setCurrentNode(self.currentNodeName)
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.refreshCachedMetrics()
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            if !self.isProbingPaused, !self.isFullScanning {
                await self.probeActiveViewImmediately(expectedGeneration: generation)
            }
        }
    }

    func setActiveProfileBoundGroup(_ groupName: String?) {
        guard var profile = activeProfile else { return }
        let normalized = groupName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (normalized?.isEmpty == false) ? normalized : nil
        profile.boundGroupName = target
        updateProfile(profile)
        if let target {
            showToast("已更改「\(profile.name)」绑定组 → \(target)")
        } else {
            showToast("已解除「\(profile.name)」绑定，改为跟随主策略组")
        }
    }

    func refreshNow() async {
        guard !isRefreshing, !isFullScanning, !isReconnecting else { return }
        guard case .connected = connectionState, let client else {
            await retryConnectManually()
            return
        }

        adHocProbeTask?.cancel()
        adHocProbeTask = nil
        let generation = connectionGeneration
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let (snapshot, fetchSeq) = try await fetchProxiesSequenced(using: client)
            guard generation == connectionGeneration else { return }
            let merged = applyFreshProxiesSnapshot(
                snapshot,
                fetchSequence: fetchSeq,
                generation: generation
            )
            reconcileSelectedGroup(with: merged)
            await scheduler?.setCurrentNode(currentNodeName)
            guard generation == connectionGeneration else { return }
            if let scheduler {
                await pruneStaleHistoryIfNeeded(for: merged, in: scheduler)
            }
        } catch {
            handleConnectionLost(error, generation: generation)
            return
        }

        await probeActiveViewImmediately(expectedGeneration: generation)
    }

    func runFullScan() async {
        guard !isFullScanning else { return }
        guard case .connected = connectionState,
              let client,
              let scheduler,
              let groupName = effectiveGroupName else {
            return
        }

        adHocProbeTask?.cancel()
        adHocProbeTask = nil
        let generation = connectionGeneration
        isFullScanning = true
        fullScanProgressText = "准备中…"
        defer {
            isFullScanning = false
            fullScanProgressText = nil
        }

        do {
            let (fetchedSnapshot, fetchSeq) = try await fetchProxiesSequenced(using: client)
            guard generation == connectionGeneration else { return }
            let snapshot = applyFreshProxiesSnapshot(
                fetchedSnapshot,
                fetchSequence: fetchSeq,
                generation: generation
            )
            reconcileSelectedGroup(with: snapshot)
            await pruneStaleHistoryIfNeeded(for: snapshot, in: scheduler)

            let targetGroup = effectiveGroupName ?? groupName
            let members = snapshot.probeableMembers(inGroup: targetGroup)
            guard !members.isEmpty else {
                showToast("策略组「\(targetGroup)」暂无可探测节点", isError: true)
                return
            }

            let targetProfiles: [ProbeProfile]
            switch viewMode {
            case .profile:
                targetProfiles = activeProfile.map { [$0] } ?? []
            case .overall:
                targetProfiles = enabledProfiles
            }

            guard !targetProfiles.isEmpty else {
                showToast("请先启用至少一个探针场景", isError: true)
                return
            }

            for (index, profile) in targetProfiles.enumerated() {
                guard generation == connectionGeneration else { return }
                if targetProfiles.count > 1 {
                    fullScanProgressText = "\(profile.name) (\(index + 1)/\(targetProfiles.count))"
                } else {
                    fullScanProgressText = "扫描 \(members.count) 个节点…"
                }
                let profileGroup = resolvedGroupName(for: profile, in: snapshot) ?? targetGroup
                let profileMembers = snapshot.probeableMembers(inGroup: profileGroup)
                _ = await scheduler.probeBatch(
                    nodes: profileMembers,
                    profile: profile,
                    recordProfileTimestamp: false
                )
                guard generation == connectionGeneration else { return }
                await refreshCachedMetrics()
            }

            guard generation == connectionGeneration else { return }
            if !hasStarredInEffectiveGroup {
                poolFilter = .all
            }
            lastUpdatedAt = Date()
            showToast("全量摸底完成，共探测 \(members.count) 个节点")
        } catch {
            handleConnectionLost(error, generation: generation)
        }
    }

    @discardableResult
    func selectNode(
        _ nodeName: String,
        inGroup groupOverride: String? = nil,
        showSuccessToast: Bool = true,
        trigger: SwitchTrigger = .manual,
        fromNodeForPending: String? = nil
    ) async -> NodeSwitchOutcome {
        guard let client,
              let targetGroup = groupOverride ?? effectiveGroupName else {
            if trigger == .manual {
                showToast("当前未连接或无可用策略组", isError: true)
            }
            return .rejected(.groupUnavailable)
        }

        let generation = connectionGeneration
        let beginResult = nodeSwitchState.beginSwitch(
            groupName: targetGroup,
            targetNode: nodeName,
            currentSnapshot: currentSnapshot,
            trigger: trigger,
            connectionGeneration: generation
        )

        let flight: InFlightNodeSwitch
        switch beginResult {
        case .success(let started):
            flight = started
        case .failure(let reason):
            if trigger == .manual {
                switch reason {
                case .readOnlyGroup:
                    showToast("当前为自动测速组（仅监控），请切到 PROXY 或其他 Selector 组手动切线", style: .info)
                case .switchInProgress:
                    showToast("[\(targetGroup)] 正在切线中，请稍候", style: .info)
                case .groupUnavailable:
                    showToast("当前未连接或无可用策略组", isError: true)
                case .alreadyCurrent, .pendingAutoSwitchReconciliation, .guardInactive:
                    break
                }
            }
            return .rejected(reason)
        }

        let previousNow = fromNodeForPending ?? currentSnapshot?.groups[targetGroup]?.now ?? ""
        syncSwitchingState()
        defer {
            nodeSwitchState.finishSwitch(flight)
            syncSwitchingState()
        }

        if case .auto = trigger {
            guard !isProbingPaused,
                  hasEnabledProfiles,
                  policy(forGroup: targetGroup).autoSwitchEnabled else {
                return .rejected(.guardInactive)
            }
        }

        let outcome = await NodeSwitchExecutor.performWriteAndReadBack(
            client: client,
            groupName: targetGroup,
            targetNode: nodeName,
            isGenerationCurrent: { [weak self] in
                await self?.matchesConnectionGeneration(generation) ?? false
            },
            onWriteSucceeded: { [weak self] in
                await self?.markGroupWriteCompletedIfCurrent(
                    groupName: targetGroup,
                    generation: generation
                ) ?? 0
            },
            allocateFetchSequence: { [weak self] in
                await self?.allocateFetchSequenceIfCurrent(generation: generation) ?? 0
            }
        )

        switch outcome {
        case .staleGeneration:
            return .staleGeneration

        case .writeFailed(let detail):
            if trigger == .manual {
                showToast("切换失败：\(detail)", isError: true)
            }
            return .writeFailed(errorDescription: detail)

        case .confirmed(let snapshot, let confirmedNode, let fetchSeq):
            let merged = applyFreshProxiesSnapshot(
                snapshot,
                fetchSequence: fetchSeq,
                generation: generation
            )
            reconcileSelectedGroup(with: merged)
            if trigger == .manual {
                failoverCoordinator.resetStreak(forGroup: targetGroup)
                overallProbedProfilesByGroup.removeValue(forKey: targetGroup)
            }
            lastLightweightProbeAt = nil
            await scheduler?.setCurrentNode(currentNodeName)
            await refreshCachedMetrics()
            if showSuccessToast && trigger == .manual {
                showToast("已切换 [\(targetGroup)] → \(confirmedNode)")
            }
            return .confirmed(snapshot: merged, targetNode: confirmedNode, fetchSequence: fetchSeq)

        case .readBackMismatch(let snapshot, let expectedNode, let actualNode, let fetchSeq):
            let merged = applyFreshProxiesSnapshot(
                snapshot,
                fetchSequence: fetchSeq,
                generation: generation
            )
            reconcileSelectedGroup(with: merged)
            failoverCoordinator.resetStreak(forGroup: targetGroup)
            overallProbedProfilesByGroup.removeValue(forKey: targetGroup)
            lastLightweightProbeAt = nil
            await scheduler?.setCurrentNode(currentNodeName)
            await refreshCachedMetrics()
            if trigger == .manual {
                showToast("切换未生效：[\(targetGroup)] 当前仍为 \(actualNode ?? "未知")", isError: true)
            }
            return .readBackMismatch(
                snapshot: merged,
                expectedNode: expectedNode,
                actualNode: actualNode,
                fetchSequence: fetchSeq
            )

        case .readBackFailed(let target, let detail, let writeSeq):
            if case .auto(let viewScope) = trigger {
                nodeSwitchState.recordPendingAutoSwitch(
                    groupName: targetGroup,
                    fromNode: previousNow,
                    targetNode: target,
                    viewScope: viewScope,
                    connectionGeneration: generation,
                    at: Date(),
                    writeCompletedSequence: writeSeq
                )
            } else {
                showToast("[\(targetGroup)] 切换请求已发送，但状态回读失败，请刷新确认", style: .warning)
            }
            return .readBackFailed(
                targetNode: target,
                errorDescription: detail,
                writeCompletedSequence: writeSeq
            )

        case .rejected:
            return outcome
        }
    }

    func toggleStar(_ nodeName: String) {
        if starredNodes.contains(nodeName) {
            starredNodes.remove(nodeName)
        } else {
            starredNodes.insert(nodeName)
        }
        settingsStore.starredNodes = starredNodes

        Task { @MainActor in
            await scheduler?.setStarredNodes(starredNodes)
            await refreshCachedMetrics()
        }
    }

    // MARK: - Profile CRUD

    @discardableResult
    func addCustomProfile(
        name: String,
        url: String,
        slowThresholdMs: Int = 800,
        boundGroupName: String? = nil
    ) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedURL.isEmpty else {
            showToast("请填写场景名称与探测 URL", isError: true)
            return false
        }
        guard let validatedURL = ProbeProfile.validatedNormalizedURL(trimmedURL) else {
            showToast("探测 URL 无效，请输入合法的 http/https 地址", isError: true)
            return false
        }

        let normalizedBound = boundGroupName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = ProbeProfile.custom(
            name: trimmedName,
            url: validatedURL,
            boundGroupName: (normalizedBound?.isEmpty == false) ? normalizedBound : nil,
            slowThresholdMs: max(100, slowThresholdMs),
            isEnabled: true
        )

        settingsStore.addProfile(profile)
        profiles = settingsStore.probeProfiles
        overallProbedProfilesByGroup.removeAll()
        showingQuickAddProfile = false
        schedulePopoverBoundaryRefreshIfNeeded()
        showToast("已新增场景「\(profile.name)」")

        selectViewMode(.profile(profile.id), syncProfilesFirst: true)
        return true
    }

    func toggleProfileEnabled(id: String) {
        guard var target = profiles.first(where: { $0.id == id }) else { return }
        let affectedGuarded = GuardStatusEvaluator.guardedGroupsUsingScope(
            profileId: id,
            orderedGroupNames: selectorGroups.map(\.name),
            savedPolicies: groupFailoverPolicies
        )
        let hasAnyGuarded = selectorGroups.contains { policy(forGroup: $0.name).autoSwitchEnabled }
            || groupFailoverPolicies.values.contains(where: \.autoSwitchEnabled)

        target.isEnabled.toggle()
        settingsStore.updateProfile(target)
        profiles = settingsStore.probeProfiles
        overallProbedProfilesByGroup.removeAll()

        for group in selectorGroups {
            let savedScope = groupFailoverPolicies[group.name]?.probeScopeId
            let resolvedScope = policy(forGroup: group.name).probeScopeId
            if savedScope == id || resolvedScope == nil {
                failoverCoordinator.resetStreak(forGroup: group.name)
                nodeSwitchState.clearPendingAutoSwitch(forGroup: group.name)
            }
        }
        reconcileViewMode()
        schedulePopoverBoundaryRefreshIfNeeded()

        if !target.isEnabled {
            if !hasEnabledProfiles && hasAnyGuarded {
                showToast("已禁用「\(target.name)」，当前无启用探针，自动守护已暂停生效", style: .warning)
            } else if !affectedGuarded.isEmpty {
                showToast(
                    "已禁用「\(target.name)」，[\(affectedGuarded.joined(separator: "、"))] 自动切线已临时回退按「综合」判定",
                    style: .info
                )
            }
        } else if !affectedGuarded.isEmpty {
            showToast(
                "已启用「\(target.name)」，[\(affectedGuarded.joined(separator: "、"))] 已恢复按该探针判定",
                style: .info
            )
        }

        let generation = connectionGeneration
        let currentProfiles = profiles

        Task { @MainActor [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            await self.scheduler?.updateProfiles(currentProfiles)
            await self.scheduler?.setActiveProfile(id: self.activeProfileIdForScheduler())
            await self.scheduler?.setCurrentNode(self.currentNodeName)
            await self.refreshCachedMetrics()
        }
    }

    func updateProfile(_ profile: ProbeProfile) {
        guard let validatedURL = ProbeProfile.validatedNormalizedURL(profile.url) else {
            showToast("探测 URL 无效，请输入合法的 http/https 地址", isError: true)
            return
        }
        var validated = profile
        validated.url = validatedURL

        let previousGroup = effectiveGroupName
        let previousNode = currentNodeName

        settingsStore.updateProfile(validated)
        profiles = settingsStore.probeProfiles

        let groupChanged = effectiveGroupName != previousGroup
        let nodeChanged = currentNodeName != previousNode
        for group in selectorGroups {
            let resolvedScope = policy(forGroup: group.name).probeScopeId
            if resolvedScope == validated.id || resolvedScope == nil {
                failoverCoordinator.resetStreak(forGroup: group.name)
                overallProbedProfilesByGroup.removeValue(forKey: group.name)
            }
        }
        if groupChanged {
            resetStreakIfUnguarded(forGroup: previousGroup)
        }
        if groupChanged || nodeChanged || validated.id == activeProfile?.id {
            resetStreakIfUnguarded(forGroup: effectiveGroupName)
        }

        let generation = connectionGeneration
        let currentProfiles = profiles

        adHocProbeTask?.cancel()
        adHocProbeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.scheduler?.updateProfiles(currentProfiles)
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.scheduler?.setCurrentNode(self.currentNodeName)
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            await self.refreshCachedMetrics()
            guard !Task.isCancelled, generation == self.connectionGeneration else { return }
            if groupChanged, !self.isProbingPaused, !self.isFullScanning {
                await self.probeActiveViewImmediately(expectedGeneration: generation)
            }
        }
    }

    func deleteProfile(id: String) {
        guard let existing = profiles.first(where: { $0.id == id }), !existing.isPreset else {
            return
        }
        let affectedGuarded = GuardStatusEvaluator.guardedGroupsUsingScope(
            profileId: id,
            orderedGroupNames: selectorGroups.map(\.name),
            savedPolicies: groupFailoverPolicies
        )
        let hasAnyGuarded = selectorGroups.contains { policy(forGroup: $0.name).autoSwitchEnabled }
            || groupFailoverPolicies.values.contains(where: \.autoSwitchEnabled)

        settingsStore.removeProfile(id: id)
        profiles = settingsStore.probeProfiles
        overallProbedProfilesByGroup.removeAll()

        var updatedPolicies = groupFailoverPolicies
        var affectedGroups: [String] = []
        for (groupName, var groupPolicy) in updatedPolicies where groupPolicy.probeScopeId == id {
            groupPolicy.probeScopeId = nil
            updatedPolicies[groupName] = groupPolicy
            affectedGroups.append(groupName)
        }
        if !affectedGroups.isEmpty {
            groupFailoverPolicies = updatedPolicies
            settingsStore.groupFailoverPolicies = updatedPolicies
            for groupName in affectedGroups {
                failoverCoordinator.resetStreak(forGroup: groupName)
                nodeSwitchState.clearPendingAutoSwitch(forGroup: groupName)
            }
        }
        if existing.isEnabled {
            for group in selectorGroups where policy(forGroup: group.name).probeScopeId == nil {
                failoverCoordinator.resetStreak(forGroup: group.name)
                nodeSwitchState.clearPendingAutoSwitch(forGroup: group.name)
            }
        }
        reconcileViewMode()
        schedulePopoverBoundaryRefreshIfNeeded()
        let generation = connectionGeneration
        let currentProfiles = profiles

        Task { @MainActor [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            await self.scheduler?.updateProfiles(currentProfiles)
            await self.scheduler?.setActiveProfile(id: self.activeProfileIdForScheduler())
            await self.scheduler?.setCurrentNode(self.currentNodeName)
            await self.refreshCachedMetrics()
        }

        if !hasEnabledProfiles && hasAnyGuarded {
            showToast("已删除场景「\(existing.name)」，当前无启用探针，自动守护已暂停生效", style: .warning)
        } else if !affectedGuarded.isEmpty {
            showToast(
                "已删除场景「\(existing.name)」，[\(affectedGuarded.joined(separator: "、"))] 判定探针已永久回退为「综合」",
                style: .info
            )
        } else if !affectedGroups.isEmpty {
            showToast("已删除场景「\(existing.name)」，相关策略组判定探针已重置为「综合」", style: .info)
        } else {
            showToast("已删除场景「\(existing.name)」")
        }
    }

    // MARK: - Settings Mutations

    func setProbeInterval(_ seconds: Int) {
        let clamped = max(5, seconds)
        guard probeIntervalSeconds != clamped else { return }
        probeIntervalSeconds = clamped
        settingsStore.probeIntervalSeconds = clamped
        schedulePopoverBoundaryRefreshIfNeeded()
        let bgInterval = max(90.0, TimeInterval(clamped) * 3.0)

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scheduler?.updateIntervals(
                activeSeconds: TimeInterval(clamped),
                backgroundSeconds: bgInterval
            )
            self.wakeMonitorLoop()
        }
    }

    func toggleProbingPaused() {
        isProbingPaused.toggle()
        showToast(isProbingPaused ? "已暂停后台探测" : "已恢复后台探测")
        schedulePopoverBoundaryRefreshIfNeeded()
        if !isProbingPaused {
            wakeMonitorLoop()
        }
    }

    func setAlertsEnabled(_ enabled: Bool) {
        guard failoverSettings.alertsEnabled != enabled else { return }
        failoverSettings.alertsEnabled = enabled
        failoverCoordinator.baseSettings = failoverSettings
        settingsStore.failoverSettings = failoverSettings
        if enabled {
            notificationBridge.requestAuthorizationIfNeeded()
            wakeMonitorLoop()
        }
    }

    func setGroupAutoSwitch(_ enabled: Bool, forGroup groupName: String) {
        let updated = GuardStatusEvaluator.updatingAutoSwitch(
            enabled,
            forGroup: groupName,
            savedPolicies: groupFailoverPolicies,
            profiles: profiles
        )
        groupFailoverPolicies[groupName] = updated
        settingsStore.groupFailoverPolicies = groupFailoverPolicies
        failoverCoordinator.resetStreak(forGroup: groupName)
        nodeSwitchState.clearPendingAutoSwitch(forGroup: groupName)
        overallProbedProfilesByGroup.removeValue(forKey: groupName)

        if !enabled {
            showToast("已关闭 [\(groupName)] 自动切线")
        } else {
            notificationBridge.requestAuthorizationIfNeeded()
            wakeMonitorLoop()
            if !hasEnabledProfiles {
                showToast("已开启 [\(groupName)] 自动切线（当前无启用探针，启用探针后生效）", style: .warning)
            } else if starredNodeCount(inGroup: groupName) < 2 {
                showToast("已开启 [\(groupName)] 自动切线（需至少星标 2 个组内节点才会生效）", style: .info)
            } else {
                showToast("已开启 [\(groupName)] 自动切线（\(probeScopeTagText(forGroup: groupName))）")
            }
        }
    }

    func setGroupProbeScope(_ profileId: String?, forGroup groupName: String) {
        let sanitizedId: String?
        if let profileId,
           !profileId.isEmpty,
           enabledProfiles.contains(where: { $0.id == profileId }) {
            sanitizedId = profileId
        } else {
            sanitizedId = nil
        }

        var updated = policy(forGroup: groupName)
        updated.probeScopeId = sanitizedId
        groupFailoverPolicies[groupName] = updated
        settingsStore.groupFailoverPolicies = groupFailoverPolicies
        failoverCoordinator.resetStreak(forGroup: groupName)
        nodeSwitchState.clearPendingAutoSwitch(forGroup: groupName)
        overallProbedProfilesByGroup.removeValue(forKey: groupName)
        if updated.autoSwitchEnabled {
            wakeMonitorLoop()
        }
        showToast("[\(groupName)] 判定探针已切换为「\(probeScopeShortName(for: updated))」")
    }

    @discardableResult
    func applyControllerOverride(_ override: ControllerOverride) async -> Bool {
        if override.mode != .auto && override.resolvedEndpoint() == nil {
            let message: String
            switch override.mode {
            case .http:
                message = "手动 HTTP 地址无效，请输入如 http://127.0.0.1:9090 或 :9090"
            case .unixSocket:
                message = "请填写有效的 Unix Socket 路径"
            case .auto:
                message = "控制器覆盖配置无效"
            }
            showToast(message, isError: true)
            return false
        }

        let isAlreadyDisconnected: Bool
        if case .disconnected = connectionState {
            isAlreadyDisconnected = true
        } else {
            isAlreadyDisconnected = false
        }
        controllerOverride = override
        settingsStore.controllerOverride = override
        await connect(silent: isAlreadyDisconnected)
        if case .disconnected(let diagnosis) = connectionState, diagnosis.allowsAutoRetry {
            wakeMonitorLoop()
        }
        return true
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        toast = nil
    }

    // MARK: - Background Loop & Probing Helpers

    private func startMonitorLoop() {
        monitorTask?.cancel()
        monitorSleepTask?.cancel()
        monitorSleepTask = nil
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let delay = await self.computeNextMonitorSleepSeconds()
                guard !Task.isCancelled else { break }
                await self.sleepUntilNextTick(seconds: delay)
                guard !Task.isCancelled else { break }
                await self.performMonitorTick()
            }
        }
    }

    private func sleepUntilNextTick(seconds: TimeInterval) async {
        let clampedNs = UInt64(max(0.1, seconds) * 1_000_000_000)
        let sleepTask = Task<Void, Never> {
            _ = try? await Task.sleep(nanoseconds: clampedNs)
        }
        monitorSleepTask = sleepTask
        await withTaskCancellationHandler {
            await sleepTask.value
        } onCancel: {
            sleepTask.cancel()
        }
        if monitorSleepTask == sleepTask {
            monitorSleepTask = nil
        }
    }

    private func wakeMonitorLoop() {
        monitorSleepTask?.cancel()
        monitorSleepTask = nil
    }

    private func computeNextMonitorSleepSeconds() async -> TimeInterval {
        switch connectionState {
        case .connecting:
            return 5.0
        case .disconnected(let diagnosis):
            return diagnosis.allowsAutoRetry ? 15.0 : 300.0
        case .connected:
            break
        }
        if isProbingPaused {
            return 15.0
        }
        guard !isFullScanning, !isRefreshing, !isAdHocProbing, let scheduler else {
            return 5.0
        }

        let enabledIds = Set(enabledProfiles.map(\.id))
        let guardedGroups = guardedSelectorGroups
        let guardedActiveIds = guardedActiveProfileIds(for: guardedGroups, enabledProfileIds: enabledIds)
        let activeId = activeProfileIdForScheduler()

        if isPopoverVisible {
            let delay = await scheduler.nextDueDelay(
                activeProfileId: activeId,
                guardedProfileIds: guardedActiveIds,
                consideredProfileIds: nil
            )
            return min(30.0, max(5.0, delay))
        }

        var scheduledConsideredIds = guardedActiveIds
        if failoverSettings.alertsEnabled {
            scheduledConsideredIds.formUnion(activeViewProfileIds(enabledProfileIds: enabledIds))
        }

        var bestDelay = TimeInterval.infinity
        if !scheduledConsideredIds.isEmpty {
            let scheduledDelay = await scheduler.nextDueDelay(
                activeProfileId: activeId,
                guardedProfileIds: guardedActiveIds,
                consideredProfileIds: scheduledConsideredIds
            )
            bestDelay = min(bestDelay, scheduledDelay)
        }

        if !failoverSettings.alertsEnabled, !enabledIds.isEmpty {
            let interval = TimeInterval(probeIntervalSeconds)
            let lightDelay: TimeInterval
            if let last = lastLightweightProbeAt {
                let elapsed = Date().timeIntervalSince(last)
                lightDelay = elapsed < 0 ? interval : max(0, interval - elapsed)
            } else {
                lightDelay = 0
            }
            bestDelay = min(bestDelay, lightDelay)
        }

        return min(30.0, max(5.0, bestDelay))
    }

    private func performMonitorTick() async {
        switch connectionState {
        case .connecting:
            return
        case .disconnected(let diagnosis):
            if diagnosis.allowsAutoRetry && !isReconnecting {
                await connect(silent: true)
            }
            return
        case .connected:
            break
        }

        guard !isProbingPaused, !isFullScanning, !isRefreshing, !isAdHocProbing, let client, let scheduler else {
            return
        }

        // Step A: In-memory due check BEFORE making any /proxies or socket I/O.
        let initialEnabledIds = Set(enabledProfiles.map(\.id))
        let initialGuardedGroups = guardedSelectorGroups
        let initialGuardedActiveIds = guardedActiveProfileIds(
            for: initialGuardedGroups,
            enabledProfileIds: initialEnabledIds
        )
        let activeId = activeProfileIdForScheduler()
        let initialConsideredIds: Set<String>?
        if isPopoverVisible {
            initialConsideredIds = nil
        } else {
            var set = initialGuardedActiveIds
            if failoverSettings.alertsEnabled {
                set.formUnion(activeViewProfileIds(enabledProfileIds: initialEnabledIds))
            }
            initialConsideredIds = set
        }

        let hasScheduledDue: Bool
        if initialConsideredIds == nil || initialConsideredIds?.isEmpty == false {
            hasScheduledDue = await scheduler.hasDueProfiles(
                activeProfileId: activeId,
                guardedProfileIds: initialGuardedActiveIds,
                consideredProfileIds: initialConsideredIds
            )
        } else {
            hasScheduledDue = false
        }

        let needsLightweightSingleNode: Bool
        if !isPopoverVisible && !failoverSettings.alertsEnabled && !initialEnabledIds.isEmpty {
            if let last = lastLightweightProbeAt {
                needsLightweightSingleNode = Date().timeIntervalSince(last) >= TimeInterval(probeIntervalSeconds)
            } else {
                needsLightweightSingleNode = true
            }
        } else {
            needsLightweightSingleNode = false
        }

        guard hasScheduledDue || needsLightweightSingleNode else {
            return
        }

        let generation = connectionGeneration
        guard !Task.isCancelled,
              generation == connectionGeneration,
              !isProbingPaused,
              !isFullScanning,
              !isRefreshing,
              !isAdHocProbing else {
            return
        }

        // Step B: Fetch /proxies only when a probe is actually due and snapshot is >= 5s old.
        let initialSnapshot: ProxiesSnapshot
        let shouldFetchProxies: Bool
        if let lastFetch = lastProxiesFetchAt, latestSnapshot != nil {
            shouldFetchProxies = Date().timeIntervalSince(lastFetch) >= 5.0
        } else {
            shouldFetchProxies = true
        }

        if shouldFetchProxies {
            do {
                let (fetched, fetchSeq) = try await fetchProxiesSequenced(using: client)
                guard generation == connectionGeneration else { return }
                let merged = applyFreshProxiesSnapshot(
                    fetched,
                    fetchSequence: fetchSeq,
                    generation: generation
                )
                reconcileSelectedGroup(with: merged)
                await scheduler.setCurrentNode(currentNodeName)
                guard generation == connectionGeneration else { return }
                await pruneStaleHistoryIfNeeded(for: merged, in: scheduler)
                initialSnapshot = merged
            } catch {
                handleConnectionLost(error, generation: generation)
                return
            }
        } else if let cached = latestSnapshot {
            initialSnapshot = cached
            await scheduler.setCurrentNode(currentNodeName)
            guard generation == connectionGeneration else { return }
        } else {
            return
        }

        let startViewMode = viewMode
        let startGroupName = effectiveGroupName
        let startNodeName = currentNodeName

        // Step C: Execute due scheduled profiles (preserving 100% of V1.1 multi-group guarding).
        let guardedGroups = guardedSelectorGroups
        var preTickCurrentByGroup: [String: String] = [:]
        var policyByGroup: [String: GroupFailoverPolicy] = [:]
        let enabledProfileIds = Set(enabledProfiles.map(\.id))

        for groupName in guardedGroups {
            let groupPolicy = policy(forGroup: groupName)
            policyByGroup[groupName] = groupPolicy
            if let nowNode = initialSnapshot.groups[groupName]?.now, !nowNode.isEmpty {
                preTickCurrentByGroup[groupName] = nowNode
            }
        }

        let guardedActiveProfileIds = guardedActiveProfileIds(
            for: guardedGroups,
            enabledProfileIds: enabledProfileIds
        )
        let consideredIds: Set<String>?
        if isPopoverVisible {
            consideredIds = nil
        } else {
            var set = guardedActiveProfileIds
            if failoverSettings.alertsEnabled {
                set.formUnion(activeViewProfileIds(enabledProfileIds: enabledProfileIds))
            }
            consideredIds = set
        }

        let due: [ProbeProfile]
        if consideredIds == nil || consideredIds?.isEmpty == false {
            due = await scheduler.dueProfiles(
                activeCadenceProfileIds: guardedActiveProfileIds,
                consideredProfileIds: consideredIds
            )
        } else {
            due = []
        }

        guard generation == connectionGeneration,
              !isProbingPaused,
              !isFullScanning,
              !isRefreshing,
              !isAdHocProbing else {
            return
        }

        var probedNodesByProfile: [String: Set<String>] = [:]
        var didRunAnyProbe = false

        if !due.isEmpty {
            let dueById = Dictionary(uniqueKeysWithValues: due.map { ($0.id, $0) })
            var orderedNodesByProfile: [String: [String]] = [:]
            var seenNodesByProfile: [String: Set<String>] = [:]

            func enqueueNodes(_ nodes: [String], forProfileId profileId: String) {
                guard !nodes.isEmpty else { return }
                var list = orderedNodesByProfile[profileId] ?? []
                var seen = seenNodesByProfile[profileId] ?? []
                for node in nodes where seen.insert(node).inserted {
                    list.append(node)
                }
                orderedNodesByProfile[profileId] = list
                seenNodesByProfile[profileId] = seen
            }

            // Active UI view nodes for due profiles only when Popover is visible or alerts are ON.
            if isPopoverVisible || failoverSettings.alertsEnabled {
                for profile in due {
                    guard let groupName = resolvedGroupName(for: profile, in: initialSnapshot) else { continue }
                    enqueueNodes(targetNodes(forGroup: groupName, in: initialSnapshot), forProfileId: profile.id)
                }
            }

            // Guarded Selector groups' nodes (current ∪ starred ∩ members), deduplicated per profile.
            for groupName in guardedGroups {
                let nodes = guardedTargetNodes(forGroup: groupName, in: initialSnapshot)
                guard !nodes.isEmpty, let groupPolicy = policyByGroup[groupName] else { continue }
                if let scopeId = groupPolicy.probeScopeId, dueById[scopeId] != nil {
                    enqueueNodes(nodes, forProfileId: scopeId)
                } else if groupPolicy.probeScopeId == nil {
                    for profile in due {
                        enqueueNodes(nodes, forProfileId: profile.id)
                    }
                }
            }

            for profile in due {
                guard generation == connectionGeneration else { return }
                guard let targets = orderedNodesByProfile[profile.id], !targets.isEmpty else { continue }
                let results = await scheduler.probeBatch(
                    nodes: targets,
                    profile: profile,
                    recordProfileTimestamp: true
                )
                guard generation == connectionGeneration else { return }
                if !results.isEmpty {
                    probedNodesByProfile[profile.id, default: []].formUnion(results.keys)
                    didRunAnyProbe = true
                }
            }
        }

        // Step D: Lightweight single-node check when Popover is hidden and alerts are OFF.
        if needsLightweightSingleNode {
            if let currentNode = currentNodeName,
               !currentNode.isEmpty,
               let menuBarProfile = nextLightweightProfile(advance: false) {
                if probedNodesByProfile[menuBarProfile.id]?.contains(currentNode) != true {
                    _ = await scheduler.probeNode(currentNode, profile: menuBarProfile)
                    guard generation == connectionGeneration else { return }
                    didRunAnyProbe = true
                }
                if case .overall = viewMode {
                    lightweightOverallProfileIndex &+= 1
                }
            }
            lastLightweightProbeAt = Date()
        }

        guard generation == connectionGeneration else { return }

        // Step E: Post-tick refresh & failover.
        if didRunAnyProbe {
            lastUpdatedAt = Date()
            await refreshCachedMetrics()
            guard generation == connectionGeneration else { return }
        }

        if !probedNodesByProfile.isEmpty {
            await evaluatePostTickFailover(
                guardedGroups: guardedGroups,
                preTickCurrentByGroup: preTickCurrentByGroup,
                probedNodesByProfile: probedNodesByProfile,
                expectedGeneration: generation,
                startViewMode: startViewMode,
                startGroupName: startGroupName,
                startNodeName: startNodeName
            )
        }
    }

    private func probeActiveViewImmediately(expectedGeneration: UInt64) async {
        guard !Task.isCancelled,
              connectionGeneration == expectedGeneration,
              let scheduler,
              let snapshot = currentSnapshot else {
            return
        }

        activeAdHocProbeCount += 1
        defer { activeAdHocProbeCount = max(0, activeAdHocProbeCount - 1) }

        let startViewMode = viewMode
        let startGroupName = effectiveGroupName
        let startNodeName = currentNodeName

        let targetProfiles: [ProbeProfile]
        let isSingleProfileAdHoc: Bool
        switch viewMode {
        case .overall:
            targetProfiles = enabledProfiles
            isSingleProfileAdHoc = false
        case .profile:
            targetProfiles = activeProfile.map { [$0] } ?? []
            isSingleProfileAdHoc = true
        }

        guard !targetProfiles.isEmpty else { return }

        var probedNodesByProfile: [String: Set<String>] = [:]
        for profile in targetProfiles {
            guard !Task.isCancelled, connectionGeneration == expectedGeneration else { return }
            guard let groupName = resolvedGroupName(for: profile, in: snapshot) else { continue }
            let targets = targetNodes(forGroup: groupName, in: snapshot)
            guard !targets.isEmpty else { continue }
            let results = await scheduler.probeBatch(
                nodes: targets,
                profile: profile,
                recordProfileTimestamp: false
            )
            guard !Task.isCancelled, connectionGeneration == expectedGeneration else { return }
            if !results.isEmpty {
                probedNodesByProfile[profile.id, default: []].formUnion(results.keys)
            }
        }

        guard !Task.isCancelled,
              connectionGeneration == expectedGeneration,
              !probedNodesByProfile.isEmpty else {
            return
        }
        if let startNodeName,
           probedNodesByProfile.values.contains(where: { $0.contains(startNodeName) }) {
            lastLightweightProbeAt = Date()
        }
        lastUpdatedAt = Date()
        await refreshCachedMetrics()
        guard !Task.isCancelled, connectionGeneration == expectedGeneration else { return }

        await evaluateActiveViewAfterProbe(
            probedNodesByProfile: probedNodesByProfile,
            isSingleProfileAdHoc: isSingleProfileAdHoc,
            expectedGeneration: expectedGeneration,
            startViewMode: startViewMode,
            startGroupName: startGroupName,
            startNodeName: startNodeName
        )
    }

    private func probeSingleProfileById(
        _ profileId: String,
        evaluateAfter: Bool,
        expectedGeneration: UInt64
    ) async {
        guard !Task.isCancelled,
              connectionGeneration == expectedGeneration,
              let scheduler,
              let snapshot = currentSnapshot,
              let profile = profiles.first(where: { $0.id == profileId }),
              let groupName = resolvedGroupName(for: profile, in: snapshot) else {
            return
        }

        activeAdHocProbeCount += 1
        defer { activeAdHocProbeCount = max(0, activeAdHocProbeCount - 1) }

        let startViewMode = viewMode
        let startGroupName = effectiveGroupName
        let startNodeName = currentNodeName
        let targets = targetNodes(forGroup: groupName, in: snapshot)
        guard !targets.isEmpty else { return }

        let results = await scheduler.probeBatch(
            nodes: targets,
            profile: profile,
            recordProfileTimestamp: false
        )
        guard !Task.isCancelled, connectionGeneration == expectedGeneration else { return }
        let probedNodes = Set(results.keys)
        guard !probedNodes.isEmpty else { return }

        if let startNodeName, probedNodes.contains(startNodeName) {
            lastLightweightProbeAt = Date()
        }
        lastUpdatedAt = Date()
        await refreshCachedMetrics()
        guard !Task.isCancelled,
              connectionGeneration == expectedGeneration,
              evaluateAfter else {
            return
        }

        await evaluateActiveViewAfterProbe(
            probedNodesByProfile: [profile.id: probedNodes],
            isSingleProfileAdHoc: true,
            expectedGeneration: expectedGeneration,
            startViewMode: startViewMode,
            startGroupName: startGroupName,
            startNodeName: startNodeName
        )
    }

    private func refreshCachedMetrics() async {
        if !isPopoverVisible {
            await syncMenuBarStateFromScheduler()
            return
        }
        let referenceNow = Date()
        popoverReferenceDate = referenceNow

        guard let scheduler,
              let snapshot = currentSnapshot,
              let groupName = effectiveGroupName else {
            clearPopoverMetricCachesIfNeeded()
            syncMenuBarState(currentProfileMetrics: nil, currentOverallSummary: nil)
            return
        }

        let groupMembers = snapshot.probeableMembers(inGroup: groupName)
        let overall = await scheduler.rankedOverall(candidateNodes: groupMembers)
        var overallMap: [String: NodeOverallSummary] = [:]
        overallMap.reserveCapacity(overall.count)
        for item in overall {
            overallMap[item.nodeName] = item
        }
        if overallSummariesByNode != overallMap {
            overallSummariesByNode = overallMap
        }
        if rankedOverallSummaries != overall {
            rankedOverallSummaries = overall
        }

        let currentNode = currentNodeName
        let currentProfileMetric: NodeProfileMetrics?
        if let profile = activeProfile {
            let ranked = await scheduler.rankedNodes(forProfileId: profile.id, candidateNodes: groupMembers)
            var metricsMap: [String: NodeProfileMetrics] = [:]
            metricsMap.reserveCapacity(ranked.count)
            for item in ranked {
                metricsMap[item.nodeName] = item
            }
            if profileMetricsByNode != metricsMap {
                profileMetricsByNode = metricsMap
            }
            if rankedProfileMetrics != ranked {
                rankedProfileMetrics = ranked
            }
            currentProfileMetric = currentNode.flatMap { metricsMap[$0] }
        } else {
            if !profileMetricsByNode.isEmpty {
                profileMetricsByNode = [:]
            }
            if !rankedProfileMetrics.isEmpty {
                rankedProfileMetrics = []
            }
            currentProfileMetric = nil
        }

        let currentOverall = currentNode.flatMap { overallMap[$0] }
        syncMenuBarState(
            currentProfileMetrics: currentProfileMetric,
            currentOverallSummary: currentOverall
        )
        schedulePopoverBoundaryRefreshIfNeeded()
    }

    private func evaluatePostTickFailover(
        guardedGroups: [String],
        preTickCurrentByGroup: [String: String],
        probedNodesByProfile: [String: Set<String>],
        expectedGeneration: UInt64,
        startViewMode: ViewMode,
        startGroupName: String?,
        startNodeName: String?
    ) async {
        let guardedGroupSet = Set(guardedGroups)

        // Phase A: Evaluate every guarded Selector group with its own isolated policy and state.
        for guardedGroup in guardedGroups {
            guard connectionGeneration == expectedGeneration else { return }
            let keepGoing = await evaluateGuardedGroup(
                guardedGroup,
                preTickNode: preTickCurrentByGroup[guardedGroup],
                probedNodesByProfile: probedNodesByProfile,
                allowOverallAccumulation: true,
                expectedGeneration: expectedGeneration
            )
            if !keepGoing {
                return
            }
        }

        // Phase B: Alerts-only fallback for the currently viewed group when it is not guarded.
        guard connectionGeneration == expectedGeneration,
              let startGroupName,
              let startNodeName,
              !guardedGroupSet.contains(startGroupName),
              !policy(forGroup: startGroupName).autoSwitchEnabled,
              failoverSettings.alertsEnabled,
              viewMode == startViewMode,
              effectiveGroupName == startGroupName,
              currentNodeName == startNodeName else {
            return
        }

        let shouldEvaluate: Bool
        switch startViewMode {
        case .overall:
            shouldEvaluate = enabledProfiles.contains {
                probedNodesByProfile[$0.id]?.contains(startNodeName) == true
            }
        case .profile(let id):
            shouldEvaluate = probedNodesByProfile[id]?.contains(startNodeName) == true
        }
        if shouldEvaluate {
            await evaluateActiveGroupAlertsOnly(
                expectedGeneration: expectedGeneration,
                expectedViewMode: startViewMode,
                expectedGroupName: startGroupName,
                expectedCurrentNode: startNodeName
            )
        }
    }

    private func evaluateActiveViewAfterProbe(
        probedNodesByProfile: [String: Set<String>],
        isSingleProfileAdHoc: Bool,
        expectedGeneration: UInt64,
        startViewMode: ViewMode,
        startGroupName: String?,
        startNodeName: String?
    ) async {
        guard connectionGeneration == expectedGeneration,
              let startGroupName,
              let startNodeName else {
            return
        }

        let livePolicy = policy(forGroup: startGroupName)
        if livePolicy.autoSwitchEnabled {
            if livePolicy.probeScopeId == nil && isSingleProfileAdHoc {
                return
            }
            _ = await evaluateGuardedGroup(
                startGroupName,
                preTickNode: startNodeName,
                probedNodesByProfile: probedNodesByProfile,
                allowOverallAccumulation: false,
                expectedGeneration: expectedGeneration
            )
        } else if failoverSettings.alertsEnabled,
                  viewMode == startViewMode,
                  effectiveGroupName == startGroupName,
                  currentNodeName == startNodeName {
            let shouldEvaluate: Bool
            switch startViewMode {
            case .overall:
                shouldEvaluate = enabledProfiles.contains {
                    probedNodesByProfile[$0.id]?.contains(startNodeName) == true
                }
            case .profile(let id):
                shouldEvaluate = probedNodesByProfile[id]?.contains(startNodeName) == true
            }
            if shouldEvaluate {
                await evaluateActiveGroupAlertsOnly(
                    expectedGeneration: expectedGeneration,
                    expectedViewMode: startViewMode,
                    expectedGroupName: startGroupName,
                    expectedCurrentNode: startNodeName
                )
            }
        }
    }

    @discardableResult
    private func evaluateGuardedGroup(
        _ guardedGroup: String,
        preTickNode: String?,
        probedNodesByProfile: [String: Set<String>],
        allowOverallAccumulation: Bool,
        expectedGeneration: UInt64
    ) async -> Bool {
        guard connectionGeneration == expectedGeneration,
              !isProbingPaused,
              hasEnabledProfiles,
              let client,
              let scheduler else {
            return connectionGeneration == expectedGeneration
        }

        let livePolicy = policy(forGroup: guardedGroup)
        guard livePolicy.autoSwitchEnabled else { return true }
        guard !nodeSwitchState.isSwitching(group: guardedGroup),
              !nodeSwitchState.hasPendingAutoSwitch(forGroup: guardedGroup) else {
            return true
        }

        guard let preTickNode,
              let snapshot = currentSnapshot,
              let group = snapshot.groups[guardedGroup],
              group.isSelector else {
            return true
        }

        guard group.now == preTickNode else {
            failoverCoordinator.resetStreak(forGroup: guardedGroup)
            overallProbedProfilesByGroup.removeValue(forKey: guardedGroup)
            return true
        }

        if let scopeId = livePolicy.probeScopeId {
            guard enabledProfiles.contains(where: { $0.id == scopeId }),
                  probedNodesByProfile[scopeId]?.contains(preTickNode) == true else {
                return true
            }
        } else {
            let enabledProfileIds = Set(enabledProfiles.map(\.id))
            guard !enabledProfileIds.isEmpty else { return true }
            let newlyProbedEnabled = Set(
                enabledProfileIds.filter { probedNodesByProfile[$0]?.contains(preTickNode) == true }
            )
            guard !newlyProbedEnabled.isEmpty else { return true }

            if allowOverallAccumulation {
                var accumulator = overallProbedProfilesByGroup[guardedGroup]
                if accumulator?.nodeName != preTickNode {
                    accumulator = OverallProbeAccumulator(nodeName: preTickNode, profileIds: [])
                }
                var combined = (accumulator?.profileIds ?? []).intersection(enabledProfileIds)
                combined.formUnion(newlyProbedEnabled)

                guard enabledProfileIds.isSubset(of: combined) else {
                    overallProbedProfilesByGroup[guardedGroup] = OverallProbeAccumulator(
                        nodeName: preTickNode,
                        profileIds: combined
                    )
                    return true
                }
                overallProbedProfilesByGroup.removeValue(forKey: guardedGroup)
            } else {
                guard enabledProfileIds.isSubset(of: newlyProbedEnabled) else {
                    return true
                }
                overallProbedProfilesByGroup.removeValue(forKey: guardedGroup)
            }
        }

        let groupMembers = snapshot.probeableMembers(inGroup: guardedGroup)
        let eligibleStarred = starredNodes.intersection(Set(groupMembers))
        let canAutoSwitch = eligibleStarred.count >= 2
        let effectiveEligibleNodes: Set<String> = canAutoSwitch ? eligibleStarred : []
        let action: FailoverAction
        let scopeKey: String
        let scopeTitle: String

        if let scopeId = livePolicy.probeScopeId,
           let profile = enabledProfiles.first(where: { $0.id == scopeId }) {
            let ranked = await scheduler.rankedNodes(forProfileId: scopeId, candidateNodes: groupMembers)
            guard connectionGeneration == expectedGeneration else { return false }
            guard policy(forGroup: guardedGroup) == livePolicy,
                  currentSnapshot?.groups[guardedGroup]?.now == preTickNode,
                  let currentMetrics = ranked.first(where: { $0.nodeName == preTickNode }) else {
                return true
            }
            let candidates = ranked.filter { $0.nodeName != preTickNode }
            scopeKey = "profile:\(scopeId)"
            scopeTitle = profile.name
            action = failoverCoordinator.evaluate(
                groupName: guardedGroup,
                currentMetrics: currentMetrics,
                candidateMetrics: candidates,
                slowThresholdMs: profile.slowThresholdMs,
                viewScope: scopeKey,
                autoSwitchEnabled: canAutoSwitch,
                alertsEnabled: failoverSettings.alertsEnabled,
                autoSwitchEligibleNodes: effectiveEligibleNodes
            )
        } else {
            let ranked = await scheduler.rankedOverall(candidateNodes: groupMembers)
            guard connectionGeneration == expectedGeneration else { return false }
            guard policy(forGroup: guardedGroup) == livePolicy,
                  currentSnapshot?.groups[guardedGroup]?.now == preTickNode,
                  let currentSummary = ranked.first(where: { $0.nodeName == preTickNode }) else {
                return true
            }
            let thresholds = Dictionary(
                uniqueKeysWithValues: enabledProfiles.map { ($0.id, $0.slowThresholdMs) }
            )
            let candidates = ranked.filter { $0.nodeName != preTickNode }
            scopeKey = "overall"
            scopeTitle = "综合"
            action = failoverCoordinator.evaluate(
                groupName: guardedGroup,
                currentSummary: currentSummary,
                candidateSummaries: candidates,
                slowThresholdsByProfileId: thresholds,
                viewScope: scopeKey,
                autoSwitchEnabled: canAutoSwitch,
                alertsEnabled: failoverSettings.alertsEnabled,
                autoSwitchEligibleNodes: effectiveEligibleNodes
            )
        }

        switch action {
        case .none:
            return true
        case .alert(let node, let recommended, let reason):
            notificationBridge.sendDegradationAlert(
                currentNode: node,
                recommendedNode: recommended,
                groupName: guardedGroup,
                viewTitle: scopeTitle,
                reason: reason,
                allowQuickSwitch: true
            )
            if let recommended {
                showToast("[\(guardedGroup)] 节点劣化：\(node)（推荐 \(recommended)）", isError: true)
            } else {
                showToast("[\(guardedGroup)] 节点劣化：\(node)（\(reason)）", isError: true)
            }
            return true
        case .autoSwitch(let target, let reason):
            let preflightWriteSeq = nodeSwitchState.lastWriteCompletedSequence(forGroup: guardedGroup)
            let fetchedPair: (snapshot: ProxiesSnapshot, fetchSequence: UInt64)
            do {
                fetchedPair = try await fetchProxiesSequenced(using: client)
            } catch {
                handleConnectionLost(error, generation: expectedGeneration)
                return false
            }
            guard connectionGeneration == expectedGeneration else { return false }

            let freshSnapshot = applyFreshProxiesSnapshot(
                fetchedPair.snapshot,
                fetchSequence: fetchedPair.fetchSequence,
                generation: expectedGeneration
            )
            reconcileSelectedGroup(with: freshSnapshot)
            await scheduler.setCurrentNode(currentNodeName)
            guard connectionGeneration == expectedGeneration else { return false }

            guard !isProbingPaused, hasEnabledProfiles else {
                return true
            }

            let freshMembers = freshSnapshot.probeableMembers(inGroup: guardedGroup)
            let freshEligibleStarred = starredNodes.intersection(Set(freshMembers))
            guard nodeSwitchState.lastWriteCompletedSequence(forGroup: guardedGroup) == preflightWriteSeq,
                  !nodeSwitchState.isSwitching(group: guardedGroup),
                  !nodeSwitchState.hasPendingAutoSwitch(forGroup: guardedGroup),
                  policy(forGroup: guardedGroup) == livePolicy,
                  livePolicy.autoSwitchEnabled,
                  freshSnapshot.groups[guardedGroup]?.isSelector == true,
                  freshSnapshot.groups[guardedGroup]?.now == preTickNode,
                  freshEligibleStarred.count >= 2,
                  starredNodes.contains(target),
                  freshMembers.contains(target) else {
                failoverCoordinator.resetStreak(forGroup: guardedGroup)
                overallProbedProfilesByGroup.removeValue(forKey: guardedGroup)
                await refreshCachedMetrics()
                return true
            }

            let outcome = await selectNode(
                target,
                inGroup: guardedGroup,
                showSuccessToast: false,
                trigger: .auto(viewScope: scopeKey),
                fromNodeForPending: preTickNode
            )
            guard connectionGeneration == expectedGeneration else { return false }
            guard case .confirmed = outcome else { return true }

            let switchedAt = Date()
            failoverCoordinator.recordAutoSwitchSuccess(
                groupName: guardedGroup,
                to: target,
                viewScope: scopeKey,
                at: switchedAt
            )
            lastAutoSwitchAtByGroup[guardedGroup] = switchedAt
            if isPopoverVisible {
                schedulePopoverBoundaryRefreshIfNeeded(at: switchedAt)
            }
            overallProbedProfilesByGroup.removeValue(forKey: guardedGroup)
            notificationBridge.sendAutoSwitchNotice(
                fromNode: preTickNode,
                toNode: target,
                groupName: guardedGroup,
                viewTitle: scopeTitle,
                reason: reason
            )
            showToast("[\(guardedGroup)] 已自动切线 → \(target)")
            return true
        }
    }

    private func evaluateActiveGroupAlertsOnly(
        expectedGeneration: UInt64,
        expectedViewMode: ViewMode,
        expectedGroupName: String,
        expectedCurrentNode: String?
    ) async {
        guard connectionGeneration == expectedGeneration,
              viewMode == expectedViewMode,
              effectiveGroupName == expectedGroupName,
              let currentNode = currentNodeName,
              currentNode == expectedCurrentNode,
              !policy(forGroup: expectedGroupName).autoSwitchEnabled,
              failoverSettings.alertsEnabled,
              let scheduler,
              let snapshot = currentSnapshot else {
            return
        }

        let scopeKey = currentFailoverScopeKey
        let isGroupSwitchable = snapshot.groups[expectedGroupName]?.isSelector == true
        let groupMembers = snapshot.probeableMembers(inGroup: expectedGroupName)
        let action: FailoverAction

        switch viewMode {
        case .profile:
            guard let profile = activeProfile else { return }
            let ranked = await scheduler.rankedNodes(forProfileId: profile.id, candidateNodes: groupMembers)
            guard connectionGeneration == expectedGeneration,
                  viewMode == expectedViewMode,
                  effectiveGroupName == expectedGroupName,
                  currentNodeName == expectedCurrentNode,
                  let currentMetrics = ranked.first(where: { $0.nodeName == currentNode }) else {
                return
            }
            let candidates = ranked.filter { $0.nodeName != currentNode }
            action = failoverCoordinator.evaluate(
                groupName: expectedGroupName,
                currentMetrics: currentMetrics,
                candidateMetrics: candidates,
                slowThresholdMs: profile.slowThresholdMs,
                viewScope: scopeKey,
                autoSwitchEnabled: false,
                alertsEnabled: true,
                autoSwitchEligibleNodes: []
            )

        case .overall:
            let ranked = await scheduler.rankedOverall(candidateNodes: groupMembers)
            guard connectionGeneration == expectedGeneration,
                  viewMode == expectedViewMode,
                  effectiveGroupName == expectedGroupName,
                  currentNodeName == expectedCurrentNode,
                  let currentSummary = ranked.first(where: { $0.nodeName == currentNode }) else {
                return
            }
            let thresholds = Dictionary(
                uniqueKeysWithValues: enabledProfiles.map { ($0.id, $0.slowThresholdMs) }
            )
            let candidates = ranked.filter { $0.nodeName != currentNode }
            action = failoverCoordinator.evaluate(
                groupName: expectedGroupName,
                currentSummary: currentSummary,
                candidateSummaries: candidates,
                slowThresholdsByProfileId: thresholds,
                viewScope: scopeKey,
                autoSwitchEnabled: false,
                alertsEnabled: true,
                autoSwitchEligibleNodes: []
            )
        }

        if case .alert(let node, let recommended, let reason) = action {
            notificationBridge.sendDegradationAlert(
                currentNode: node,
                recommendedNode: recommended,
                groupName: expectedGroupName,
                viewTitle: activeViewTitle,
                reason: reason,
                allowQuickSwitch: isGroupSwitchable
            )
            if isGroupSwitchable {
                if let recommended {
                    showToast("[\(expectedGroupName)] 节点劣化：\(node)（推荐 \(recommended)）", isError: true)
                } else {
                    showToast("[\(expectedGroupName)] 节点劣化：\(node)（\(reason)）", isError: true)
                }
            } else {
                if let recommended {
                    showToast("[\(expectedGroupName)] 自动组节点劣化：\(node)（\(reason)，较优 \(recommended)）", isError: true)
                } else {
                    showToast("[\(expectedGroupName)] 自动组节点劣化：\(node)（\(reason)）", isError: true)
                }
            }
        }
    }

    private func resolvedGroupName(for profile: ProbeProfile, in snapshot: ProxiesSnapshot) -> String? {
        if let bound = profile.boundGroupName,
           !bound.isEmpty,
           snapshot.groups[bound]?.isSelector == true {
            return bound
        }
        return selectedGroupName
    }

    private func targetNodes(forGroup groupName: String, in snapshot: ProxiesSnapshot) -> [String] {
        let members = snapshot.probeableMembers(inGroup: groupName)
        guard !members.isEmpty else { return [] }

        let memberSet = Set(members)
        var selected: [String] = []
        var seen: Set<String> = []

        func add(_ name: String?) {
            guard let name, !name.isEmpty, memberSet.contains(name), seen.insert(name).inserted else {
                return
            }
            selected.append(name)
        }

        add(snapshot.groups[groupName]?.now)

        let starredInGroup = members.filter { starredNodes.contains($0) }
        if !starredInGroup.isEmpty {
            for node in starredInGroup {
                add(node)
            }
        } else {
            for node in members.prefix(5) {
                add(node)
            }
        }

        return selected
    }

    private func visibleCandidateNodeSet() -> Set<String>? {
        guard poolFilter == .starred,
              let groupName = effectiveGroupName,
              let snapshot = currentSnapshot else {
            return nil
        }

        let members = snapshot.probeableMembers(inGroup: groupName)
        let memberSet = Set(members)
        var set = starredNodes.intersection(memberSet)
        if let currentNode = currentNodeName, memberSet.contains(currentNode) {
            set.insert(currentNode)
        }

        if set.count <= 1 && !hasStarredInEffectiveGroup {
            for node in members.prefix(5) {
                set.insert(node)
            }
            switch viewMode {
            case .profile:
                for item in rankedProfileMetrics where item.healthLevel != .unknown {
                    set.insert(item.nodeName)
                }
            case .overall:
                for item in rankedOverallSummaries where item.overallLevel != .unknown {
                    set.insert(item.nodeName)
                }
            }
        }
        return set
    }

    private func guardedTargetNodes(forGroup groupName: String, in snapshot: ProxiesSnapshot) -> [String] {
        let members = snapshot.probeableMembers(inGroup: groupName)
        guard !members.isEmpty else { return [] }

        let memberSet = Set(members)
        var selected: [String] = []
        var seen: Set<String> = []

        func add(_ name: String?) {
            guard let name, !name.isEmpty, memberSet.contains(name), seen.insert(name).inserted else {
                return
            }
            selected.append(name)
        }

        add(snapshot.groups[groupName]?.now)
        for node in members where starredNodes.contains(node) {
            add(node)
        }
        return selected
    }

    private func resetStreakIfUnguarded(forGroup groupName: String?) {
        guard let groupName, !policy(forGroup: groupName).autoSwitchEnabled else { return }
        failoverCoordinator.resetStreak(forGroup: groupName)
        overallProbedProfilesByGroup.removeValue(forKey: groupName)
    }

    private func reconcileSelectedGroup(with snapshot: ProxiesSnapshot) {
        if let selectedGroupName, snapshot.isMonitorableGroup(selectedGroupName) {
            return
        }
        let fallback = snapshot.defaultSelectedGroupName
        if let oldGroup = selectedGroupName, oldGroup != fallback {
            failoverCoordinator.resetStreak(forGroup: oldGroup)
            overallProbedProfilesByGroup.removeValue(forKey: oldGroup)
        }
        if selectedGroupName != fallback {
            selectedGroupName = fallback
            settingsStore.selectedGroupName = fallback
        }
    }

    private func reconcileViewMode() {
        guard case .profile(let id) = viewMode else { return }
        if !enabledProfiles.contains(where: { $0.id == id }) {
            viewMode = .overall
            resetStreakIfUnguarded(forGroup: effectiveGroupName)
        }
    }

    private func activeProfileIdForScheduler() -> String? {
        guard case .profile(let id) = viewMode else { return nil }
        return id
    }

    private func guardedActiveProfileIds(
        for guardedGroups: [String]? = nil,
        enabledProfileIds: Set<String>? = nil
    ) -> Set<String> {
        let groups = guardedGroups ?? guardedSelectorGroups
        let enabledIds = enabledProfileIds ?? Set(enabledProfiles.map(\.id))
        var result: Set<String> = []
        for groupName in groups {
            let groupPolicy = policy(forGroup: groupName)
            if let scopeId = groupPolicy.probeScopeId, enabledIds.contains(scopeId) {
                result.insert(scopeId)
            } else {
                result.formUnion(enabledIds)
            }
        }
        return result
    }

    private func activeViewProfileIds(enabledProfileIds: Set<String>? = nil) -> Set<String> {
        let enabledIds = enabledProfileIds ?? Set(enabledProfiles.map(\.id))
        switch viewMode {
        case .overall:
            return enabledIds
        case .profile(let id):
            return enabledIds.contains(id) ? [id] : []
        }
    }

    private func nextLightweightProfile(advance: Bool) -> ProbeProfile? {
        switch viewMode {
        case .profile:
            guard let active = activeProfile, active.isEnabled else { return nil }
            return active
        case .overall:
            let enabled = enabledProfiles
            guard !enabled.isEmpty else { return nil }
            let profile = enabled[lightweightOverallProfileIndex % enabled.count]
            if advance {
                lightweightOverallProfileIndex &+= 1
            }
            return profile
        }
    }

    private static func areSnapshotsStructurallyEqual(
        _ lhs: ProxiesSnapshot?,
        _ rhs: ProxiesSnapshot?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (nil, _), (_, nil):
            return false
        case (let l?, let r?):
            guard l.groups == r.groups, l.nodes.count == r.nodes.count else {
                return false
            }
            for (name, lNode) in l.nodes {
                guard let rNode = r.nodes[name],
                      rNode.name == lNode.name,
                      rNode.type == lNode.type else {
                    return false
                }
            }
            return true
        }
    }

    private func applyProxiesSnapshot(_ snapshot: ProxiesSnapshot?, fetchedAt: Date? = Date()) {
        latestSnapshot = snapshot
        lastProxiesFetchAt = snapshot != nil ? fetchedAt : nil
        if snapshot == nil {
            if proxiesSnapshot != nil {
                proxiesSnapshot = nil
            }
        } else if isPopoverVisible || proxiesSnapshot == nil {
            if !Self.areSnapshotsStructurallyEqual(proxiesSnapshot, snapshot) {
                proxiesSnapshot = snapshot
            }
        }
    }

    private func fetchProxiesSequenced(
        using client: any MihomoAPI
    ) async throws -> (snapshot: ProxiesSnapshot, fetchSequence: UInt64) {
        let fetchSeq = nodeSwitchState.allocateFetchSequence()
        let snapshot = try await client.fetchProxies()
        return (snapshot, fetchSeq)
    }

    @discardableResult
    private func applyFreshProxiesSnapshot(
        _ snapshot: ProxiesSnapshot,
        fetchSequence: UInt64,
        generation: UInt64
    ) -> ProxiesSnapshot {
        let merged = nodeSwitchState.mergeFreshSnapshot(
            snapshot,
            fetchSequence: fetchSequence,
            current: latestSnapshot
        )
        applyProxiesSnapshot(merged)
        reconcilePendingAutoSwitches(
            with: merged,
            fetchSequence: fetchSequence,
            generation: generation
        )
        return merged
    }

    private func reconcilePendingAutoSwitches(
        with snapshot: ProxiesSnapshot,
        fetchSequence: UInt64,
        generation: UInt64
    ) {
        let maxAge = failoverSettings.cooldownSeconds > 0
            ? TimeInterval(failoverSettings.cooldownSeconds)
            : 120.0
        let resolutions = nodeSwitchState.reconcilePendingAutoSwitches(
            with: snapshot,
            fetchSequence: fetchSequence,
            connectionGeneration: generation,
            maxPendingAgeSeconds: maxAge,
            at: Date()
        )

        var didRecordCooldown = false
        for resolution in resolutions {
            switch resolution {
            case .confirmedRecordCooldown(let pending):
                failoverCoordinator.recordAutoSwitchSuccess(
                    groupName: pending.groupName,
                    to: pending.targetNode,
                    viewScope: pending.viewScope,
                    at: pending.initiatedAt
                )
                lastAutoSwitchAtByGroup[pending.groupName] = pending.initiatedAt
                overallProbedProfilesByGroup.removeValue(forKey: pending.groupName)
                didRecordCooldown = true
            case .notAppliedResetStreak(let pending, _), .discarded(let pending):
                failoverCoordinator.resetStreak(forGroup: pending.groupName)
                overallProbedProfilesByGroup.removeValue(forKey: pending.groupName)
            }
        }
        if didRecordCooldown && isPopoverVisible {
            schedulePopoverBoundaryRefreshIfNeeded()
        }
    }

    private func schedulePopoverBoundaryRefreshIfNeeded(at now: Date = Date()) {
        popoverBoundaryTask?.cancel()
        popoverBoundaryTask = nil
        guard isPopoverVisible else { return }

        popoverReferenceDate = now
        var sampleDates: [Date] = []
        switch viewMode {
        case .profile:
            for item in rankedProfileMetrics where item.healthLevel != .unknown {
                if let latest = item.recentSamples.last?.timestamp {
                    sampleDates.append(latest)
                }
            }
        case .overall:
            let enabledIds = enabledProfiles.map(\.id)
            for summary in rankedOverallSummaries {
                for id in enabledIds {
                    if let metric = summary.perProfileMetrics[id],
                       metric.healthLevel != .unknown,
                       let latest = metric.recentSamples.last?.timestamp {
                        sampleDates.append(latest)
                    }
                }
            }
        }

        let cooldownDates = Array(lastAutoSwitchAtByGroup.values)
        guard let nextBoundary = SampleFreshnessEvaluator.nextVisualBoundaryDate(
            sampleDates: sampleDates,
            staleThresholdSeconds: sampleStaleThresholdSeconds,
            cooldownStartDates: cooldownDates,
            cooldownSeconds: failoverSettings.cooldownSeconds,
            at: now
        ) else {
            return
        }

        let waitSeconds = max(0.25, nextBoundary.timeIntervalSince(now) + 0.15)
        let sleepNs = UInt64(waitSeconds * 1_000_000_000)
        popoverBoundaryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: sleepNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isPopoverVisible else { return }
            self.schedulePopoverBoundaryRefreshIfNeeded()
        }
    }

    private func matchesConnectionGeneration(_ generation: UInt64) -> Bool {
        connectionGeneration == generation
    }

    private func markGroupWriteCompletedIfCurrent(groupName: String, generation: UInt64) -> UInt64 {
        guard connectionGeneration == generation else { return 0 }
        return nodeSwitchState.markGroupWriteCompleted(groupName: groupName)
    }

    private func allocateFetchSequenceIfCurrent(generation: UInt64) -> UInt64 {
        guard connectionGeneration == generation else { return 0 }
        return nodeSwitchState.allocateFetchSequence()
    }

    private func syncSwitchingState() {
        let next = nodeSwitchState.switchingNodeByGroup
        if switchingNodeByGroup != next {
            switchingNodeByGroup = next
        }
    }

    private func pruneStaleHistoryIfNeeded(
        for snapshot: ProxiesSnapshot,
        in scheduler: ProbeScheduler
    ) async {
        let now = Date()
        if let last = lastHistoryPruneAt, now.timeIntervalSince(last) < 600.0 {
            return
        }
        lastHistoryPruneAt = now
        let validNodes = Set(snapshot.nodes.keys).union(snapshot.groups.keys)
        await scheduler.pruneStaleHistory(at: now, keepingNodes: validNodes)
    }

    private func setConnectionState(_ newState: ConnectionState) {
        if connectionState != newState {
            connectionState = newState
        }
        switch newState {
        case .connecting, .disconnected:
            syncMenuBarState(currentProfileMetrics: nil, currentOverallSummary: nil)
        case .connected:
            break
        }
    }

    private func clearPopoverMetricCachesIfNeeded() {
        if !profileMetricsByNode.isEmpty {
            profileMetricsByNode = [:]
        }
        if !overallSummariesByNode.isEmpty {
            overallSummariesByNode = [:]
        }
        if !rankedProfileMetrics.isEmpty {
            rankedProfileMetrics = []
        }
        if !rankedOverallSummaries.isEmpty {
            rankedOverallSummaries = []
        }
    }

    private func syncMenuBarState(
        currentProfileMetrics: NodeProfileMetrics?,
        currentOverallSummary: NodeOverallSummary?
    ) {
        let newHealth: HealthLevel
        let newDisconnected: Bool
        let newTitle: String

        switch connectionState {
        case .connecting:
            newHealth = .unknown
            newDisconnected = false
            newTitle = "连接中"
        case .disconnected:
            newHealth = .unknown
            newDisconnected = true
            newTitle = "离线"
        case .connected:
            newDisconnected = false
            guard let node = currentNodeName, !node.isEmpty else {
                newHealth = .unknown
                newTitle = "ClashPulse"
                break
            }
            let shortName = UIFormatters.compactNodeName(node, maxLength: 14)
            switch viewMode {
            case .profile:
                newHealth = currentProfileMetrics?.healthLevel ?? .unknown
                if let p50 = currentProfileMetrics?.p50Ms {
                    newTitle = "\(shortName) · \(p50)ms"
                } else if let metrics = currentProfileMetrics, metrics.healthLevel != .unknown {
                    newTitle = "\(shortName) · \(metrics.healthScore)分"
                } else {
                    newTitle = shortName
                }
            case .overall:
                newHealth = currentOverallSummary?.overallLevel ?? .unknown
                if let summary = currentOverallSummary, summary.overallLevel != .unknown {
                    newTitle = "\(shortName) · \(summary.overallScore)分"
                } else {
                    newTitle = shortName
                }
            }
        }

        if menuBarHealthLevel != newHealth {
            menuBarHealthLevel = newHealth
        }
        if isMenuBarDisconnected != newDisconnected {
            isMenuBarDisconnected = newDisconnected
        }
        if menuBarTitle != newTitle {
            menuBarTitle = newTitle
        }
    }

    private func syncMenuBarStateFromScheduler() async {
        guard case .connected = connectionState,
              let scheduler,
              let node = currentNodeName,
              !node.isEmpty else {
            syncMenuBarState(currentProfileMetrics: nil, currentOverallSummary: nil)
            return
        }

        switch viewMode {
        case .profile(let id):
            let metrics = await scheduler.metrics(forNode: node, profileId: id)
            syncMenuBarState(currentProfileMetrics: metrics, currentOverallSummary: nil)
        case .overall:
            let summary = await scheduler.overallSummary(forNode: node)
            syncMenuBarState(currentProfileMetrics: nil, currentOverallSummary: summary)
        }
    }

    private func handleConnectionLost(_ error: Error, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        adHocProbeTask?.cancel()
        adHocProbeTask = nil
        popoverBoundaryTask?.cancel()
        popoverBoundaryTask = nil
        connectionGeneration &+= 1
        nodeSwitchState.invalidateForGenerationChange(newGeneration: connectionGeneration)
        syncSwitchingState()
        client = nil
        scheduler = nil
        isReconnecting = false
        overallProbedProfilesByGroup.removeAll()
        lastLightweightProbeAt = nil
        lastHistoryPruneAt = nil
        lastProxiesFetchAt = nil
        let diagnosis = DisconnectClassifier.classify(
            error,
            overrideMode: controllerOverride.mode,
            endpointLabel: nil,
            wasConnectedBefore: true
        )
        setConnectionState(.disconnected(diagnosis))
        wakeMonitorLoop()
    }

    private func showToast(_ text: String, isError: Bool = false) {
        showToast(text, style: isError ? .error : .success)
    }

    private func showToast(_ text: String, style: ToastMessage.Style) {
        toastDismissTask?.cancel()
        toast = ToastMessage(text: text, style: style)
        toastDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 2_800_000_000)
            } catch {
                return
            }
            self?.toast = nil
        }
    }

    // MARK: - Testing Support

    func installTestConnection(
        client: any MihomoAPI,
        snapshot: ProxiesSnapshot,
        selectedGroupName: String,
        scheduler: ProbeScheduler? = nil
    ) {
        self.client = client
        self.scheduler = scheduler
        self.selectedGroupName = selectedGroupName
        self.failoverCoordinator.baseSettings = self.failoverSettings
        self.connectionState = .connected(version: "mock", endpointLabel: "mock://local")
        let seq = nodeSwitchState.allocateFetchSequence()
        _ = applyFreshProxiesSnapshot(snapshot, fetchSequence: seq, generation: connectionGeneration)
        self.proxiesSnapshot = self.latestSnapshot
    }

    var testLatestSnapshot: ProxiesSnapshot? {
        latestSnapshot
    }

    func testHasPendingAutoSwitch(forGroup groupName: String) -> Bool {
        nodeSwitchState.hasPendingAutoSwitch(forGroup: groupName)
    }

    func testSetMetrics(_ profileMetrics: [NodeProfileMetrics], overallSummary: NodeOverallSummary) {
        self.rankedProfileMetrics = profileMetrics
        self.profileMetricsByNode = Dictionary(uniqueKeysWithValues: profileMetrics.map { ($0.nodeName, $0) })
        self.rankedOverallSummaries = [overallSummary]
        self.overallSummariesByNode = [overallSummary.nodeName: overallSummary]
    }

    func testSetBoundaryState(
        profileMetrics: [NodeProfileMetrics],
        overallSummary: NodeOverallSummary,
        cooldownByGroup: [String: Date] = [:]
    ) {
        self.isPopoverVisible = true
        self.popoverReferenceDate = Date()
        for (groupName, date) in cooldownByGroup {
            self.lastAutoSwitchAtByGroup[groupName] = date
        }
        testSetMetrics(profileMetrics, overallSummary: overallSummary)
        schedulePopoverBoundaryRefreshIfNeeded()
    }

    func testEvaluateGuardedGroup(
        _ groupName: String,
        preTickNode: String,
        probedNodesByProfile: [String: Set<String>]
    ) async {
        _ = await evaluateGuardedGroup(
            groupName,
            preTickNode: preTickNode,
            probedNodesByProfile: probedNodesByProfile,
            allowOverallAccumulation: false,
            expectedGeneration: connectionGeneration
        )
    }

    func testNextMonitorSleepSeconds() async -> TimeInterval {
        await computeNextMonitorSleepSeconds()
    }

    func testPerformMonitorTick() async {
        await performMonitorTick()
    }
}
