import Foundation

public enum ControllerEndpoint: Codable, Equatable, Hashable, Sendable {
    case unixSocket(path: String, secret: String?)
    case http(baseURL: URL, secret: String?)

    public var secret: String? {
        switch self {
        case .unixSocket(_, let secret), .http(_, let secret):
            guard let secret, !secret.isEmpty else { return nil }
            return secret
        }
    }

    public var isUnixSocket: Bool {
        if case .unixSocket = self {
            return true
        }
        return false
    }

    /// Human-readable description that never exposes raw secrets.
    public var displayDescription: String {
        let authSuffix = secret != nil ? " (auth)" : ""
        switch self {
        case .unixSocket(let path, _):
            return "unix://\(path)\(authSuffix)"
        case .http(let baseURL, _):
            return "\(baseURL.absoluteString)\(authSuffix)"
        }
    }
}

public struct ControllerOverride: Codable, Equatable, Hashable, Sendable {
    public enum Mode: String, Codable, Equatable, Hashable, Sendable {
        case auto
        case unixSocket
        case http
    }

    public var mode: Mode
    public var unixSocketPath: String?
    public var httpURL: String?
    public var secret: String?

    public init(
        mode: Mode = .auto,
        unixSocketPath: String? = nil,
        httpURL: String? = nil,
        secret: String? = nil
    ) {
        self.mode = mode
        self.unixSocketPath = unixSocketPath
        self.httpURL = httpURL
        self.secret = secret
    }

    public func resolvedEndpoint() -> ControllerEndpoint? {
        let trimmedSecret = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSecret = (trimmedSecret?.isEmpty == false) ? trimmedSecret : nil

        switch mode {
        case .auto:
            return nil
        case .unixSocket:
            guard let path = unixSocketPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else {
                return nil
            }
            return .unixSocket(path: path, secret: normalizedSecret)
        case .http:
            guard let raw = httpURL,
                  let url = MihomoDiscovery.normalizeControllerURL(raw) else {
                return nil
            }
            return .http(baseURL: url, secret: normalizedSecret)
        }
    }
}

public struct MihomoVersion: Codable, Equatable, Hashable, Sendable {
    public let version: String
    public let meta: Bool?
    public let premium: Bool?

    public init(version: String, meta: Bool? = nil, premium: Bool? = nil) {
        self.version = version
        self.meta = meta
        self.premium = premium
    }
}

public struct ProxyDelayHistoryEntry: Codable, Equatable, Hashable, Sendable {
    public let time: String
    public let delay: Int

    public init(time: String, delay: Int) {
        self.time = time
        self.delay = delay
    }
}

public struct ProxyNode: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }

    public let name: String
    public let type: String
    public let udp: Bool
    public let alive: Bool
    public let history: [ProxyDelayHistoryEntry]

    public init(
        name: String,
        type: String,
        udp: Bool = false,
        alive: Bool = true,
        history: [ProxyDelayHistoryEntry] = []
    ) {
        self.name = name
        self.type = type
        self.udp = udp
        self.alive = alive
        self.history = history
    }

    public var latestMihomoDelayMs: Int? {
        history.last(where: { $0.delay > 0 })?.delay
    }
}

public struct ProxyGroup: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }

    public let name: String
    public let type: String
    public let now: String?
    public let all: [String]
    public let hidden: Bool
    public let icon: String?

    public init(
        name: String,
        type: String,
        now: String? = nil,
        all: [String] = [],
        hidden: Bool = false,
        icon: String? = nil
    ) {
        self.name = name
        self.type = type
        self.now = now
        self.all = all
        self.hidden = hidden
        self.icon = icon
    }

    public var isSelector: Bool {
        type == "Selector"
    }

    public var isReadOnlyAutoGroup: Bool {
        !isSelector
    }
}

public struct ProxiesSnapshot: Codable, Equatable, Sendable {
    public static let groupTypes: Set<String> = [
        "Selector", "URLTest", "Fallback", "LoadBalance", "Relay"
    ]

    public static let readOnlyAutoGroupTypes: Set<String> = [
        "URLTest", "Fallback", "LoadBalance"
    ]

    public static let builtinTypes: Set<String> = [
        "Direct", "Reject", "RejectDrop", "Pass", "PassRule", "Compatible"
    ]

    public static let builtinNames: Set<String> = [
        "DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE"
    ]

    public let nodes: [String: ProxyNode]
    public let groups: [String: ProxyGroup]

    public init(nodes: [String: ProxyNode], groups: [String: ProxyGroup]) {
        self.nodes = nodes
        self.groups = groups
    }

