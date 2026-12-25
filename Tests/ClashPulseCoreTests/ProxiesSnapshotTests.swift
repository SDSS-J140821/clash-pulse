import Foundation
import XCTest
@testable import ClashPulseCore

final class ProxiesSnapshotTests: XCTestCase {
    func testMonitorableAndReadOnlyGroupsIncludeAutoTypesAndExcludeHidden() {
        let snapshot = ProxiesSnapshot(
            nodes: [
                "HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks"),
                "JP-01": ProxyNode(name: "JP-01", type: "Shadowsocks")
            ],
            groups: [
                "PROXY": ProxyGroup(name: "PROXY", type: "Selector", now: "HK-01", all: ["HK-01"], hidden: false),
                "AUTO": ProxyGroup(name: "AUTO", type: "URLTest", now: "HK-01", all: ["HK-01", "JP-01"], hidden: false),
                "FB-Group": ProxyGroup(name: "FB-Group", type: "Fallback", now: "HK-01", all: ["HK-01"], hidden: false),
                "LB-Group": ProxyGroup(name: "LB-Group", type: "LoadBalance", now: "JP-01", all: ["JP-01"], hidden: false),
                "Hidden-Auto": ProxyGroup(name: "Hidden-Auto", type: "URLTest", now: "HK-01", all: ["HK-01"], hidden: true),
                "Relay-Group": ProxyGroup(name: "Relay-Group", type: "Relay", now: "HK-01", all: ["HK-01"], hidden: false)
            ]
        )

        XCTAssertFalse(snapshot.groups["PROXY"]!.isReadOnlyAutoGroup)
        XCTAssertTrue(snapshot.groups["AUTO"]!.isReadOnlyAutoGroup)
        XCTAssertTrue(snapshot.groups["FB-Group"]!.isReadOnlyAutoGroup)
        XCTAssertTrue(snapshot.groups["LB-Group"]!.isReadOnlyAutoGroup)

        XCTAssertEqual(snapshot.selectorGroups.map(\.name), ["PROXY"])
        XCTAssertEqual(snapshot.readOnlyGroups.map(\.name), ["AUTO", "FB-Group", "LB-Group"])
        XCTAssertEqual(snapshot.monitorableGroups.map(\.name), ["PROXY", "AUTO", "FB-Group", "LB-Group"])

