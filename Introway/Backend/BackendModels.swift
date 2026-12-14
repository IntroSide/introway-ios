//
//  BackendModels.swift
//  路引 Introway — 业务层
//
//  后端接口的 Codable 模型。字段与本地 MVP（project/backend/server.py）
//  的实际返回逐一对齐：
//    GET  /v1/nodes                  -> { "nodes": [...] }
//    GET  /v1/subscription           -> SubscriptionInfo
//    GET  /v1/config                 -> ConfigEnvelope（包装结构）
//    GET  /v1/usage                  -> UsageInfo
//    POST /v1/internal/usage-report  -> UsageInfo（内部接口，见 BackendClient）
//    GET  /v1/trial?device_id=       -> TrialState
//    POST /v1/trial/start            -> TrialState（用完返回 409 trial_exhausted）
//    POST /v1/trial/consume          -> TrialState
//  错误统一为 { "error": { "code": "...", "message": "..." } }。
//
//  约定：
//  - JSON 键为 snake_case，Swift 侧用 CodingKeys 显式映射，不依赖
//    keyDecodingStrategy，避免配置字段（sing-box 配置）被误改名。
//  - 时间为 ISO8601 UTC 字符串（如 2026-12-14T02:32:00Z），用
//    BackendJSON.decoder / encoder 统一编解码。
//  - 未知枚举值不抛错，落入 .unknown(String)，保证后端新增档位/状态时
//    旧版 App 不会整包解码失败。
//

import Foundation

// MARK: - JSON 编解码工厂

/// 全业务层共用的 JSON 编解码器配置。
public enum BackendJSON {
    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = BackendJSON.iso8601WithFractionalSeconds.date(from: raw) {
                return date
            }
            if let date = BackendJSON.iso8601.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "无法解析的 ISO8601 时间：\(raw)"
            )
        }
        return decoder
    }

    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(BackendJSON.iso8601.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let iso8601WithFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

// MARK: - 错误

/// 后端统一错误体：{ "error": { "code": "...", "message": "..." } }
public struct BackendErrorEnvelope: Codable, Equatable, Sendable {
    public let error: BackendErrorBody

    public init(error: BackendErrorBody) {
        self.error = error
    }
}

public struct BackendErrorBody: Codable, Equatable, Sendable {
    /// 机器可读错误码，如 trial_exhausted / trial_not_started / validation_error。
    public let code: String
    /// 服务端给出的英文说明；面向用户的中文文案由 App 侧按 code 映射，
    /// 不要把 message 原样展示给新手用户。
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// 已知错误码常量，避免各处手写字符串拼错。
public enum BackendErrorCode {
    public static let trialExhausted = "trial_exhausted"
    public static let trialNotStarted = "trial_not_started"
    public static let validationError = "validation_error"
    public static let notFound = "not_found"
    public static let internalError = "internal_error"
}

// MARK: - 节点

public struct NodeListResponse: Codable, Equatable, Sendable {
    public let nodes: [BackendNode]

    public init(nodes: [BackendNode]) {
        self.nodes = nodes
    }
}

/// 自营节点（不含任何用户凭证，凭证只在 /v1/config 里下发）。
public struct BackendNode: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    /// 地区标识，如 jp-tokyo / sg / us-west。
    public let region: String
    /// 展示名，如「日本 · 东京」。
    public let displayName: String
    public let host: String
    public let status: NodeStatus
    public let loadLevel: NodeLoadLevel
    public let protocols: [NodeProtocol]

    enum CodingKeys: String, CodingKey {
        case id
        case region
        case displayName = "display_name"
        case host
        case status
        case loadLevel = "load_level"
        case protocols
    }

    public init(
        id: String,
        region: String,
        displayName: String,
        host: String,
        status: NodeStatus,
        loadLevel: NodeLoadLevel,
        protocols: [NodeProtocol]
    ) {
        self.id = id
        self.region = region
        self.displayName = displayName
        self.host = host
        self.status = status
        self.loadLevel = loadLevel
        self.protocols = protocols
    }

    public var isAvailable: Bool { status == .active }
}

public struct NodeProtocol: Codable, Equatable, Sendable {
    /// 如 vless-reality / hysteria2。
    public let type: String
    public let port: Int
    /// 如 tcp / udp。
    public let transport: String

    public init(type: String, port: Int, transport: String) {
        self.type = type
        self.port = port
        self.transport = transport
    }
}

public enum NodeStatus: Equatable, Sendable {
    case active
    case degraded
    case blocked
    case retired
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "active": self = .active
        case "degraded": self = .degraded
        case "blocked": self = .blocked
        case "retired": self = .retired
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .active: return "active"
        case .degraded: return "degraded"
        case .blocked: return "blocked"
        case .retired: return "retired"
        case .unknown(let value): return value
        }
    }
}

