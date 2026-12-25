import Darwin
import Foundation

public enum MihomoClientError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL(String)
    case connectionFailed(String)
    case timeout
    case httpError(statusCode: Int, message: String?)
    case decodingError(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let value):
            return "Invalid URL: \(value)"
        case .connectionFailed(let reason):
            return "Connection failed: \(reason)"
        case .timeout:
            return "Request timed out"
        case .httpError(let statusCode, let message):
            if let message, !message.isEmpty {
                return "HTTP \(statusCode): \(message)"
            }
            return "HTTP \(statusCode)"
        case .decodingError(let detail):
            return "Failed to decode Mihomo response: \(detail)"
        case .invalidResponse(let detail):
            return "Invalid Mihomo response: \(detail)"
        }
    }
}

public protocol MihomoAPI: Sendable {
    func fetchVersion() async throws -> MihomoVersion
    func fetchProxies() async throws -> ProxiesSnapshot
    func testDelay(proxyName: String, url: String, timeoutMs: Int) async throws -> Int
    func selectProxy(group: String, proxyName: String) async throws
}

public struct HTTPRequestData: Equatable, Sendable {
    public let method: String
    public let pathAndQuery: String
    public let headers: [String: String]
    public let body: Data?
    public let timeoutSeconds: TimeInterval

    public init(
        method: String,
        pathAndQuery: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutSeconds: TimeInterval = 10
    ) {
        self.method = method
        self.pathAndQuery = pathAndQuery
        self.headers = headers
        self.body = body
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct HTTPResponseData: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequestData) async throws -> HTTPResponseData
}

public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    public let baseURL: URL
    public let secret: String?
    private let session: URLSession
    private let ownsSession: Bool

    public init(baseURL: URL, secret: String? = nil, session: URLSession? = nil) {
        self.baseURL = baseURL
        let trimmed = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secret = (trimmed?.isEmpty == false) ? trimmed : nil
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 15
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.urlCache = nil
            self.session = URLSession(configuration: configuration)
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    public func send(_ request: HTTPRequestData) async throws -> HTTPResponseData {
        var baseString = baseURL.absoluteString
        while baseString.hasSuffix("/") {
            baseString.removeLast()
        }
        let pathPart = request.pathAndQuery.hasPrefix("/") ? request.pathAndQuery : "/\(request.pathAndQuery)"
        guard let url = URL(string: baseString + pathPart) else {
            throw MihomoClientError.invalidURL(baseString + pathPart)
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = max(0.5, request.timeoutSeconds)
        urlRequest.httpBody = request.body
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if let secret {
            urlRequest.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw MihomoClientError.invalidResponse("Non-HTTP response received")
            }
            var headers: [String: String] = [:]
            for (key, value) in httpResponse.allHeaderFields {
                if let k = key as? String, let v = value as? String {
                    headers[k.lowercased()] = v
                }
            }
            return HTTPResponseData(statusCode: httpResponse.statusCode, headers: headers, body: data)
        } catch let error as MihomoClientError {
            throw error
        } catch let urlError as URLError {
            if urlError.code == .timedOut {
                throw MihomoClientError.timeout
            }
            throw MihomoClientError.connectionFailed(urlError.localizedDescription)
        } catch {
            throw MihomoClientError.connectionFailed(error.localizedDescription)
        }
    }
}