    private static func isPrimaryProxyGroupName(_ name: String) -> Bool {
        name.caseInsensitiveCompare("PROXY") == .orderedSame || name == "节点选择"
    }

    private static func isGlobalGroupName(_ name: String) -> Bool {
        name.caseInsensitiveCompare("GLOBAL") == .orderedSame
    }

    private static func isPrimaryAutoGroupName(_ name: String) -> Bool {
        name.caseInsensitiveCompare("AUTO") == .orderedSame
    }

    private var globalOrderIndex: [String: Int] {
        guard let globalGroup = groups["GLOBAL"]
            ?? groups.values.first(where: { Self.isGlobalGroupName($0.name) }) else {
            return [:]
        }
        var order: [String: Int] = [:]
        for (index, entry) in globalGroup.all.enumerated() where order[entry] == nil {
            order[entry] = index
        }
        return order
    }

    /// All `Selector` groups, placing `PROXY`/`节点选择` first, then other non-`GLOBAL`
    /// selectors (preferring `GLOBAL.all` order), then hidden selectors, and `GLOBAL` last.
    public var selectorGroups: [ProxyGroup] {
        let order = globalOrderIndex

        func tier(for group: ProxyGroup) -> Int {
            if Self.isGlobalGroupName(group.name) {
                return 3
            }
            if group.hidden {
                return 2
            }
            if Self.isPrimaryProxyGroupName(group.name) {
                return 0
            }
            return 1
        }

        return groups.values
            .filter(\.isSelector)
            .sorted { lhs, rhs in
                let lhsTier = tier(for: lhs)
                let rhsTier = tier(for: rhs)
                if lhsTier != rhsTier {
                    return lhsTier < rhsTier
                }
                let lhsOrder = order[lhs.name] ?? Int.max
                let rhsOrder = order[rhs.name] ?? Int.max
                if lhsOrder != rhsOrder {
                    return lhsOrder < rhsOrder
                }
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.name < rhs.name
            }
    }

    /// Non-hidden read-only auto-test groups (`URLTest`, `Fallback`, `LoadBalance`),
    /// preferring `GLOBAL.all` order when available, else `AUTO` first then alphabetical.
    public var readOnlyGroups: [ProxyGroup] {
        let order = globalOrderIndex
        return groups.values
            .filter { Self.readOnlyAutoGroupTypes.contains($0.type) && !$0.hidden }
            .sorted { lhs, rhs in
                let lhsOrder = order[lhs.name] ?? Int.max
                let rhsOrder = order[rhs.name] ?? Int.max
                if lhsOrder != rhsOrder {
                    return lhsOrder < rhsOrder
                }
                let lhsIsAuto = Self.isPrimaryAutoGroupName(lhs.name)
                let rhsIsAuto = Self.isPrimaryAutoGroupName(rhs.name)
                if lhsIsAuto != rhsIsAuto {
                    return lhsIsAuto && !rhsIsAuto
                }
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.name < rhs.name
            }
    }

    /// All monitorable groups: switchable `Selector` groups followed by read-only auto groups.
    public var monitorableGroups: [ProxyGroup] {
        selectorGroups + readOnlyGroups
    }

    /// Returns whether the named group is eligible for monitoring in the main group picker.
    public func isMonitorableGroup(_ name: String) -> Bool {
        guard let group = groups[name] else { return false }
        if group.isSelector {
            return true
        }
        return Self.readOnlyAutoGroupTypes.contains(group.type) && !group.hidden
    }

    /// Preferred initial group: non-hidden, non-`GLOBAL`, non-empty `Selector`,
    /// falling back to any `Selector` and then read-only auto groups if no selectors exist.
    public var defaultSelectedGroupName: String? {
        let selectors = selectorGroups
        if let preferred = selectors.first(where: {
            !$0.hidden
                && !Self.isGlobalGroupName($0.name)
                && !probeableMembers(inGroup: $0.name).isEmpty
        }) {
            return preferred.name
        }
        if let nonEmpty = selectors.first(where: { !probeableMembers(inGroup: $0.name).isEmpty }) {
            return nonEmpty.name
        }
        if let firstSelector = selectors.first {
            return firstSelector.name
        }
        let readOnly = readOnlyGroups
        if let nonEmptyReadOnly = readOnly.first(where: { !probeableMembers(inGroup: $0.name).isEmpty }) {
            return nonEmptyReadOnly.name
        }
        return readOnly.first?.name
    }

