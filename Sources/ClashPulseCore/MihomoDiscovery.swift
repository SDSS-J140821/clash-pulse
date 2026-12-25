import Darwin
import Foundation

public enum MihomoDiscoveryError: Error, Equatable, LocalizedError, Sendable {
    case invalidManualOverride(mode: ControllerOverride.Mode, detail: String)

    public var errorDescription: String? {
        switch self {
        case .invalidManualOverride(let mode, let detail):
            switch mode {
            case .http:
                return "手动 HTTP 控制器地址无效：\(detail)"
            case .unixSocket:
                return "手动 Unix Socket 路径无效：\(detail)"
            case .auto:
                return "控制器覆盖配置无效：\(detail)"
            }
        }
    }
}

public struct DiscoveredCandidate: Equatable, Sendable {
    public let endpoint: ControllerEndpoint
    public let source: String

    public init(endpoint: ControllerEndpoint, source: String) {
        self.endpoint = endpoint
        self.source = source
    }
}

public struct MihomoDiscovery: Sendable {
    public static let defaultFallbackURL = URL(string: "http://127.0.0.1:9090")!

    public let tmpDirectory: URL
    public let appSupportDirectory: URL
    public let homeDirectory: URL
    public let currentUID: uid_t
    private let verifyEndpoint: @Sendable (ControllerEndpoint) async -> Bool

    public init(
        tmpDirectory: URL = URL(fileURLWithPath: "/tmp"),
        appSupportDirectory: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        currentUID: uid_t = getuid(),
        verifyEndpoint: (@Sendable (ControllerEndpoint) async -> Bool)? = nil
    ) {
        self.tmpDirectory = tmpDirectory
        self.homeDirectory = homeDirectory
        self.appSupportDirectory = appSupportDirectory
            ?? homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        self.currentUID = currentUID
        self.verifyEndpoint = verifyEndpoint ?? { endpoint in
            let client = MihomoClient(endpoint: endpoint)
            return (try? await client.fetchVersion()) != nil
        }
    }

    public func discoverCandidates() -> [DiscoveredCandidate] {
        var candidates: [DiscoveredCandidate] = []
        var seenEndpoints: Set<ControllerEndpoint> = []

        func appendUnique(_ candidate: DiscoveredCandidate) {
            if seenEndpoints.insert(candidate.endpoint).inserted {
                candidates.append(candidate)
            }
        }

        // 1. Unix Domain Sockets in tmpDirectory (excluding privileged helper daemon sockets).
        for candidate in discoverUnixSockets() {
            appendUnique(candidate)
        }

        // 2. Standard Clash Party / Mihomo YAML configs.
        let yamlPaths: [(url: URL, label: String)] = [
            (
                appSupportDirectory.appendingPathComponent("mihomo-party/work/config.yaml"),
                "mihomo-party/work/config.yaml"
            ),
            (
                appSupportDirectory.appendingPathComponent("mihomo-party/mihomo.yaml"),
                "mihomo-party/mihomo.yaml"
            ),
            (
                appSupportDirectory.appendingPathComponent("clash-party/work/config.yaml"),
                "clash-party/work/config.yaml"
            ),
            (
                appSupportDirectory.appendingPathComponent("clash-party/mihomo.yaml"),
                "clash-party/mihomo.yaml"
            ),
            (
                homeDirectory.appendingPathComponent(".config/mihomo/config.yaml"),
                ".config/mihomo/config.yaml"
            )
        ]

        for entry in yamlPaths {
            for candidate in parseYAMLConfig(at: entry.url, source: entry.label) {
                appendUnique(candidate)
            }
        }

        // 3. Default HTTP fallback.
        appendUnique(
            DiscoveredCandidate(
                endpoint: .http(baseURL: Self.defaultFallbackURL, secret: nil),
                source: "default-fallback"
            )
        )

        return candidates
    }

    public func discoverActive(override: ControllerOverride? = nil) async throws -> DiscoveredCandidate {
        if let override, override.mode != .auto {
            guard let overrideEndpoint = override.resolvedEndpoint() else {
                let detail: String
                switch override.mode {
                case .http:
                    let raw = override.httpURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    detail = raw.isEmpty ? "地址不能为空" : "无法解析「\(raw)」，请输入如 http://127.0.0.1:9090 或 :9090"
                case .unixSocket:
                    detail = "Socket 路径不能为空"
                case .auto:
                    detail = "未知模式"
                }
                throw MihomoDiscoveryError.invalidManualOverride(mode: override.mode, detail: detail)
            }
            return DiscoveredCandidate(endpoint: overrideEndpoint, source: "manual-override")
        }

        let candidates = discoverCandidates()
        for candidate in candidates {
            if await verifyEndpoint(candidate.endpoint) {
                return candidate
            }
        }

        return candidates.first ?? DiscoveredCandidate(
            endpoint: .http(baseURL: Self.defaultFallbackURL, secret: nil),
            source: "default-fallback"
        )
    }

