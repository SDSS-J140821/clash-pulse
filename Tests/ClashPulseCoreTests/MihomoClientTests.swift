import Darwin
import Foundation
import XCTest
@testable import ClashPulseCore

private actor MockHTTPTransport: HTTPTransport {
    private var handler: @Sendable (HTTPRequestData) async throws -> HTTPResponseData
    private(set) var recordedRequests: [HTTPRequestData] = []

    init(handler: @escaping @Sendable (HTTPRequestData) async throws -> HTTPResponseData) {
        self.handler = handler
    }

    func send(_ request: HTTPRequestData) async throws -> HTTPResponseData {
        recordedRequests.append(request)
        return try await handler(request)
    }

    func lastRequest() -> HTTPRequestData? {
        recordedRequests.last
    }
}

final class MihomoClientTests: XCTestCase {
    func testFetchVersionDecodesSuccessfully() async throws {
        let transport = MockHTTPTransport { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.pathAndQuery, "/version")
            return HTTPResponseData(
                statusCode: 200,
                body: Data(#"{"meta":true,"version":"v1.19.27"}"#.utf8)
            )
        }
        let client = MihomoClient(transport: transport)
        let version = try await client.fetchVersion()

        XCTAssertEqual(version.version, "v1.19.27")
        XCTAssertEqual(version.meta, true)
        XCTAssertNil(version.premium)
    }

    func testFetchProxiesPartitionsGroupsNodesAndBuiltins() async throws {
        let payload = """
        {
          "proxies": {
            "PROXY": {
              "name": "PROXY",
              "type": "Selector",
              "now": "🇭🇰 香港Z03 | IEPL",
              "all": ["🇭🇰 香港Z03 | IEPL", "AUTO", "DIRECT", "PASS-RULE"],
              "hidden": false
            },
            "AUTO": {
              "name": "AUTO",
              "type": "URLTest",
              "now": "🇭🇰 香港Z03 | IEPL",
              "all": ["🇭🇰 香港Z03 | IEPL"],
              "hidden": true
            },
            "🇭🇰 香港Z03 | IEPL": {
              "name": "🇭🇰 香港Z03 | IEPL",
              "type": "Shadowsocks",
              "udp": true,
              "alive": true,
              "history": [{"time": "2026-12-24T08:48:57+08:00", "delay": 68}]
            },
            "DIRECT": {
              "name": "DIRECT",
              "type": "Direct",
              "udp": true,
              "alive": true,
              "history": []
            },
            "PASS-RULE": {
              "name": "PASS-RULE",
              "type": "PassRule",
              "udp": true,
              "alive": true,
              "history": []
            }
          }
        }
        """
        let transport = MockHTTPTransport { _ in
            HTTPResponseData(statusCode: 200, body: Data(payload.utf8))
        }
        let client = MihomoClient(transport: transport)
        let snapshot = try await client.fetchProxies()

        XCTAssertEqual(snapshot.selectorGroups.map(\.name), ["PROXY"])
        XCTAssertEqual(snapshot.groups.count, 2)
        XCTAssertEqual(snapshot.nodes["🇭🇰 香港Z03 | IEPL"]?.latestMihomoDelayMs, 68)
        XCTAssertEqual(
            snapshot.probeableMembers(inGroup: "PROXY"),
            ["🇭🇰 香港Z03 | IEPL", "AUTO"]
        )
        XCTAssertEqual(
            snapshot.probeableMembers(inGroup: "PROXY", includeSubGroups: false),
            ["🇭🇰 香港Z03 | IEPL"]
        )
    }