    /// Members of a group suitable for delay probing, preserving group order and omitting builtins.
    public func probeableMembers(inGroup groupName: String, includeSubGroups: Bool = true) -> [String] {
        guard let group = groups[groupName] else { return [] }
        return group.all.filter { memberName in
            if Self.builtinNames.contains(memberName) || Self.builtinNames.contains(memberName.uppercased()) {
                return false
            }
            if let node = nodes[memberName] {
                return !Self.builtinTypes.contains(node.type)
            }
            if let subGroup = groups[memberName] {
                if Self.builtinTypes.contains(subGroup.type) {
                    return false
                }
                return includeSubGroups
            }
            return true
        }
    }
}

public struct ProbeSample: Codable, Equatable, Hashable, Sendable {
    public let timestamp: Date
    public let latencyMs: Int?
    public let error: String?

    public init(timestamp: Date = Date(), latencyMs: Int?, error: String? = nil) {
        self.timestamp = timestamp
        self.latencyMs = latencyMs
        self.error = error
    }

    public var isSuccess: Bool {
        guard let latencyMs else { return false }
        return error == nil && latencyMs > 0
    }

    public static func success(latencyMs: Int, at timestamp: Date = Date()) -> ProbeSample {
        ProbeSample(timestamp: timestamp, latencyMs: latencyMs, error: nil)
    }

    public static func failure(error: String, at timestamp: Date = Date()) -> ProbeSample {
        ProbeSample(timestamp: timestamp, latencyMs: nil, error: error)
    }
}

public struct ProbeProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var url: String
    public var boundGroupName: String?
    public var slowThresholdMs: Int
    public var isEnabled: Bool
    public let isPreset: Bool

    public init(
        id: String,
        name: String,
        url: String,
        boundGroupName: String? = nil,
        slowThresholdMs: Int = 800,
        isEnabled: Bool = true,
        isPreset: Bool = false
    ) {
        self.id = id
        self.name = name
        self.url = Self.normalizeURLString(url)
        self.boundGroupName = boundGroupName
        self.slowThresholdMs = max(1, slowThresholdMs)
        self.isEnabled = isEnabled
        self.isPreset = isPreset
    }

    public static let defaultPresets: [ProbeProfile] = [
        ProbeProfile(
            id: "preset.antigravity",
            name: "Antigravity",
            url: "https://cloudcode-pa.googleapis.com",
            boundGroupName: nil,
            slowThresholdMs: 800,
            isEnabled: true,
            isPreset: true
        ),
        ProbeProfile(
            id: "preset.openai",
            name: "OpenAI",
            url: "https://api.openai.com/v1/models",
            boundGroupName: nil,
            slowThresholdMs: 800,
            isEnabled: true,
            isPreset: true
        ),
        ProbeProfile(
            id: "preset.claude",
            name: "Claude",
            url: "https://api.anthropic.com",
            boundGroupName: nil,
            slowThresholdMs: 800,
            isEnabled: false,
            isPreset: true
        ),
        ProbeProfile(
            id: "preset.github",
            name: "GitHub",
            url: "https://api.github.com",
            boundGroupName: nil,
            slowThresholdMs: 800,
            isEnabled: true,
            isPreset: true
        ),
        ProbeProfile(
            id: "preset.gstatic204",
            name: "Gstatic 204",
            url: "https://www.gstatic.com/generate_204",
            boundGroupName: nil,
            slowThresholdMs: 500,
            isEnabled: true,
            isPreset: true
        )
    ]

    public static func custom(
        id: String = UUID().uuidString,
        name: String,
        url: String,
        boundGroupName: String? = nil,
        slowThresholdMs: Int = 800,
        isEnabled: Bool = true
    ) -> ProbeProfile {
        ProbeProfile(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            url: normalizeURLString(url),
            boundGroupName: boundGroupName,
            slowThresholdMs: slowThresholdMs,
            isEnabled: isEnabled,
            isPreset: false
        )
    }

    public static func validatedNormalizedURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }

        let candidate: String
        let lower = trimmed.lowercased()
        if trimmed.contains("://") {
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
                return nil
            }
            candidate = trimmed
        } else {
            if !trimmed.hasPrefix("[") {
                let firstSlash = trimmed.firstIndex(of: "/") ?? trimmed.endIndex
                let authority = trimmed[..<firstSlash]
                if let colonIndex = authority.firstIndex(of: ":") {
                    let portPart = authority[authority.index(after: colonIndex)...]
                    guard let port = Int(portPart), (1...65535).contains(port) else {
                        return nil
                    }
                }
            }
            candidate = "https://\(trimmed)"
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty,
              host != ".",
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              let url = components.url else {
            return nil
        }
        return url.absoluteString
    }

    private static func normalizeURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }
}