extension NodeStatus: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum NodeLoadLevel: Equatable, Sendable {
    case low
    case medium
    case high
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "low": self = .low
        case "medium": self = .medium
        case "high": self = .high
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .unknown(let value): return value
        }
    }

    /// 新手向展示文案。
    public var displayText: String {
        switch self {
        case .low: return "流畅"
        case .medium: return "正常"
        case .high: return "繁忙"
        case .unknown(_): return "未知"
        }
    }
}

extension NodeLoadLevel: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - 订阅

/// 套餐档位。download = 只买了 $2.99 下载版（自备订阅不限量 +
/// 自营节点 15 分钟试用）；basic / premium = 自营节点订阅。
public enum SubscriptionPlan: Equatable, Sendable {
    case download
    case basic
    case premium
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "download": self = .download
        case "basic": self = .basic
        case "premium": self = .premium
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .download: return "download"
        case .basic: return "basic"
        case .premium: return "premium"
        case .unknown(let value): return value
        }
    }

    public var displayName: String {
        switch self {
        case .download: return "下载版"
        case .basic: return "基础版"
        case .premium: return "高级版"
        case .unknown(_): return "未知套餐"
        }
    }

    /// 是否包含自营节点订阅权益（试用不算订阅）。
    public var includesOwnedNodes: Bool {
        self == .basic || self == .premium
    }
}

extension SubscriptionPlan: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum SubscriptionStatus: Equatable, Sendable {
    case active
    case grace
    case expired
    case refunded
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "active": self = .active
        case "grace": self = .grace
        case "expired": self = .expired
        case "refunded": self = .refunded
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .active: return "active"
        case .grace: return "grace"
        case .expired: return "expired"
        case .refunded: return "refunded"
        case .unknown(let value): return value
        }
    }

    /// active 与 grace（续订宽限期）都可继续使用自营节点。
    public var isUsable: Bool {
        self == .active || self == .grace
    }
}

extension SubscriptionStatus: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// GET /v1/subscription 返回体。
public struct SubscriptionInfo: Codable, Equatable, Sendable {
    public let userID: String
    public let plan: SubscriptionPlan
    public let status: SubscriptionStatus
    /// 当前周期结束时间；download 档为 nil。
    public let currentPeriodEnd: Date?
    public let trafficQuotaBytes: Int64
    public let trafficUsedBytes: Int64
    public let trafficRemainingBytes: Int64
    public let deviceLimit: Int

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case plan
        case status
        case currentPeriodEnd = "current_period_end"
        case trafficQuotaBytes = "traffic_quota_bytes"
        case trafficUsedBytes = "traffic_used_bytes"
        case trafficRemainingBytes = "traffic_remaining_bytes"
        case deviceLimit = "device_limit"
    }

    public init(
        userID: String,
        plan: SubscriptionPlan,
        status: SubscriptionStatus,
        currentPeriodEnd: Date?,
        trafficQuotaBytes: Int64,
        trafficUsedBytes: Int64,
        trafficRemainingBytes: Int64,
        deviceLimit: Int
    ) {
        self.userID = userID
        self.plan = plan
        self.status = status
        self.currentPeriodEnd = currentPeriodEnd
        self.trafficQuotaBytes = trafficQuotaBytes
        self.trafficUsedBytes = trafficUsedBytes
        self.trafficRemainingBytes = trafficRemainingBytes
        self.deviceLimit = deviceLimit
    }

    /// 当前是否可使用自营节点（订阅维度；试用维度见 TrialManager）。
    public var canUseOwnedNodes: Bool {
        plan.includesOwnedNodes && status.isUsable && trafficRemainingBytes > 0
    }

    /// 已用流量占比 0...1；额度为 0（download 档）时返回 0。
    public var trafficUsedFraction: Double {
        guard trafficQuotaBytes > 0 else { return 0 }
        return min(max(Double(trafficUsedBytes) / Double(trafficQuotaBytes), 0), 1)
    }
}