    func testTestDelayEncodesSpecialCharactersAndValidatesResponse() async throws {
        let proxyName = "🇭🇰 香港Z03 | IEPL"
        let targetURL = "https://api.openai.com/v1/models?foo=bar&x=1"

        let transport = MockHTTPTransport { _ in
            HTTPResponseData(statusCode: 200, body: Data(#"{"delay":142}"#.utf8))
        }
        let client = MihomoClient(transport: transport)
        let delay = try await client.testDelay(proxyName: proxyName, url: targetURL, timeoutMs: 3000)
        XCTAssertEqual(delay, 142)

        let req = await transport.lastRequest()
        XCTAssertEqual(req?.method, "GET")
        let expectedProxy = MihomoClient.encodePathSegment(proxyName)
        let expectedURL = MihomoClient.encodeQueryValue(targetURL)
        XCTAssertEqual(
            req?.pathAndQuery,
            "/proxies/\(expectedProxy)/delay?url=\(expectedURL)&timeout=3000"
        )
        XCTAssertFalse(expectedProxy.contains("|"))
        XCTAssertFalse(expectedProxy.contains(" "))
        XCTAssertFalse(expectedURL.contains("&"))
        XCTAssertFalse(expectedURL.contains("?"))
        XCTAssertEqual(req?.timeoutSeconds, 5.0)
    }

    func testTestDelayHandlesErrorsAndNonPositiveDelay() async {
        let errTransport = MockHTTPTransport { _ in
            HTTPResponseData(statusCode: 504, body: Data(#"{"message":"An error occurred in the delay test"}"#.utf8))
        }
        let errClient = MihomoClient(transport: errTransport)
        do {
            _ = try await errClient.testDelay(proxyName: "JP-01", url: "https://api.github.com", timeoutMs: 2000)
            XCTFail("Expected httpError")
        } catch let error as MihomoClientError {
            XCTAssertEqual(error, .httpError(statusCode: 504, message: "An error occurred in the delay test"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let zeroTransport = MockHTTPTransport { _ in
            HTTPResponseData(statusCode: 200, body: Data(#"{"delay":0}"#.utf8))
        }
        let zeroClient = MihomoClient(transport: zeroTransport)
        do {
            _ = try await zeroClient.testDelay(proxyName: "JP-01", url: "https://api.github.com", timeoutMs: 2000)
            XCTFail("Expected invalidResponse for zero delay")
        } catch let error as MihomoClientError {
            XCTAssertEqual(error, .invalidResponse("Non-positive delay value: 0"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let notFoundTransport = MockHTTPTransport { _ in
            HTTPResponseData(statusCode: 404, body: Data(#"{"message":"Resource not found"}"#.utf8))
        }
        let notFoundClient = MihomoClient(transport: notFoundTransport)
        do {
            _ = try await notFoundClient.testDelay(proxyName: "MISSING", url: "https://api.github.com", timeoutMs: 2000)
            XCTFail("Expected 404 error")
        } catch let error as MihomoClientError {
            XCTAssertEqual(error, .httpError(statusCode: 404, message: "Resource not found"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSelectProxySendsPUTWithJSONBodyAndAccepts204() async throws {
        let transport = MockHTTPTransport { _ in
            HTTPResponseData(statusCode: 204, body: Data())
        }
        let client = MihomoClient(transport: transport)
        try await client.selectProxy(group: "AIGC", proxyName: "🇸🇬 SG-01")

        let req = await transport.lastRequest()
        XCTAssertEqual(req?.method, "PUT")
        XCTAssertEqual(req?.pathAndQuery, "/proxies/AIGC")
        XCTAssertEqual(req?.headers["Content-Type"], "application/json")
        let bodyDict = try JSONSerialization.jsonObject(with: try XCTUnwrap(req?.body)) as? [String: String]
        XCTAssertEqual(bodyDict?["name"], "🇸🇬 SG-01")
    }

    func testParseHTTPResponseContentLengthChunkedAnd204() throws {
        let contentLengthRaw = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"delay\":123}"
        let parsedCL = try UnixSocketHTTPTransport.parseHTTPResponse(Data(contentLengthRaw.utf8))
        XCTAssertEqual(parsedCL.statusCode, 200)
        XCTAssertEqual(parsedCL.headers["content-type"], "application/json")
        XCTAssertEqual(String(data: parsedCL.body, encoding: .utf8), #"{"delay":123}"#)

        let chunkedRaw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n8\r\n{\"meta\":\r\n5\r\ntrue}\r\n0\r\n\r\n"
        let parsedChunked = try UnixSocketHTTPTransport.parseHTTPResponse(Data(chunkedRaw.utf8))
        XCTAssertEqual(parsedChunked.statusCode, 200)
        XCTAssertEqual(String(data: parsedChunked.body, encoding: .utf8), #"{"meta":true}"#)

        let noContentRaw = "HTTP/1.1 204 No Content\r\nDate: Thu, 24 Dec 2026 06:00:00 GMT\r\n\r\n"
        let parsed204 = try UnixSocketHTTPTransport.parseHTTPResponse(Data(noContentRaw.utf8))
        XCTAssertEqual(parsed204.statusCode, 204)
        XCTAssertTrue(parsed204.body.isEmpty)
    }

    func testURLSessionTransportAddsBearerAuthorizationHeader() async throws {
        final class CapturingURLProtocol: URLProtocol {
            static var lastAuthHeader: String?

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                Self.lastAuthHeader = request.value(forHTTPHeaderField: "Authorization")
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"version":"v1.19.0"}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingURLProtocol.self]
        let session = URLSession(configuration: config)
        let transport = URLSessionHTTPTransport(
            baseURL: URL(string: "http://127.0.0.1:9090")!,
            secret: "test-token",
            session: session
        )
        let client = MihomoClient(transport: transport)
        let version = try await client.fetchVersion()
        XCTAssertEqual(version.version, "v1.19.0")
        XCTAssertEqual(CapturingURLProtocol.lastAuthHeader, "Bearer test-token")
    }

    func testUnixSocketLoopbackServerRoundTripAndAuthHeader() async throws {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let socketPath = "/tmp/cp-test-\(shortID).sock"
        unlink(socketPath)
        defer { unlink(socketPath) }

        let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathUTF8 = Array(socketPath.utf8)
        let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            raw.initialize(repeating: 0, count: sunPathCapacity)
            pathUTF8.withUnsafeBufferPointer { buf in
                raw.initialize(from: buf.baseAddress!, count: buf.count)
            }
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(listen(serverFD, 1), 0)

        let capturedRequest = LockedBox<String>("")
        let serverDone = expectation(description: "unix server handled request")
        DispatchQueue.global(qos: .userInitiated).async {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD >= 0 {
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                if n > 0 {
                    capturedRequest.set(String(decoding: buf[0..<n], as: UTF8.self))
                }
                let json = #"{"meta":true,"version":"v1.19.loopback"}"#
                let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\n\r\n\(json)"
                response.withCString { cstr in
                    _ = Darwin.send(clientFD, cstr, strlen(cstr), 0)
                }
                close(clientFD)
            }
            serverDone.fulfill()
        }

        let client = MihomoClient(endpoint: .unixSocket(path: socketPath, secret: "sock-secret"))
        let version = try await client.fetchVersion()
        await fulfillment(of: [serverDone], timeout: 3.0)

        XCTAssertEqual(version.version, "v1.19.loopback")
        XCTAssertTrue(capturedRequest.get().contains("Authorization: Bearer sock-secret"))
        XCTAssertTrue(capturedRequest.get().contains("GET /version HTTP/1.1"))
    }

    func testMihomoDiscoveryExcludesHelperPrioritizesSingletonAndRedactsSecret() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/cp-d-\(UUID().uuidString.prefix(8))")
        let tmpDir = root.appendingPathComponent("tmp", isDirectory: true)
        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let partyDir = appSupport.appendingPathComponent("mihomo-party", isDirectory: true)
        let workDir = partyDir.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func makeSocket(at path: String) -> Int32 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
                raw.initialize(repeating: 0, count: sunPathCapacity)
                bytes.withUnsafeBufferPointer { buf in
                    raw.initialize(from: buf.baseAddress!, count: buf.count)
                }
            }
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            return fd
        }

        let helperSock = tmpDir.appendingPathComponent("mihomo-party-helper.sock").path
        let otherSock = tmpDir.appendingPathComponent("mihomo-party-501-11111.sock").path
        let activeSock = tmpDir.appendingPathComponent("mihomo-party-501-22222.sock").path

        let fd1 = makeSocket(at: helperSock)
        let fd2 = makeSocket(at: otherSock)
        let fd3 = makeSocket(at: activeSock)
        defer {
            close(fd1)
            close(fd2)
            close(fd3)
        }

        let lockURL = partyDir.appendingPathComponent("SingletonLock")
        try fm.createSymbolicLink(atPath: lockURL.path, withDestinationPath: "MacBook-Pro.local-22222")

        let yamlContent = """
        mixed-port: 7890
        external-controller: ":9097"
        secret: "super-secret-value"
        """
        try yamlContent.write(to: workDir.appendingPathComponent("config.yaml"), atomically: true, encoding: .utf8)

        let discovery = MihomoDiscovery(
            tmpDirectory: tmpDir,
            appSupportDirectory: appSupport,
            homeDirectory: root,
            currentUID: 501,
            verifyEndpoint: { _ in false }
        )

        let candidates = discovery.discoverCandidates()
        XCTAssertFalse(candidates.contains { candidate in
            if case .unixSocket(let path, _) = candidate.endpoint {
                return path.contains("helper")
            }
            return false
        })

        XCTAssertEqual(candidates.first?.endpoint, .unixSocket(path: activeSock, secret: nil))
        XCTAssertEqual(candidates.first?.source, "unix-socket-singleton-pid")

        let httpCandidate = candidates.first { candidate in
            if case .http(let url, let secret) = candidate.endpoint {
                return url.absoluteString == "http://127.0.0.1:9097" && secret == "super-secret-value"
            }
            return false
        }
        XCTAssertNotNil(httpCandidate)
        let desc = try XCTUnwrap(httpCandidate?.endpoint.displayDescription)
        XCTAssertFalse(desc.contains("super-secret-value"))
        XCTAssertTrue(desc.contains("(auth)"))

        let override = ControllerOverride(mode: .http, httpURL: "127.0.0.1:9999", secret: "override-sec")
        let overridden = try await discovery.discoverActive(override: override)
        XCTAssertEqual(overridden.source, "manual-override")
        XCTAssertEqual(overridden.endpoint.displayDescription, "http://127.0.0.1:9999 (auth)")
    }

    func testControllerOverrideShorthandAndInvalidManualOverrideThrows() async throws {
        let portOnly = ControllerOverride(mode: .http, httpURL: ":9090", secret: nil)
        XCTAssertEqual(
            portOnly.resolvedEndpoint(),
            .http(baseURL: URL(string: "http://127.0.0.1:9090")!, secret: nil)
        )

        let anyInterface = ControllerOverride(mode: .http, httpURL: "0.0.0.0:9097", secret: "tok")
        XCTAssertEqual(
            anyInterface.resolvedEndpoint(),
            .http(baseURL: URL(string: "http://127.0.0.1:9097")!, secret: "tok")
        )

        let invalidHTTPValues = ["", "   ", "http://", ":abc", "ftp://127.0.0.1:9090", "http://127.0.0.1:9090 extra"]
        for raw in invalidHTTPValues {
            let bad = ControllerOverride(mode: .http, httpURL: raw)
            XCTAssertNil(bad.resolvedEndpoint(), "Expected nil for invalid HTTP override '\(raw)'")
        }

        let badSocket = ControllerOverride(mode: .unixSocket, unixSocketPath: "   ")
        XCTAssertNil(badSocket.resolvedEndpoint())

        // Even when auto-discovery succeeds, invalid manual override must throw and never fall back.
        let discovery = MihomoDiscovery(
            tmpDirectory: URL(fileURLWithPath: "/nonexistent-tmp"),
            appSupportDirectory: URL(fileURLWithPath: "/nonexistent-app-support"),
            homeDirectory: URL(fileURLWithPath: "/nonexistent-home"),
            verifyEndpoint: { _ in true }
        )

        do {
            _ = try await discovery.discoverActive(override: ControllerOverride(mode: .http, httpURL: ":abc"))
            XCTFail("Expected MihomoDiscoveryError.invalidManualOverride for invalid HTTP override")
        } catch let error as MihomoDiscoveryError {
            guard case .invalidManualOverride(mode: .http, _) = error else {
                return XCTFail("Unexpected error case: \(error)")
            }
        }

        do {
            _ = try await discovery.discoverActive(override: badSocket)
            XCTFail("Expected MihomoDiscoveryError.invalidManualOverride for blank unix socket override")
        } catch let error as MihomoDiscoveryError {
            guard case .invalidManualOverride(mode: .unixSocket, _) = error else {
                return XCTFail("Unexpected error case: \(error)")
            }
        }
    }

    func testParseHTTPResponseMalformedChunkedBodyThrows() throws {
        let emptySizeLine = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\r\ntest\r\n0\r\n\r\n"
        XCTAssertThrowsError(try UnixSocketHTTPTransport.parseHTTPResponse(Data(emptySizeLine.utf8))) { error in
            guard case MihomoClientError.invalidResponse = error else {
                return XCTFail("Expected invalidResponse for empty chunk line, got \(error)")
            }
        }

        let extensionOnlySizeLine = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n;ext=1\r\ntest\r\n0\r\n\r\n"
        XCTAssertThrowsError(try UnixSocketHTTPTransport.parseHTTPResponse(Data(extensionOnlySizeLine.utf8))) { error in
            guard case MihomoClientError.invalidResponse = error else {
                return XCTFail("Expected invalidResponse for extension-only chunk line, got \(error)")
            }
        }

        let validWithExt = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4;ext=1\r\ntest\r\n0\r\n\r\n"
        let parsed = try UnixSocketHTTPTransport.parseHTTPResponse(Data(validWithExt.utf8))
        XCTAssertEqual(String(data: parsed.body, encoding: .utf8), "test")
    }

    func testDefaultSelectedGroupPrefersNonHiddenNonGlobalNonEmptySelector() {
        let preferredSnapshot = ProxiesSnapshot(
            nodes: [
                "JP-01": ProxyNode(name: "JP-01", type: "Shadowsocks"),
                "DIRECT": ProxyNode(name: "DIRECT", type: "Direct")
            ],
            groups: [
                "GLOBAL": ProxyGroup(name: "GLOBAL", type: "Selector", now: "JP-01", all: ["JP-01"], hidden: false),
                "Empty": ProxyGroup(name: "Empty", type: "Selector", now: "DIRECT", all: ["DIRECT"], hidden: false),
                "Hidden": ProxyGroup(name: "Hidden", type: "Selector", now: "JP-01", all: ["JP-01"], hidden: true),
                "Main": ProxyGroup(name: "Main", type: "Selector", now: "JP-01", all: ["JP-01"], hidden: false)
            ]
        )
        XCTAssertEqual(preferredSnapshot.defaultSelectedGroupName, "Main")

        let onlyGlobalAndEmpty = ProxiesSnapshot(
            nodes: [
                "JP-01": ProxyNode(name: "JP-01", type: "Shadowsocks"),
                "DIRECT": ProxyNode(name: "DIRECT", type: "Direct")
            ],
            groups: [
                "Empty": ProxyGroup(name: "Empty", type: "Selector", now: "DIRECT", all: ["DIRECT"], hidden: false),
                "GLOBAL": ProxyGroup(name: "GLOBAL", type: "Selector", now: "JP-01", all: ["JP-01"], hidden: false)
            ]
        )
        XCTAssertEqual(onlyGlobalAndEmpty.defaultSelectedGroupName, "GLOBAL")

        let onlyEmpty = ProxiesSnapshot(
            nodes: ["DIRECT": ProxyNode(name: "DIRECT", type: "Direct")],
            groups: [
                "Alpha": ProxyGroup(name: "Alpha", type: "Selector", now: "DIRECT", all: ["DIRECT"], hidden: false)
            ]
        )
        XCTAssertEqual(onlyEmpty.defaultSelectedGroupName, "Alpha")
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func set(_ newValue: T) {
        lock.withLock { value = newValue }
    }

    func get() -> T {
        lock.withLock { value }
    }
}
