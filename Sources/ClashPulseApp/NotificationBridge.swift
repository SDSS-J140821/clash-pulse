import Foundation
import UserNotifications

@MainActor
final class NotificationBridge: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let degradationCategoryId = "CLASHPULSE_DEGRADATION"
    nonisolated static let switchActionId = "SWITCH_RECOMMENDED_NODE"

    static var isSupported: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    var onSwitchRecommendedNode: ((_ groupName: String, _ nodeName: String) -> Void)?
    private var didConfigure = false
    private var didRequestAuth = false

    func configureIfSupported() {
        guard Self.isSupported, !didConfigure else { return }
        didConfigure = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let switchAction = UNNotificationAction(
            identifier: Self.switchActionId,
            title: "一键切换至推荐节点",
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: Self.degradationCategoryId,
            actions: [switchAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    func requestAuthorizationIfNeeded() {
        guard Self.isSupported, !didRequestAuth else { return }
        didRequestAuth = true

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func sendDegradationAlert(
        currentNode: String,
        recommendedNode: String?,
        groupName: String,
        viewTitle: String,
        reason: String,
        allowQuickSwitch: Bool = true
    ) {
        guard Self.isSupported else { return }
        configureIfSupported()

        let content = UNMutableNotificationContent()
        content.title = "[\(groupName)] 节点劣化提醒 · \(viewTitle)"
        if allowQuickSwitch {
            if let recommendedNode, !recommendedNode.isEmpty {
                content.body = "\(currentNode)：\(reason)。推荐切换至 \(recommendedNode)。"
                content.categoryIdentifier = Self.degradationCategoryId
                content.userInfo = [
                    "groupName": groupName,
                    "recommendedNode": recommendedNode
                ]
            } else {
                content.body = "\(currentNode)：\(reason)。暂无更优候选节点。"
                content.userInfo = ["groupName": groupName]
            }
        } else {
            if let recommendedNode, !recommendedNode.isEmpty {
                content.body = "\(currentNode)（\(groupName) 自动组）：\(reason)。组内较优节点：\(recommendedNode)。"
            } else {
                content.body = "\(currentNode)（\(groupName) 自动组）：\(reason)。"
            }
            content.userInfo = ["groupName": groupName]
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "clashpulse.alert.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    func sendAutoSwitchNotice(
        fromNode: String,
        toNode: String,
        groupName: String,
        viewTitle: String,
        reason: String
    ) {
        guard Self.isSupported else { return }
        configureIfSupported()

        let content = UNMutableNotificationContent()
        content.title = "[\(groupName)] 已自动切线 → \(toNode)"
        content.body = "\(viewTitle)：\(fromNode) → \(toNode)（\(reason)）"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "clashpulse.autoswitch.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == Self.switchActionId else { return }
        let userInfo = response.notification.request.content.userInfo
        guard let groupName = userInfo["groupName"] as? String,
              let recommendedNode = userInfo["recommendedNode"] as? String,
              !groupName.isEmpty,
              !recommendedNode.isEmpty else {
            return
        }
        await MainActor.run {
            self.onSwitchRecommendedNode?(groupName, recommendedNode)
        }
    }
}
