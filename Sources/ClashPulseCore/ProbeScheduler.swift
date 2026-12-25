import Foundation

public struct ProbeSchedulerConfig: Equatable, Sendable {
    public var maxHistorySamples: Int
    public var maxHistoryAgeSeconds: TimeInterval
    public var scoringWindowSize: Int
    public var maxConcurrency: Int
    public var probeTimeoutMs: Int
    public var activeProfileIntervalSeconds: TimeInterval
    public var backgroundProfileIntervalSeconds: TimeInterval

    public init(
        maxHistorySamples: Int = 60,
        maxHistoryAgeSeconds: TimeInterval = 1800,
        scoringWindowSize: Int = HealthScorer.defaultWindowSize,
        maxConcurrency: Int = 5,
        probeTimeoutMs: Int = 5000,
        activeProfileIntervalSeconds: TimeInterval = 30,
        backgroundProfileIntervalSeconds: TimeInterval = 90
    ) {
        self.maxHistorySamples = max(1, maxHistorySamples)
        self.maxHistoryAgeSeconds = max(1, maxHistoryAgeSeconds)
        self.scoringWindowSize = max(1, scoringWindowSize)
        self.maxConcurrency = max(1, maxConcurrency)
        self.probeTimeoutMs = max(100, probeTimeoutMs)
        self.activeProfileIntervalSeconds = max(1, activeProfileIntervalSeconds)
        self.backgroundProfileIntervalSeconds = max(1, backgroundProfileIntervalSeconds)
    }
}