public final class UnixSocketHTTPTransport: HTTPTransport, Sendable {
    public let socketPath: String
    public let secret: String?
    private static let queue = DispatchQueue(
        label: "com.clashpulse.unix-socket",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let crlf = Data([0x0D, 0x0A])

    public init(socketPath: String, secret: String? = nil) {
        self.socketPath = socketPath
        let trimmed = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secret = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    public func send(_ request: HTTPRequestData) async throws -> HTTPResponseData {
        let socketPath = self.socketPath
        let secret = self.secret
        return try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                autoreleasepool {
                    do {
                        let response = try Self.performRequest(
                            socketPath: socketPath,
                            secret: secret,
                            request: request
                        )
                        continuation.resume(returning: response)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private static func performRequest(
        socketPath: String,
        secret: String?,
        request: HTTPRequestData
    ) throws -> HTTPResponseData {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MihomoClientError.connectionFailed("socket() failed: \(posixErrorString(errno))")
        }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let existingFlags = fcntl(fd, F_GETFL, 0)
        if existingFlags >= 0 {
            _ = fcntl(fd, F_SETFL, existingFlags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathUTF8 = Array(socketPath.utf8)
        let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathUTF8.count < sunPathCapacity else {
            throw MihomoClientError.invalidURL("Unix socket path too long: \(socketPath)")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { pointer in
            let raw = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
            raw.initialize(repeating: 0, count: sunPathCapacity)
            pathUTF8.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    raw.initialize(from: base, count: buffer.count)
                }
            }
        }

        let deadline = CFAbsoluteTimeGetCurrent() + max(0.5, request.timeoutSeconds)

        let connectResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddrPtr in
                Darwin.connect(fd, sockAddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        if connectResult < 0 {
            if errno == EINPROGRESS {
                try waitForSocket(fd: fd, events: Int16(POLLOUT), deadline: deadline)
                var soError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else {
                    throw MihomoClientError.connectionFailed("getsockopt() failed: \(posixErrorString(errno))")
                }
                if soError != 0 {
                    throw MihomoClientError.connectionFailed("connect() failed: \(posixErrorString(soError))")
                }
            } else {
                throw MihomoClientError.connectionFailed("connect() failed: \(posixErrorString(errno))")
            }
        }

        let wireRequest = buildHTTPRequest(request: request, secret: secret)
        try writeAll(fd: fd, data: wireRequest, deadline: deadline)
        let rawResponse = try readAll(fd: fd, deadline: deadline)
        return try parseHTTPResponse(rawResponse)
    }

    private static func buildHTTPRequest(request: HTTPRequestData, secret: String?) -> Data {
        let pathPart = request.pathAndQuery.hasPrefix("/") ? request.pathAndQuery : "/\(request.pathAndQuery)"
        var headerLines: [String] = [
            "\(request.method) \(pathPart) HTTP/1.1",
            "Host: localhost",
            "Connection: close",
            "Accept: application/json"
        ]

        var hasAuth = false
        var hasContentLength = false
        for (key, value) in request.headers {
            let lower = key.lowercased()
            if lower == "host" || lower == "connection" || lower == "accept" {
                continue
            }
            if lower == "authorization" {
                hasAuth = true
            }
            if lower == "content-length" {
                hasContentLength = true
            }
            headerLines.append("\(key): \(value)")
        }
        if !hasAuth, let secret {
            headerLines.append("Authorization: Bearer \(secret)")
        }
        if let body = request.body, !body.isEmpty, !hasContentLength {
            headerLines.append("Content-Length: \(body.count)")
        }

        var data = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body = request.body, !body.isEmpty {
            data.append(body)
        }
        return data
    }

    private static func waitForSocket(fd: Int32, events: Int16, deadline: CFAbsoluteTime) throws {
        while true {
            let remaining = deadline - CFAbsoluteTimeGetCurrent()
            if remaining <= 0 {
                throw MihomoClientError.timeout
            }
            let timeoutMs = Int32(min(Double(Int32.max), max(1.0, (remaining * 1000.0).rounded(.up))))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&pfd, 1, timeoutMs)
            if result > 0 {
                return
            } else if result == 0 {
                throw MihomoClientError.timeout
            } else if errno == EINTR {
                continue
            } else {
                throw MihomoClientError.connectionFailed("poll() failed: \(posixErrorString(errno))")
            }
        }
    }

    private static func writeAll(fd: Int32, data: Data, deadline: CFAbsoluteTime) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuffer.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), rawBuffer.count - totalSent, 0)
                if sent > 0 {
                    totalSent += sent
                } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    try waitForSocket(fd: fd, events: Int16(POLLOUT), deadline: deadline)
                } else if sent < 0 && errno == EINTR {
                    continue
                } else {
                    throw MihomoClientError.connectionFailed("send() failed: \(posixErrorString(errno))")
                }
            }
        }
    }

    private static func readAll(fd: Int32, deadline: CFAbsoluteTime) throws -> Data {
        var accumulated = Data()
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { buffer in
            guard let baseAddress = buffer.baseAddress else {
                return accumulated
            }
            while true {
                let bytesRead = Darwin.recv(fd, baseAddress, buffer.count, 0)
                if bytesRead > 0 {
                    accumulated.append(baseAddress, count: bytesRead)
                } else if bytesRead == 0 {
                    return accumulated
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    try waitForSocket(fd: fd, events: Int16(POLLIN), deadline: deadline)
                } else if errno == EINTR {
                    continue
                } else {
                    throw MihomoClientError.connectionFailed("recv() failed: \(posixErrorString(errno))")
                }
            }
        }
    }

    private static func posixErrorString(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    internal static func parseHTTPResponse(_ rawData: Data) throws -> HTTPResponseData {
        guard let headerEndRange = rawData.range(of: headerTerminator) else {
            throw MihomoClientError.invalidResponse("Missing HTTP header terminator")
        }

        let headerSlice = rawData[rawData.startIndex..<headerEndRange.lowerBound]
        guard let headerString = String(data: headerSlice, encoding: .utf8) ?? String(data: headerSlice, encoding: .isoLatin1) else {
            throw MihomoClientError.invalidResponse("Unable to decode HTTP headers")
        }

        let lines = headerString.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            throw MihomoClientError.invalidResponse("Empty HTTP status line")
        }

        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw MihomoClientError.invalidResponse("Malformed HTTP status line: \(statusLine)")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let bodySlice = rawData[headerEndRange.upperBound..<rawData.endIndex]
        if statusCode == 204 || statusCode == 304 {
            return HTTPResponseData(statusCode: statusCode, headers: headers, body: Data())
        }

        if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
           transferEncoding.contains("chunked") {
            let decoded = try decodeChunkedBody(bodySlice)
            return HTTPResponseData(statusCode: statusCode, headers: headers, body: decoded)
        }

        if let contentLengthStr = headers["content-length"], let contentLength = Int(contentLengthStr), contentLength >= 0 {
            if bodySlice.count < contentLength {
                throw MihomoClientError.invalidResponse(
                    "Truncated HTTP body: expected \(contentLength) bytes, got \(bodySlice.count)"
                )
            }
            return HTTPResponseData(
                statusCode: statusCode,
                headers: headers,
                body: Data(bodySlice.prefix(contentLength))
            )
        }

        return HTTPResponseData(statusCode: statusCode, headers: headers, body: Data(bodySlice))
    }

    private static func decodeChunkedBody(_ data: Data) throws -> Data {
        var result = Data()
        result.reserveCapacity(data.count)
        var cursor = data.startIndex

        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, options: [], in: cursor..<data.endIndex) else {
                throw MihomoClientError.invalidResponse("Malformed chunked response: missing chunk size CRLF")
            }
            let sizeLineData = data[cursor..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                throw MihomoClientError.invalidResponse("Malformed chunked response: invalid chunk size encoding")
            }
            let sizeToken = (sizeLine
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map(String.init) ?? "")
                .trimmingCharacters(in: .whitespaces)
            guard !sizeToken.isEmpty, let chunkSize = Int(sizeToken, radix: 16), chunkSize >= 0 else {
                throw MihomoClientError.invalidResponse("Malformed chunked response: invalid hex size '\(sizeToken)'")
            }

            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                return result
            }

            guard let chunkEnd = data.index(cursor, offsetBy: chunkSize, limitedBy: data.endIndex) else {
                throw MihomoClientError.invalidResponse("Malformed chunked response: truncated chunk payload")
            }
            result.append(data[cursor..<chunkEnd])
            cursor = chunkEnd

            if let trailingEnd = data.index(cursor, offsetBy: 2, limitedBy: data.endIndex),
               data[cursor..<trailingEnd] == crlf {
                cursor = trailingEnd
            }
        }

        throw MihomoClientError.invalidResponse("Malformed chunked response: missing terminating zero chunk")
    }
}

