import Foundation

public enum DisconnectCategory: Equatable, Hashable, Sendable {
    case notDiscovered
    case authFailed
    case invalidConfig
    case timeout
    case connectionError
}

public struct DisconnectDiagnosis: Equatable, Hashable, Sendable {
    public let category: DisconnectCategory
    public let title: String
    public let guidance: String
    public let detail: String
    public let allowsAutoRetry: Bool

    public init(
        category: DisconnectCategory,
        title: String,
        guidance: String,
        detail: String,
        allowsAutoRetry: Bool
    ) {
        self.category = category
        self.title = title
        self.guidance = guidance
        self.detail = detail
        self.allowsAutoRetry = allowsAutoRetry
    }
}

public enum DisconnectClassifier {
    private static let notDiscoveredReasonTokens: [String] = [
        "no such file",
        "connection refused",
        "could not connect",
        "cannot connect",
        "network connection was lost"
    ]

    public static func classify(
        _ error: Error,
        overrideMode: ControllerOverride.Mode,
        endpointLabel: String? = nil,
        wasConnectedBefore: Bool = false
    ) -> DisconnectDiagnosis {
        let detail: String
        if error is MihomoDiscoveryError {
            detail = error.localizedDescription
        } else if let endpointLabel, !endpointLabel.isEmpty {
            detail = "\(endpointLabel)：\(error.localizedDescription)"
        } else {
            detail = error.localizedDescription
        }

        if error is MihomoDiscoveryError {
            return DisconnectDiagnosis(
                category: .invalidConfig,
                title: "控制器连接配置无效",
                guidance: "手动填写的 HTTP 地址或 Unix Socket 路径格式无效，请前往设置修正。",
                detail: detail,
                allowsAutoRetry: false
            )
        }

        if let clientError = error as? MihomoClientError {
            switch clientError {
            case .invalidURL:
                return DisconnectDiagnosis(
                    category: .invalidConfig,
                    title: "控制器连接配置无效",
                    guidance: "手动填写的 HTTP 地址或 Unix Socket 路径格式无效，请前往设置修正。",
                    detail: detail,
                    allowsAutoRetry: false
                )
            case .httpError(let statusCode, _):
                if statusCode == 401 || statusCode == 403 {
                    return DisconnectDiagnosis(
                        category: .authFailed,
                        title: "控制器鉴权失败",
                        guidance: "控制器拒绝了当前凭据（HTTP \(statusCode)），请前往设置核对 Bearer Secret 后重新连接。",
                        detail: detail,
                        allowsAutoRetry: false
                    )
                }
                return DisconnectDiagnosis(
                    category: .connectionError,
                    title: "与控制器连接异常",
                    guidance: "控制器返回了异常响应，请确认 Mihomo 核心版本与状态后重试。",
                    detail: detail,
                    allowsAutoRetry: true
                )
            case .timeout:
                return DisconnectDiagnosis(
                    category: .timeout,
                    title: "连接控制器超时",
                    guidance: "控制器响应超时，请检查 Clash Party 状态或稍后重试。",
                    detail: detail,
                    allowsAutoRetry: true
                )
            case .connectionFailed(let reason):
                let lower = reason.lowercased()
                let matchesUnreachable = notDiscoveredReasonTokens.contains { lower.contains($0) }
                if !wasConnectedBefore || matchesUnreachable {
                    if overrideMode == .auto {
                        return DisconnectDiagnosis(
                            category: .notDiscovered,
                            title: "未发现运行中的 Clash Party",
                            guidance: "请确认 Clash Party 已启动（自动探测 /tmp 下 Unix Socket），或在设置中指定控制器地址。",
                            detail: detail,
                            allowsAutoRetry: true
                        )
                    }
                    return DisconnectDiagnosis(
                        category: .notDiscovered,
                        title: "无法连接到指定控制器",
                        guidance: "请确认目标控制器已启动，或前往设置检查地址与 Socket 路径。",
                        detail: detail,
                        allowsAutoRetry: true
                    )
                }
                return DisconnectDiagnosis(
                    category: .connectionError,
                    title: "与控制器连接中断",
                    guidance: "与控制器通信异常，请确认核心运行正常或手动重试。",
                    detail: detail,
                    allowsAutoRetry: true
                )
            case .decodingError, .invalidResponse:
                return DisconnectDiagnosis(
                    category: .connectionError,
                    title: "与控制器连接异常",
                    guidance: "控制器返回了异常响应，请确认 Mihomo 核心版本与状态后重试。",
                    detail: detail,
                    allowsAutoRetry: true
                )
            }
        }

        if (error as? URLError)?.code == .timedOut {
            return DisconnectDiagnosis(
                category: .timeout,
                title: "连接控制器超时",
                guidance: "控制器响应超时，请检查 Clash Party 状态或稍后重试。",
                detail: detail,
                allowsAutoRetry: true
            )
        }

        return DisconnectDiagnosis(
            category: .connectionError,
            title: "与控制器连接异常",
            guidance: "控制器返回了异常响应，请确认 Mihomo 核心版本与状态后重试。",
            detail: detail,
            allowsAutoRetry: true
        )
    }
}