public actor ProbeScheduler {
    private struct HistoryKey: Hashable {
        let nodeName: String
        let profileId: String
    }

    private let client: any MihomoAPI
    private var config: ProbeSchedulerConfig
    private let nowProvider: @Sendable () -> Date

    private var profiles: [ProbeProfile]
    private var starredNodes: Set<String>
    private var currentNode: String?
    private var activeProfileId: String?
    private var history: [HistoryKey: [ProbeSample]] = [:]
    private var lastProfileProbeAt: [String: Date] = [:]
    private var pollingTask: Task<Void, Never>?

    public init(
        client: any MihomoAPI,
        config: ProbeSchedulerConfig = .init(),
        profiles: [ProbeProfile] = ProbeProfile.defaultPresets,
        starredNodes: Set<String> = [],
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.config = config
        self.profiles = profiles
        self.starredNodes = starredNodes
        self.nowProvider = nowProvider
    }

    deinit {
        pollingTask?.cancel()
    }

    // MARK: - State Configuration

    public func updateProfiles(_ newProfiles: [ProbeProfile]) {
        profiles = newProfiles
        let validIds = Set(newProfiles.map(\.id))
        pruneProfiles(keeping: validIds)
    }

    public func pruneProfiles(keeping validProfileIds: Set<String>) {
        history = history.filter { validProfileIds.contains($0.key.profileId) }
        lastProfileProbeAt = lastProfileProbeAt.filter { validProfileIds.contains($0.key) }
        if let activeProfileId, !validProfileIds.contains(activeProfileId) {
            self.activeProfileId = nil
        }
    }

    public func pruneStaleHistory(
        at date: Date? = nil,
        keepingNodes validNodeNames: Set<String>? = nil
    ) {
        let now = date ?? nowProvider()
        var updated: [HistoryKey: [ProbeSample]] = [:]
        updated.reserveCapacity(history.count)
        for (key, existing) in history {
            if let validNodeNames, !validNodeNames.contains(key.nodeName) {
                continue
            }
            let pruned = prune(existing, now: now)
            if !pruned.isEmpty {
                updated[key] = pruned
            }
        }
        history = updated
    }

    public func getProfiles() -> [ProbeProfile] {
        profiles
    }

    public func setStarredNodes(_ nodes: Set<String>) {
        starredNodes = nodes
    }

    public func toggleStarredNode(_ nodeName: String) {
        if starredNodes.contains(nodeName) {
            starredNodes.remove(nodeName)
        } else {
            starredNodes.insert(nodeName)
        }
    }

    public func getStarredNodes() -> Set<String> {
        starredNodes
    }

    public func setCurrentNode(_ nodeName: String?) {
        currentNode = nodeName
    }

    public func getCurrentNode() -> String? {
        currentNode
    }

    public func setActiveProfile(id: String?) {
        activeProfileId = id
    }

    public func getActiveProfileId() -> String? {
        activeProfileId
    }

    public func monitoredPoolNodes() -> [String] {
        var pool = starredNodes
        if let currentNode, !currentNode.isEmpty {
            pool.insert(currentNode)
        }
        return pool.sorted()
    }

    public func clearHistory() {
        history.removeAll()
        lastProfileProbeAt.removeAll()
    }

    // MARK: - Cadence

    public func dueProfiles(
        at date: Date? = nil,
        activeCadenceProfileIds: Set<String> = [],
        consideredProfileIds: Set<String>? = nil
    ) -> [ProbeProfile] {
        let now = date ?? nowProvider()
        return profiles.filter { profile in
            guard profile.isEnabled else { return false }
            if let consideredProfileIds, !consideredProfileIds.contains(profile.id) {
                return false
            }
            let interval = effectiveInterval(
                for: profile,
                activeProfileId: activeProfileId,
                activeCadenceProfileIds: activeCadenceProfileIds
            )
            guard let last = lastProfileProbeAt[profile.id] else { return true }
            return now.timeIntervalSince(last) >= interval
        }
    }

    /// Returns seconds (>= 0) until any considered enabled profile becomes due.
    /// Returns `0` when at least one profile is due now, or `.infinity` when none are eligible.
    public func nextDueDelay(
        activeProfileId: String?,
        guardedProfileIds: Set<String> = [],
        consideredProfileIds: Set<String>? = nil,
        at date: Date? = nil
    ) -> TimeInterval {
        let now = date ?? nowProvider()
        var minDelay = TimeInterval.infinity
        for profile in profiles {
            guard profile.isEnabled else { continue }
            if let consideredProfileIds, !consideredProfileIds.contains(profile.id) {
                continue
            }
            guard let last = lastProfileProbeAt[profile.id] else {
                return 0
            }
            let interval = effectiveInterval(
                for: profile,
                activeProfileId: activeProfileId,
                activeCadenceProfileIds: guardedProfileIds
            )
            let elapsed = now.timeIntervalSince(last)
            let remaining = elapsed < 0 ? interval : (interval - elapsed)
            if remaining <= 0 {
                return 0
            }
            if remaining < minDelay {
                minDelay = remaining
            }
        }
        return minDelay
    }

    public func hasDueProfiles(
        activeProfileId: String?,
        guardedProfileIds: Set<String> = [],
        consideredProfileIds: Set<String>? = nil,
        at date: Date? = nil
    ) -> Bool {
        nextDueDelay(
            activeProfileId: activeProfileId,
            guardedProfileIds: guardedProfileIds,
            consideredProfileIds: consideredProfileIds,
            at: date
        ) <= 0
    }

    public func updateIntervals(activeSeconds: TimeInterval, backgroundSeconds: TimeInterval? = nil) {
        config.activeProfileIntervalSeconds = max(1, activeSeconds)
        if let backgroundSeconds {
            config.backgroundProfileIntervalSeconds = max(1, backgroundSeconds)
        }
    }

    public func lastProbeDate(forProfileId profileId: String) -> Date? {
        lastProfileProbeAt[profileId]
    }

    public func isProfileStale(_ profileId: String, at date: Date? = nil) -> Bool {
        guard let profile = profiles.first(where: { $0.id == profileId }), profile.isEnabled else {
            return false
        }
        let now = date ?? nowProvider()
        guard let last = lastProfileProbeAt[profileId] else { return true }
        return now.timeIntervalSince(last) >= effectiveInterval(for: profile, activeProfileId: activeProfileId)
    }

    private func effectiveInterval(
        for profile: ProbeProfile,
        activeProfileId: String?,
        activeCadenceProfileIds: Set<String> = []
    ) -> TimeInterval {
        if activeProfileId == nil
            || activeProfileId == profile.id
            || activeCadenceProfileIds.contains(profile.id) {
            return config.activeProfileIntervalSeconds
        }
        return config.backgroundProfileIntervalSeconds
    }

    // MARK: - Probing

    @discardableResult
    public func probeNode(_ nodeName: String, profile: ProbeProfile) async -> ProbeSample {
        let client = self.client
        let timeoutMs = self.config.probeTimeoutMs
        let nowProvider = self.nowProvider

        let sample = await Self.executeSingleProbe(
            client: client,
            nodeName: nodeName,
            url: profile.url,
            timeoutMs: timeoutMs,
            nowProvider: nowProvider
        )
        recordSample(sample, forNode: nodeName, profileId: profile.id)
        return sample
    }

    @discardableResult
    public func probeBatch(
        nodes: [String],
        profile: ProbeProfile,
        maxConcurrency: Int? = nil,
        recordProfileTimestamp: Bool = true
    ) async -> [String: ProbeSample] {
        let uniqueNodes = deduplicatePreservingOrder(nodes)
        guard !uniqueNodes.isEmpty else {
            if recordProfileTimestamp {
                lastProfileProbeAt[profile.id] = nowProvider()
            }
            return [:]
        }

        let limit = max(1, maxConcurrency ?? config.maxConcurrency)
        let client = self.client
        let timeoutMs = config.probeTimeoutMs
        let url = profile.url
        let nowProvider = self.nowProvider

        var results: [String: ProbeSample] = [:]
        results.reserveCapacity(uniqueNodes.count)

        await withTaskGroup(of: (String, ProbeSample).self) { group in
            var nextIndex = 0
            let initialCount = min(limit, uniqueNodes.count)
            for _ in 0..<initialCount {
                let nodeName = uniqueNodes[nextIndex]
                nextIndex += 1
                group.addTask {
                    let sample = await Self.executeSingleProbe(
                        client: client,
                        nodeName: nodeName,
                        url: url,
                        timeoutMs: timeoutMs,
                        nowProvider: nowProvider
                    )
                    return (nodeName, sample)
                }
            }

            while let (nodeName, sample) = await group.next() {
                results[nodeName] = sample
                recordSample(sample, forNode: nodeName, profileId: profile.id)

                if !Task.isCancelled && nextIndex < uniqueNodes.count {
                    let nextNode = uniqueNodes[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let nextSample = await Self.executeSingleProbe(
                            client: client,
                            nodeName: nextNode,
                            url: url,
                            timeoutMs: timeoutMs,
                            nowProvider: nowProvider
                        )
                        return (nextNode, nextSample)
                    }
                }
            }
        }

        if !Task.isCancelled && recordProfileTimestamp {
            lastProfileProbeAt[profile.id] = nowProvider()
        }
        return results
    }

    @discardableResult
    public func probeMonitoredPool(profile: ProbeProfile) async -> [String: ProbeSample] {
        await probeBatch(nodes: monitoredPoolNodes(), profile: profile)
    }

    @discardableResult
    public func runScheduledTick(nodesOverride: [String]? = nil) async -> [String: [String: ProbeSample]] {
        let now = nowProvider()
        let due = dueProfiles(at: now)
        guard !due.isEmpty else { return [:] }

        let targetNodes = nodesOverride ?? monitoredPoolNodes()
        guard !targetNodes.isEmpty else { return [:] }

        var allResults: [String: [String: ProbeSample]] = [:]
        for profile in due {
            allResults[profile.id] = await probeBatch(nodes: targetNodes, profile: profile)
        }
        return allResults
    }

    @discardableResult
    public func scanAllNodes(
        inGroup groupName: String,
        snapshot: ProxiesSnapshot,
        profile: ProbeProfile
    ) async -> [String: ProbeSample] {
        let members = snapshot.probeableMembers(inGroup: groupName)
        return await probeBatch(nodes: members, profile: profile)
    }

    public func startPolling(
        tickIntervalSeconds: TimeInterval = 5,
        onUpdate: (@Sendable () async -> Void)? = nil
    ) {
        pollingTask?.cancel()
        let sleepNs = UInt64(max(0.5, tickIntervalSeconds) * 1_000_000_000)
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let updated = await self.runScheduledTick()
                if !updated.isEmpty, let onUpdate {
                    await onUpdate()
                }
                do {
                    try await Task.sleep(nanoseconds: sleepNs)
                } catch {
                    break
                }
            }
        }
    }

    public func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    // MARK: - Queries & Ranking

    public func samples(forNode nodeName: String, profileId: String) -> [ProbeSample] {
        let key = HistoryKey(nodeName: nodeName, profileId: profileId)
        guard let existing = history[key] else { return [] }
        let pruned = prune(existing, now: nowProvider())
        if pruned.isEmpty {
            history.removeValue(forKey: key)
        } else {
            history[key] = pruned
        }
        return pruned
    }

    public func metrics(forNode nodeName: String, profileId: String) -> NodeProfileMetrics {
        let threshold = profiles.first(where: { $0.id == profileId })?.slowThresholdMs ?? 800
        let nodeSamples = samples(forNode: nodeName, profileId: profileId)
        return HealthScorer.scoreProfile(
            nodeName: nodeName,
            profileId: profileId,
            samples: nodeSamples,
            slowThresholdMs: threshold,
            windowSize: config.scoringWindowSize
        )
    }

    public func overallSummary(forNode nodeName: String) -> NodeOverallSummary {
        let enabledIds = profiles.filter(\.isEnabled).map(\.id)
        var byProfile: [String: NodeProfileMetrics] = [:]
        for profileId in enabledIds {
            byProfile[profileId] = metrics(forNode: nodeName, profileId: profileId)
        }
        return HealthScorer.overallSummary(
            nodeName: nodeName,
            metricsByProfile: byProfile,
            enabledProfileIds: enabledIds
        )
    }

    public func rankedNodes(
        forProfileId profileId: String,
        candidateNodes: [String]? = nil
    ) -> [NodeProfileMetrics] {
        let nodes = candidateNodes ?? knownNodes(forProfileId: profileId)
        return nodes
            .map { metrics(forNode: $0, profileId: profileId) }
            .sorted { lhs, rhs in
                if lhs.healthLevel != rhs.healthLevel {
                    return lhs.healthLevel > rhs.healthLevel
                }
                if lhs.healthScore != rhs.healthScore {
                    return lhs.healthScore > rhs.healthScore
                }
                let lhsP95 = lhs.p95Ms ?? Int.max
                let rhsP95 = rhs.p95Ms ?? Int.max
                if lhsP95 != rhsP95 {
                    return lhsP95 < rhsP95
                }
                return lhs.nodeName < rhs.nodeName
            }
    }

    public func rankedOverall(candidateNodes: [String]? = nil) -> [NodeOverallSummary] {
        let nodes = candidateNodes ?? allKnownNodes()
        return nodes
            .map { overallSummary(forNode: $0) }
            .sorted { lhs, rhs in
                if lhs.overallLevel != rhs.overallLevel {
                    return lhs.overallLevel > rhs.overallLevel
                }
                if lhs.overallScore != rhs.overallScore {
                    return lhs.overallScore > rhs.overallScore
                }
                return lhs.nodeName < rhs.nodeName
            }
    }

    // MARK: - Private Helpers

    private static func executeSingleProbe(
        client: any MihomoAPI,
        nodeName: String,
        url: String,
        timeoutMs: Int,
        nowProvider: @Sendable () -> Date
    ) async -> ProbeSample {
        do {
            let delayMs = try await client.testDelay(proxyName: nodeName, url: url, timeoutMs: timeoutMs)
            return .success(latencyMs: delayMs, at: nowProvider())
        } catch {
            return .failure(error: error.localizedDescription, at: nowProvider())
        }
    }

    private func recordSample(_ sample: ProbeSample, forNode nodeName: String, profileId: String) {
        let key = HistoryKey(nodeName: nodeName, profileId: profileId)
        var list = history[key] ?? []
        list.append(sample)
        let pruned = prune(list, now: nowProvider())
        if pruned.isEmpty {
            history.removeValue(forKey: key)
        } else {
            history[key] = pruned
        }
    }

    private func prune(_ samples: [ProbeSample], now: Date) -> [ProbeSample] {
        let cutoff = now.addingTimeInterval(-config.maxHistoryAgeSeconds)
        let recent = samples.filter { $0.timestamp >= cutoff }
        if recent.count > config.maxHistorySamples {
            return Array(recent.suffix(config.maxHistorySamples))
        }
        return recent
    }

    private func knownNodes(forProfileId profileId: String) -> [String] {
        var names = Set(monitoredPoolNodes())
        for key in history.keys where key.profileId == profileId {
            names.insert(key.nodeName)
        }
        return names.sorted()
    }

    private func allKnownNodes() -> [String] {
        var names = Set(monitoredPoolNodes())
        for key in history.keys {
            names.insert(key.nodeName)
        }
        return names.sorted()
    }

    private func deduplicatePreservingOrder(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(items.count)
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }
}