public final class MihomoClient: MihomoAPI, Sendable {
    private let transport: any HTTPTransport
    private let decoder = JSONDecoder()

    public init(endpoint: ControllerEndpoint) {
        switch endpoint {
        case .unixSocket(let path, let secret):
            self.transport = UnixSocketHTTPTransport(socketPath: path, secret: secret)
        case .http(let baseURL, let secret):
            self.transport = URLSessionHTTPTransport(baseURL: baseURL, secret: secret)
        }
    }

    public init(transport: any HTTPTransport) {
        self.transport = transport
    }

    public func fetchVersion() async throws -> MihomoVersion {
        let response = try await transport.send(
            HTTPRequestData(method: "GET", pathAndQuery: "/version", timeoutSeconds: 5)
        )
        try ensureSuccess(response)
        do {
            return try decoder.decode(MihomoVersion.self, from: response.body)
        } catch {
            throw MihomoClientError.decodingError(error.localizedDescription)
        }
    }

    public func fetchProxies() async throws -> ProxiesSnapshot {
        let response = try await transport.send(
            HTTPRequestData(method: "GET", pathAndQuery: "/proxies", timeoutSeconds: 10)
        )
        try ensureSuccess(response)
        do {
            let envelope = try decoder.decode(RawProxiesEnvelope.self, from: response.body)
            var nodes: [String: ProxyNode] = [:]
            var groups: [String: ProxyGroup] = [:]

            for (key, entry) in envelope.proxies {
                let resolvedName = entry.name ?? key
                let resolvedType = entry.type ?? "Unknown"
                if entry.all != nil || ProxiesSnapshot.groupTypes.contains(resolvedType) {
                    groups[resolvedName] = ProxyGroup(
                        name: resolvedName,
                        type: resolvedType,
                        now: entry.now,
                        all: entry.all ?? [],
                        hidden: entry.hidden ?? false,
                        icon: entry.icon
                    )
                } else {
                    nodes[resolvedName] = ProxyNode(
                        name: resolvedName,
                        type: resolvedType,
                        udp: entry.udp ?? false,
                        alive: entry.alive ?? false,
                        history: entry.history ?? []
                    )
                }
            }

            return ProxiesSnapshot(nodes: nodes, groups: groups)
        } catch {
            throw MihomoClientError.decodingError(error.localizedDescription)
        }
    }