public enum HealthLevel: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case unknown
    case bad
    case warn
    case good

    private var sortRank: Int {
        switch self {
        case .unknown: return 0
        case .bad: return 1
        case .warn: return 2
        case .good: return 3
        }
    }

    public static func < (lhs: HealthLevel, rhs: HealthLevel) -> Bool {
        lhs.sortRank < rhs.sortRank
    }
}

public struct NodeProfileMetrics: Codable, Equatable, Hashable, Sendable {
    public let nodeName: String
    public let profileId: String
    public let p50Ms: Int?
    public let p95Ms: Int?
    public let jitterMs: Double?
    public let successRate: Double
    public let consecutiveTrailingFailures: Int
    public let healthScore: Int
    public let healthLevel: HealthLevel
    public let recentSamples: [ProbeSample]

    public init(
        nodeName: String,
        profileId: String,
        p50Ms: Int?,
        p95Ms: Int?,
        jitterMs: Double?,
        successRate: Double,
        consecutiveTrailingFailures: Int,
        healthScore: Int,
        healthLevel: HealthLevel,
        recentSamples: [ProbeSample]
    ) {
        self.nodeName = nodeName
        self.profileId = profileId
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.jitterMs = jitterMs
        self.successRate = successRate
        self.consecutiveTrailingFailures = consecutiveTrailingFailures
        self.healthScore = healthScore
        self.healthLevel = healthLevel
        self.recentSamples = recentSamples
    }
}

public struct NodeOverallSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { nodeName }

    public let nodeName: String
    public let overallScore: Int
    public let overallLevel: HealthLevel
    public let perProfileMetrics: [String: NodeProfileMetrics]
    public let bottleneckProfileId: String?

    public init(
        nodeName: String,
        overallScore: Int,
        overallLevel: HealthLevel,
        perProfileMetrics: [String: NodeProfileMetrics],
        bottleneckProfileId: String?
    ) {
        self.nodeName = nodeName
        self.overallScore = overallScore
        self.overallLevel = overallLevel
        self.perProfileMetrics = perProfileMetrics
        self.bottleneckProfileId = bottleneckProfileId
    }
}

public struct FailoverSettings: Codable, Equatable, Hashable, Sendable {
    public var alertsEnabled: Bool
    public var autoSwitchEnabled: Bool
    public var consecutiveFailuresForAlert: Int
    public var consecutiveFailuresForSwitch: Int
    public var minScoreAdvantageToSwitch: Int
    public var cooldownSeconds: Int

    public init(
        alertsEnabled: Bool = true,
        autoSwitchEnabled: Bool = false,
        consecutiveFailuresForAlert: Int = 2,
        consecutiveFailuresForSwitch: Int = 3,
        minScoreAdvantageToSwitch: Int = 20,
        cooldownSeconds: Int = 300
    ) {
        self.alertsEnabled = alertsEnabled
        self.autoSwitchEnabled = autoSwitchEnabled
        self.consecutiveFailuresForAlert = max(1, consecutiveFailuresForAlert)
        self.consecutiveFailuresForSwitch = max(1, consecutiveFailuresForSwitch)
        self.minScoreAdvantageToSwitch = max(1, minScoreAdvantageToSwitch)
        self.cooldownSeconds = max(0, cooldownSeconds)
    }
}

public struct GroupFailoverPolicy: Codable, Equatable, Hashable, Sendable {
    public var autoSwitchEnabled: Bool
    /// `nil` means `.overall` (综合); non-nil means a specific `ProbeProfile.id`.
    public var probeScopeId: String?

    public init(
        autoSwitchEnabled: Bool = false,
        probeScopeId: String? = nil
    ) {
        self.autoSwitchEnabled = autoSwitchEnabled
        self.probeScopeId = probeScopeId
    }

    public static func resolvedPolicy(
        forGroup groupName: String,
        savedPolicies: [String: GroupFailoverPolicy],
        profiles: [ProbeProfile]
    ) -> GroupFailoverPolicy {
        let enabledIds = Set(profiles.filter(\.isEnabled).map(\.id))
        if var saved = savedPolicies[groupName] {
            if let scopeId = saved.probeScopeId,
               scopeId.isEmpty || !enabledIds.contains(scopeId) {
                saved.probeScopeId = nil
            }
            return saved
        }
        let defaultScopeId = profiles.first(where: {
            $0.isEnabled && $0.boundGroupName == groupName
        })?.id
        return GroupFailoverPolicy(
            autoSwitchEnabled: false,
            probeScopeId: defaultScopeId
        )
    }
}