// MARK: - 配置包装

/// GET /v1/config 返回的包装结构。元信息在顶层，真正的 sing-box
/// 配置在 `config` 字段内；写入隧道扩展前只取 `config` 部分，
/// 元信息字段不能混进 sing-box 配置（未知字段可能被内核拒绝）。
public struct ConfigEnvelope: Codable, Equatable, Sendable {
    public let version: Int
    public let expiresAt: Date
    public let userID: String?
    public let plan: SubscriptionPlan?
    public let subscriptionStatus: SubscriptionStatus?
    /// 凭证来源标注（MVP 为占位派生凭证的说明字符串），生产可为 nil。
    public let credentials: String?
    /// sing-box 客户端配置本体（任意 JSON）。
    public let config: JSONValue

    enum CodingKeys: String, CodingKey {
        case version
        case expiresAt = "expires_at"
        case userID = "user_id"
        case plan
        case subscriptionStatus = "subscription_status"
        case credentials
        case config
    }

    public init(
        version: Int,
        expiresAt: Date,
        userID: String?,
        plan: SubscriptionPlan?,
        subscriptionStatus: SubscriptionStatus?,
        credentials: String?,
        config: JSONValue
    ) {
        self.version = version
        self.expiresAt = expiresAt
        self.userID = userID
        self.plan = plan
        self.subscriptionStatus = subscriptionStatus
        self.credentials = credentials
        self.config = config
    }

    public var isExpired: Bool { expiresAt <= Date() }

    /// 把 config 本体序列化为 JSON Data，由
    /// ExtensionProfileTunnelAdapter.installOwnedConfig 写入
    /// 上游 Profile（App Group 容器 configs/config_<id>.json）。
    public func configJSONData() throws -> Data {
        try BackendJSON.encoder.encode(config)
    }
}

// MARK: - 用量

/// GET /v1/usage 与 POST /v1/internal/usage-report 的返回体。
/// 只含流量总量，不含任何浏览/DNS/连接明细（隐私原则）。
public struct UsageInfo: Codable, Equatable, Sendable {
    public let userID: String
    public let bytesUp: Int64
    public let bytesDown: Int64
    public let totalBytes: Int64
    public let daily: [DailyUsage]
    /// 仅 GET /v1/usage 附带；usage-report 返回时为 nil。
    public let trafficQuotaBytes: Int64?
    public let trafficRemainingBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case bytesUp = "bytes_up"
        case bytesDown = "bytes_down"
        case totalBytes = "total_bytes"
        case daily
        case trafficQuotaBytes = "traffic_quota_bytes"
        case trafficRemainingBytes = "traffic_remaining_bytes"
    }

    public init(
        userID: String,
        bytesUp: Int64,
        bytesDown: Int64,
        totalBytes: Int64,
        daily: [DailyUsage],
        trafficQuotaBytes: Int64?,
        trafficRemainingBytes: Int64?
    ) {
        self.userID = userID
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.totalBytes = totalBytes
        self.daily = daily
        self.trafficQuotaBytes = trafficQuotaBytes
        self.trafficRemainingBytes = trafficRemainingBytes
    }
}

public struct DailyUsage: Codable, Equatable, Identifiable, Sendable {
    /// 日期字符串 YYYY-MM-DD（UTC）。
    public let day: String
    public let bytesUp: Int64
    public let bytesDown: Int64
    public let totalBytes: Int64

    public var id: String { day }

    enum CodingKeys: String, CodingKey {
        case day
        case bytesUp = "bytes_up"
        case bytesDown = "bytes_down"
        case totalBytes = "total_bytes"
    }