    public func testDelay(proxyName: String, url: String, timeoutMs: Int) async throws -> Int {
        let clampedTimeout = max(100, timeoutMs)
        let encodedProxy = Self.encodePathSegment(proxyName)
        let encodedURL = Self.encodeQueryValue(url)
        let pathAndQuery = "/proxies/\(encodedProxy)/delay?url=\(encodedURL)&timeout=\(clampedTimeout)"
        let transportTimeout = TimeInterval(clampedTimeout) / 1000.0 + 2.0

        let response = try await transport.send(
            HTTPRequestData(method: "GET", pathAndQuery: pathAndQuery, timeoutSeconds: transportTimeout)
        )
        try ensureSuccess(response)

        do {
            let payload = try decoder.decode(DelayResponse.self, from: response.body)
            guard payload.delay > 0 else {
                throw MihomoClientError.invalidResponse("Non-positive delay value: \(payload.delay)")
            }
            return payload.delay
        } catch let error as MihomoClientError {
            throw error
        } catch {
            throw MihomoClientError.decodingError(error.localizedDescription)
        }
    }

    public func selectProxy(group: String, proxyName: String) async throws {
        let encodedGroup = Self.encodePathSegment(group)
        let bodyData = try JSONEncoder().encode(SelectProxyBody(name: proxyName))
        let response = try await transport.send(
            HTTPRequestData(
                method: "PUT",
                pathAndQuery: "/proxies/\(encodedGroup)",
                headers: ["Content-Type": "application/json"],
                body: bodyData,
                timeoutSeconds: 5
            )
        )
        try ensureSuccess(response)
    }

    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public static func encodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? value
    }

    public static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? value
    }

    private func ensureSuccess(_ response: HTTPResponseData) throws {
        guard (200...299).contains(response.statusCode) else {
            let errorMessage = (try? decoder.decode(MihomoErrorPayload.self, from: response.body))?.message
            throw MihomoClientError.httpError(statusCode: response.statusCode, message: errorMessage)
        }
    }
}

private struct RawProxiesEnvelope: Decodable {
    let proxies: [String: RawProxyEntry]
}

private struct RawProxyEntry: Decodable {
    let name: String?
    let type: String?
    let now: String?
    let all: [String]?
    let hidden: Bool?
    let icon: String?
    let udp: Bool?
    let alive: Bool?
    let history: [ProxyDelayHistoryEntry]?
}

private struct DelayResponse: Decodable {
    let delay: Int
}

private struct SelectProxyBody: Encodable {
    let name: String
}

private struct MihomoErrorPayload: Decodable {
    let message: String?
}