        XCTAssertTrue(snapshot.isMonitorableGroup("PROXY"))
        XCTAssertTrue(snapshot.isMonitorableGroup("AUTO"))
        XCTAssertTrue(snapshot.isMonitorableGroup("FB-Group"))
        XCTAssertTrue(snapshot.isMonitorableGroup("LB-Group"))
        XCTAssertFalse(snapshot.isMonitorableGroup("Hidden-Auto"))
        XCTAssertFalse(snapshot.isMonitorableGroup("Relay-Group"))
    }

    func testSelectorGroupsSortProxyFirstGlobalOrderMiddleAndGlobalLast() {
        let snapshot = ProxiesSnapshot(
            nodes: ["HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks")],
            groups: [
                "AIGC": ProxyGroup(name: "AIGC", type: "Selector", all: ["HK-01"]),
                "Google": ProxyGroup(name: "Google", type: "Selector", all: ["HK-01"]),
                "Telegram": ProxyGroup(name: "Telegram", type: "Selector", all: ["HK-01"]),
                "OpenAI": ProxyGroup(name: "OpenAI", type: "Selector", all: ["HK-01"]),
                "US": ProxyGroup(name: "US", type: "Selector", all: ["HK-01"]),
                "PROXY": ProxyGroup(name: "PROXY", type: "Selector", all: ["HK-01"]),
                "GLOBAL": ProxyGroup(
                    name: "GLOBAL",
                    type: "Selector",
                    all: ["PROXY", "AUTO", "AIGC", "Telegram", "Google", "HK AUTO", "SG AUTO", "JP AUTO", "US", "HK-01"]
                ),
                "Hidden-Sel": ProxyGroup(name: "Hidden-Sel", type: "Selector", all: ["HK-01"], hidden: true)
            ]
        )

        XCTAssertEqual(
            snapshot.selectorGroups.map(\.name),
            ["PROXY", "AIGC", "Telegram", "Google", "US", "OpenAI", "Hidden-Sel", "GLOBAL"]
        )
        XCTAssertEqual(snapshot.defaultSelectedGroupName, "PROXY")
    }

    func testPrimaryProxyNamesSortFirstWithoutGlobalAllAndGlobalSortsLast() {
        let proxyCaseSnapshot = ProxiesSnapshot(
            nodes: ["HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks")],
            groups: [
                "Alpha": ProxyGroup(name: "Alpha", type: "Selector", all: ["HK-01"]),
                "Zebra": ProxyGroup(name: "Zebra", type: "Selector", all: ["HK-01"]),
                "Proxy": ProxyGroup(name: "Proxy", type: "Selector", all: ["HK-01"]),
                "GLOBAL": ProxyGroup(name: "GLOBAL", type: "Selector", all: ["HK-01"])
            ]
        )
        XCTAssertEqual(
            proxyCaseSnapshot.selectorGroups.map(\.name),
            ["Proxy", "Alpha", "Zebra", "GLOBAL"]
        )
        XCTAssertEqual(proxyCaseSnapshot.defaultSelectedGroupName, "Proxy")

        let chinesePrimarySnapshot = ProxiesSnapshot(
            nodes: ["HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks")],
            groups: [
                "AIGC": ProxyGroup(name: "AIGC", type: "Selector", all: ["HK-01"]),
                "Zebra": ProxyGroup(name: "Zebra", type: "Selector", all: ["HK-01"]),
                "节点选择": ProxyGroup(name: "节点选择", type: "Selector", all: ["HK-01"]),
                "GLOBAL": ProxyGroup(name: "GLOBAL", type: "Selector", all: ["HK-01"])
            ]
        )
        XCTAssertEqual(
            chinesePrimarySnapshot.selectorGroups.map(\.name),
            ["节点选择", "AIGC", "Zebra", "GLOBAL"]
        )
        XCTAssertEqual(chinesePrimarySnapshot.defaultSelectedGroupName, "节点选择")
    }

    func testReadOnlyGroupsUseGlobalOrderOrAutoFirstThenAlphabetical() {
        let withGlobalOrder = ProxiesSnapshot(
            nodes: ["HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks")],
            groups: [
                "GLOBAL": ProxyGroup(
                    name: "GLOBAL",
                    type: "Selector",
                    all: ["PROXY", "AUTO", "HK AUTO", "SG AUTO", "JP AUTO"]
                ),
                "JP AUTO": ProxyGroup(name: "JP AUTO", type: "URLTest", all: ["HK-01"]),
                "SG AUTO": ProxyGroup(name: "SG AUTO", type: "URLTest", all: ["HK-01"]),
                "HK AUTO": ProxyGroup(name: "HK AUTO", type: "URLTest", all: ["HK-01"]),
                "AUTO": ProxyGroup(name: "AUTO", type: "URLTest", all: ["HK-01"])
            ]
        )
        XCTAssertEqual(
            withGlobalOrder.readOnlyGroups.map(\.name),
            ["AUTO", "HK AUTO", "SG AUTO", "JP AUTO"]
        )

        let withoutGlobalOrder = ProxiesSnapshot(
            nodes: ["HK-01": ProxyNode(name: "HK-01", type: "Shadowsocks")],
            groups: [
                "SG AUTO": ProxyGroup(name: "SG AUTO", type: "URLTest", all: ["HK-01"]),
                "JP AUTO": ProxyGroup(name: "JP AUTO", type: "URLTest", all: ["HK-01"]),
                "HK AUTO": ProxyGroup(name: "HK AUTO", type: "URLTest", all: ["HK-01"]),
                "A-Fallback": ProxyGroup(name: "A-Fallback", type: "Fallback", all: ["HK-01"]),
                "AUTO": ProxyGroup(name: "AUTO", type: "URLTest", all: ["HK-01"])
            ]
        )
        XCTAssertEqual(
            withoutGlobalOrder.readOnlyGroups.map(\.name),
            ["AUTO", "A-Fallback", "HK AUTO", "JP AUTO", "SG AUTO"]
        )
        XCTAssertEqual(withoutGlobalOrder.defaultSelectedGroupName, "AUTO")
    }

    func testFailoverSkipsAutoSwitchAndAlertsWhenEligibleNodesEmpty() {
        var manager = FailoverManager(
            settings: FailoverSettings(
                alertsEnabled: true,
                autoSwitchEnabled: true,
                consecutiveFailuresForAlert: 2,
                consecutiveFailuresForSwitch: 3,
                minScoreAdvantageToSwitch: 20,
                cooldownSeconds: 300
            )
        )
        let degraded = FailoverNodeSnapshot(
            nodeName: "HK-Bad",
            healthScore: 30,
            healthLevel: .bad,
            p95Ms: 1200,
            slowThresholdMs: 800,
            consecutiveTrailingFailures: 3
        )
        let healthy = FailoverNodeSnapshot(
            nodeName: "SG-Good",
            healthScore: 95,
            healthLevel: .good,
            p95Ms: 120,
            slowThresholdMs: 800,
            consecutiveTrailingFailures: 0
        )
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(
            manager.evaluate(
                current: degraded,
                candidates: [healthy],
                groupName: "HK AUTO",
                viewScope: "overall",
                autoSwitchEligibleNodes: [],
                at: base
            ),
            .none
        )
        let second = manager.evaluate(
            current: degraded,
            candidates: [healthy],
            groupName: "HK AUTO",
            viewScope: "overall",
            autoSwitchEligibleNodes: [],
            at: base.addingTimeInterval(15)
        )
        guard case .alert(let currentNode, let recommendedNode, _) = second else {
            return XCTFail("Expected alert on 2nd degraded cycle, got \(second)")
        }
        XCTAssertEqual(currentNode, "HK-Bad")
        XCTAssertEqual(recommendedNode, "SG-Good")

        // Advance past alert cooldown and hit switch threshold: must still alert, never autoSwitch.
        let third = manager.evaluate(
            current: degraded,
            candidates: [healthy],
            groupName: "HK AUTO",
            viewScope: "overall",
            autoSwitchEligibleNodes: [],
            at: base.addingTimeInterval(400)
        )
        guard case .alert(let currentNode3, let recommendedNode3, _) = third else {
            return XCTFail("Expected alert (not autoSwitch) when autoSwitchEligibleNodes is empty, got \(third)")
        }
        XCTAssertEqual(currentNode3, "HK-Bad")
        XCTAssertEqual(recommendedNode3, "SG-Good")
    }
}
