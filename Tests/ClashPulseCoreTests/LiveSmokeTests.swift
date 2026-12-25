import Foundation
import XCTest
@testable import ClashPulseCore

final class LiveSmokeTests: XCTestCase {
    func testReadOnlyLiveClashPartyDiscovery() async throws {
        guard ProcessInfo.processInfo.environment["CLASHPULSE_LIVE_SMOKE"] == "1" else {
            throw XCTSkip("Set CLASHPULSE_LIVE_SMOKE=1 to run read-only live Clash Party smoke test.")
        }

        let discovery = MihomoDiscovery()
        let candidate = try await discovery.discoverActive()
        let client = MihomoClient(endpoint: candidate.endpoint)

        let version = try await client.fetchVersion()
        let snapshot = try await client.fetchProxies()

        print("LIVE_SMOKE endpoint=\(candidate.endpoint.displayDescription) source=\(candidate.source) version=\(version.version) selectors=\(snapshot.selectorGroups.count) readOnly=\(snapshot.readOnlyGroups.count) monitorable=\(snapshot.monitorableGroups.count) groups=\(snapshot.groups.count) nodes=\(snapshot.nodes.count) selectorOrder=\(snapshot.selectorGroups.map(\.name)) readOnlyOrder=\(snapshot.readOnlyGroups.map(\.name))")

        XCTAssertFalse(version.version.isEmpty)
        XCTAssertGreaterThanOrEqual(snapshot.selectorGroups.count, 1)
        XCTAssertEqual(
            snapshot.monitorableGroups.count,
            snapshot.selectorGroups.count + snapshot.readOnlyGroups.count
        )
    }
}