    private func discoverUnixSockets() -> [DiscoveredCandidate] {
        let fm = FileManager.default
        let singletonPIDs = readSingletonPIDs()
        let uidPrefixList = ["mihomo-party-\(currentUID)-", "clash-party-\(currentUID)-"]
        let exactMatches = Set(
            singletonPIDs.flatMap { pid in
                ["mihomo-party-\(currentUID)-\(pid).sock", "clash-party-\(currentUID)-\(pid).sock"]
            }
        )

        struct RankedSocket {
            let candidate: DiscoveredCandidate
            let rank: Int
            let modifiedAt: Date
            let fileName: String
        }

        var ranked: [RankedSocket] = []

        if let items = try? fm.contentsOfDirectory(
            at: tmpDirectory,
            includingPropertiesForKeys: [.fileResourceTypeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in items {
                let name = item.lastPathComponent
                let lowerName = name.lowercased()
                guard lowerName.hasSuffix(".sock"),
                      lowerName.hasPrefix("mihomo-party") || lowerName.hasPrefix("clash-party"),
                      !lowerName.contains("helper") else {
                    continue
                }
                guard isUnixSocketFile(at: item) else { continue }

                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey])
                let modifiedAt = values?.contentModificationDate ?? .distantPast

                let rank: Int
                let source: String
                if exactMatches.contains(name) {
                    rank = 0
                    source = "unix-socket-singleton-pid"
                } else if uidPrefixList.contains(where: { name.hasPrefix($0) }) {
                    rank = 1
                    source = "unix-socket-uid"
                } else {
                    rank = 2
                    source = "unix-socket-scan"
                }

                ranked.append(
                    RankedSocket(
                        candidate: DiscoveredCandidate(
                            endpoint: .unixSocket(path: item.path, secret: nil),
                            source: source
                        ),
                        rank: rank,
                        modifiedAt: modifiedAt,
                        fileName: name
                    )
                )
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            if lhs.modifiedAt != rhs.modifiedAt {
                return lhs.modifiedAt > rhs.modifiedAt
            }
            return lhs.fileName < rhs.fileName
        }

        var results = ranked.map(\.candidate)

        let vergeSocket = tmpDirectory.appendingPathComponent("verge/verge-mihomo.sock")
        if isUnixSocketFile(at: vergeSocket) {
            results.append(
                DiscoveredCandidate(
                    endpoint: .unixSocket(path: vergeSocket.path, secret: nil),
                    source: "unix-socket-verge"
                )
            )
        }

        return results
    }

    private func readSingletonPIDs() -> [String] {
        let fm = FileManager.default
        let lockPaths = [
            appSupportDirectory.appendingPathComponent("mihomo-party/SingletonLock"),
            appSupportDirectory.appendingPathComponent("clash-party/SingletonLock")
        ]
        var pids: [String] = []
        for lockURL in lockPaths {
            guard let target = try? fm.destinationOfSymbolicLink(atPath: lockURL.path) else {
                continue
            }
            if let lastHyphen = target.lastIndex(of: "-") {
                let candidate = String(target[target.index(after: lastHyphen)...])
                if !candidate.isEmpty && candidate.allSatisfy(\.isNumber) {
                    pids.append(candidate)
                }
            }
        }
        return pids
    }

    private func isUnixSocketFile(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFSOCK
    }

    private func parseYAMLConfig(at url: URL, source: String) -> [DiscoveredCandidate] {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }

        var controllerUnix: String?
        var controllerHTTP: String?
        var secret: String?

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            // Only parse top-level keys (no leading indentation).
            guard let firstChar = line.first, firstChar != " ", firstChar != "\t", firstChar != "#" else {
                continue
            }
            guard let colonIndex = line.firstIndex(of: ":") else {
                continue
            }
            let key = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = String(line[line.index(after: colonIndex)...])
            let value = stripYAMLValue(rawValue)
            guard let value, !value.isEmpty else { continue }

            switch key {
            case "external-controller-unix":
                controllerUnix = value
            case "external-controller":
                controllerHTTP = value
            case "secret":
                secret = value
            default:
                continue
            }
        }

        var results: [DiscoveredCandidate] = []

        if let controllerUnix {
            results.append(
                DiscoveredCandidate(
                    endpoint: .unixSocket(path: controllerUnix, secret: secret),
                    source: source
                )
            )
        }

        if let controllerHTTP, let httpURL = Self.normalizeControllerURL(controllerHTTP) {
            results.append(
                DiscoveredCandidate(
                    endpoint: .http(baseURL: httpURL, secret: secret),
                    source: source
                )
            )
        }

        return results
    }

    private func stripYAMLValue(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'") {
            let quote = trimmed.removeFirst()
            if let endQuote = trimmed.firstIndex(of: quote) {
                let inside = String(trimmed[..<endQuote])
                return inside.isEmpty ? nil : inside
            }
            return trimmed.isEmpty ? nil : trimmed
        }

        if let hashIndex = trimmed.firstIndex(of: "#") {
            trimmed = String(trimmed[..<hashIndex]).trimmingCharacters(in: .whitespaces)
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func normalizeControllerURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }

        let lower = trimmed.lowercased()
        let normalized: String
        if trimmed.contains("://") {
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
                return nil
            }
            normalized = trimmed
        } else if trimmed.hasPrefix(":") {
            let portStr = trimmed.dropFirst()
            guard let port = Int(portStr), (1...65535).contains(port) else {
                return nil
            }
            normalized = "http://127.0.0.1:\(port)"
        } else if trimmed.hasPrefix("0.0.0.0:") {
            let portStr = trimmed.dropFirst("0.0.0.0:".count)
            guard let port = Int(portStr), (1...65535).contains(port) else {
                return nil
            }
            normalized = "http://127.0.0.1:\(port)"
        } else {
            normalized = "http://\(trimmed)"
        }

        guard var components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        if host == "0.0.0.0" {
            components.host = "127.0.0.1"
        }

        return components.url
    }
}
