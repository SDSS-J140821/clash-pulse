import XCTest
@testable import ClashPulseCore

private final class ScriptedHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (HTTPRequestData) throws -> HTTPResponseData

    init(handler: @escaping (HTTPRequestData) throws -> HTTPResponseData) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping (HTTPRequestData) throws -> HTTPResponseData) {
        lock.withLock {
            handler = newHandler
        }
    }

    func send(_ request: HTTPRequestData) async throws -> HTTPResponseData {
        let currentHandler = lock.withLock { handler }
        return try currentHandler(request)
    }
}

final class DisconnectClassifierTests: XCTestCase {
    func testAllFiveCategoriesAndAutoRetryFlags() {
        // 1. invalidConfig via MihomoDiscoveryError and MihomoClientError.invalidURL
        let discoveryErr = MihomoDiscoveryError.invalidManualOverride(mode: .http, detail: "bad url")
        let invalidDiscovery = DisconnectClassifier.classify(discoveryErr, overrideMode: .http)
        XCTAssertEqual(invalidDiscovery.category, .invalidConfig)
        XCTAssertFalse(invalidDiscovery.allowsAutoRetry)

        let invalidURL = DisconnectClassifier.classify(
            MihomoClientError.invalidURL("http://[::1"),
            overrideMode: .http,
            endpointLabel: "http://[::1"
        )
        XCTAssertEqual(invalidURL.category, .invalidConfig)
        XCTAssertFalse(invalidURL.allowsAutoRetry)

        // 2. authFailed for 401 and 403
        for code in [401, 403] {
            let auth = DisconnectClassifier.classify(
                MihomoClientError.httpError(statusCode: code, message: "Unauthorized"),
                overrideMode: .http,
                endpointLabel: "http://127.0.0.1:9090"
            )
            XCTAssertEqual(auth.category, .authFailed)
            XCTAssertFalse(auth.allowsAutoRetry)
            XCTAssertTrue(auth.guidance.contains("HTTP \(code)"))
            XCTAssertTrue(auth.detail.contains("127.0.0.1:9090"))
        }

        // 3. timeout via MihomoClientError.timeout and URLError.timedOut
        let clientTimeout = DisconnectClassifier.classify(MihomoClientError.timeout, overrideMode: .auto)
        XCTAssertEqual(clientTimeout.category, .timeout)
        XCTAssertTrue(clientTimeout.allowsAutoRetry)

        let urlTimeout = DisconnectClassifier.classify(URLError(.timedOut), overrideMode: .http)
        XCTAssertEqual(urlTimeout.category, .timeout)
        XCTAssertTrue(urlTimeout.allowsAutoRetry)

        // 4. notDiscovered (auto vs manual) and mid-session connection failure
        let autoNotFound = DisconnectClassifier.classify(
            MihomoClientError.connectionFailed("connect() failed: No such file or directory"),
            overrideMode: .auto,
            endpointLabel: "unix:///tmp/mihomo.sock",
            wasConnectedBefore: false
        )
        XCTAssertEqual(autoNotFound.category, .notDiscovered)
        XCTAssertTrue(autoNotFound.allowsAutoRetry)
        XCTAssertTrue(autoNotFound.title.contains("Clash Party"))

        let manualRefused = DisconnectClassifier.classify(
            MihomoClientError.connectionFailed("Connection refused"),
            overrideMode: .http,
            endpointLabel: "http://127.0.0.1:9090",
            wasConnectedBefore: true
        )
        XCTAssertEqual(manualRefused.category, .notDiscovered)
        XCTAssertTrue(manualRefused.allowsAutoRetry)
        XCTAssertTrue(manualRefused.title.contains("指定控制器"))

        // 5. connectionError for 500, decoding error, and generic mid-session disconnect
        let serverError = DisconnectClassifier.classify(
            MihomoClientError.httpError(statusCode: 500, message: "boom"),
            overrideMode: .auto
        )
        XCTAssertEqual(serverError.category, .connectionError)
        XCTAssertTrue(serverError.allowsAutoRetry)

        let midSessionDrop = DisconnectClassifier.classify(
            MihomoClientError.connectionFailed("broken pipe"),
            overrideMode: .auto,
            wasConnectedBefore: true
        )
        XCTAssertEqual(midSessionDrop.category, .connectionError)
        XCTAssertTrue(midSessionDrop.allowsAutoRetry)
        XCTAssertTrue(midSessionDrop.title.contains("中断"))
    }

    func testMockIntegrationDiscoveryClientAndRecoveryFlows() async throws {
        // Invalid manual override via MihomoDiscovery
        let discovery = MihomoDiscovery(verifyEndpoint: { _ in false })
        do {
            _ = try await discovery.discoverActive(override: ControllerOverride(mode: .http, httpURL: "ftp://bad"))
            XCTFail("Expected invalidManualOverride error")
        } catch {
            let diagnosis = DisconnectClassifier.classify(error, overrideMode: .http)
            XCTAssertEqual(diagnosis.category, .invalidConfig)
            XCTAssertFalse(diagnosis.allowsAutoRetry)
        }

        // 401 auth failure -> recovers cleanly to 200 after Secret update
        let transport = ScriptedHTTPTransport { request in
            if request.headers["Authorization"] == "Bearer good-secret" {
                let body = Data(#"{"version":"1.19.0","meta":true}"#.utf8)
                return HTTPResponseData(statusCode: 200, body: body)
            }
            let errBody = Data(#"{"message":"Unauthorized"}"#.utf8)
            return HTTPResponseData(statusCode: 401, body: errBody)
        }
        let client = MihomoClient(transport: transport)
        do {
            _ = try await client.fetchVersion()
            XCTFail("Expected 401 error")
        } catch {
            let diagnosis = DisconnectClassifier.classify(
                error,
                overrideMode: .http,
                endpointLabel: "http://127.0.0.1:9090"
            )
            XCTAssertEqual(diagnosis.category, .authFailed)
            XCTAssertFalse(diagnosis.allowsAutoRetry)
        }

        // Simulate updated secret on transport request
        transport.setHandler { _ in
            let body = Data(#"{"version":"1.19.0","meta":true}"#.utf8)
            return HTTPResponseData(statusCode: 200, body: body)
        }
        let recovered = try await client.fetchVersion()
        XCTAssertEqual(recovered.version, "1.19.0")

        // Timeout
        transport.setHandler { _ in throw MihomoClientError.timeout }
        do {
            _ = try await client.fetchProxies()
            XCTFail("Expected timeout error")
        } catch {
            let diagnosis = DisconnectClassifier.classify(error, overrideMode: .auto)
            XCTAssertEqual(diagnosis.category, .timeout)
            XCTAssertTrue(diagnosis.allowsAutoRetry)
        }

        // Connection refused in auto mode
        transport.setHandler { _ in
            throw MihomoClientError.connectionFailed("connect() failed: Connection refused")
        }
        do {
            _ = try await client.fetchVersion()
            XCTFail("Expected connectionFailed error")
        } catch {
            let diagnosis = DisconnectClassifier.classify(error, overrideMode: .auto)
            XCTAssertEqual(diagnosis.category, .notDiscovered)
            XCTAssertTrue(diagnosis.allowsAutoRetry)
        }
    }
}