    public init(day: String, bytesUp: Int64, bytesDown: Int64, totalBytes: Int64) {
        self.day = day
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.totalBytes = totalBytes
    }
}

/// POST /v1/internal/usage-report 请求体。
/// 注意：这是节点侧内部接口，生产环境不对 App 开放（节点专用密钥鉴权）；
/// App 侧仅保留占位封装用于本地联调，见 BackendClient 的标注。
public struct UsageReportRequest: Codable, Equatable, Sendable {
    public let userID: String
    public let bytesUp: Int64
    public let bytesDown: Int64

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case bytesUp = "bytes_up"
        case bytesDown = "bytes_down"
    }

    public init(userID: String, bytesUp: Int64, bytesDown: Int64) {
        self.userID = userID
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
    }
}

// MARK: - 免费试用

public enum TrialStatus: Equatable, Sendable {
    case notStarted
    case active
    case exhausted
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "not_started": self = .notStarted
        case "active": self = .active
        case "exhausted": self = .exhausted
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .notStarted: return "not_started"
        case .active: return "active"
        case .exhausted: return "exhausted"
        case .unknown(let value): return value
        }
    }
}

extension TrialStatus: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 试用状态：自营节点免费试用 15 分钟、每台设备一次、累计计时
/// （连接时计时，断开暂停）。用完后自营节点锁定，
/// 自备订阅导入不受影响（已含在 $2.99 下载价内）。
public struct TrialState: Codable, Equatable, Sendable {
    public let deviceID: String
    public let status: TrialStatus
    public let trialTotalMinutes: Double
    public let usedMinutes: Double
    public let remainingMinutes: Double
    public let startedAt: Date?
    public let exhaustedAt: Date?

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case status
        case trialTotalMinutes = "trial_total_minutes"
        case usedMinutes = "used_minutes"
        case remainingMinutes = "remaining_minutes"
        case startedAt = "started_at"
        case exhaustedAt = "exhausted_at"
    }

    public init(
        deviceID: String,
        status: TrialStatus,
        trialTotalMinutes: Double,
        usedMinutes: Double,
        remainingMinutes: Double,
        startedAt: Date?,
        exhaustedAt: Date?
    ) {
        self.deviceID = deviceID
        self.status = status
        self.trialTotalMinutes = trialTotalMinutes
        self.usedMinutes = usedMinutes
        self.remainingMinutes = remainingMinutes
        self.startedAt = startedAt
        self.exhaustedAt = exhaustedAt
    }

    /// 本地占位状态（尚未向后端查询时用），总额固定 15 分钟。
    public static func placeholder(deviceID: String) -> TrialState {
        TrialState(
            deviceID: deviceID,
            status: .notStarted,
            trialTotalMinutes: 15,
            usedMinutes: 0,
            remainingMinutes: 15,
            startedAt: nil,
            exhaustedAt: nil
        )
    }

    public var isExhausted: Bool {
        status == .exhausted || remainingMinutes <= 0
    }

    public var remainingSeconds: TimeInterval {
        max(remainingMinutes, 0) * 60
    }
}

/// POST /v1/trial/start 请求体。
public struct TrialStartRequest: Codable, Equatable, Sendable {
    public let deviceID: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
    }

    public init(deviceID: String) {
        self.deviceID = deviceID
    }
}

/// POST /v1/trial/consume 请求体。minutes 可为小数（断开时上报
/// 不满 1 分钟的尾巴），后端校验范围 (0, 15]。
public struct TrialConsumeRequest: Codable, Equatable, Sendable {
    public let deviceID: String
    public let minutes: Double

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case minutes
    }

    public init(deviceID: String, minutes: Double) {
        self.deviceID = deviceID
        self.minutes = minutes
    }
}

// MARK: - 任意 JSON 值（sing-box 配置本体）

/// 递归 JSON 值类型，用于原样承载 sing-box 配置，
/// 业务层不理解也不改写其内部字段。
public indirect enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "不支持的 JSON 值"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            // 整数值按整数编码，避免 sing-box 配置里的端口等字段
            // 被写成 443.0 这种形式。
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 {
                try container.encode(Int64(value))
            } else {
                try container.encode(value)
            }
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}
