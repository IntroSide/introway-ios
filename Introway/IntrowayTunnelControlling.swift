//
//  IntrowayTunnelControlling.swift
//  路引 Introway — 业务层
//
//  业务层与上游 sing-box-for-apple 隧道状态之间的隔离层。
//  首页、试用计时、订阅只依赖本文件的协议与状态枚举；
//  真实实现是同目录 ExtensionProfileTunnelAdapter.swift，
//  已对接上游固定 commit e2bc06de 的真实符号
//  （ExtensionProfile / ExtensionEnvironments / ProfileManager /
//  CommandClient.groups，证据行号见该文件头注释）。
//  PlaceholderTunnelController 仅供 SwiftUI 预览，正式路径不用。
//

import Combine
import Foundation

/// 业务层视角的隧道状态，与上游 profile.status 对应，
/// 另加 .failed 承载启动失败的人话原因（上游 status 本身没有失败态，
/// 失败来自 profile.start() 抛出的错误）。
public enum IntrowayTunnelStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    /// 系统在重建连接（如网络切换），对用户仍算「连接中/已连接」过渡态。
    case reasserting
    case disconnecting
    /// 启动失败，关联值为可直接展示给用户的人话原因。
    case failed(String)

    public var isConnected: Bool { self == .connected }

    /// 是否处于过渡态（按钮应禁用重复点按、显示进行中）。
    public var isTransitioning: Bool {
        switch self {
        case .connecting, .reasserting, .disconnecting:
            return true
        case .disconnected, .connected, .failed:
            return false
        }
    }

    /// 首页大按钮四态文案（未连接 / 连接中 / 已连接 / 连接失败）。
    public var headlineText: String {
        switch self {
        case .disconnected:
            return "一键连接"
        case .connecting, .reasserting:
            return "连接中…"
        case .connected:
            return "已连接"
        case .disconnecting:
            return "断开中…"
        case .failed:
            return "连接失败"
        }
    }

    public var subheadlineText: String {
        switch self {
        case .disconnected:
            return "点按即可开始"
        case .connecting:
            return "正在为你选择最快的节点"
        case .reasserting:
            return "网络变化，正在重新连接"
        case .connected:
            return "点按可断开"
        case .disconnecting:
            return "请稍候"
        case .failed:
            return "点按一键重试"
        }
    }

    /// 失败原因（仅 .failed 有值）。
    public var failureReason: String? {
        if case .failed(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum IntrowayTunnelError: Error, Equatable, Sendable {
    /// 占位实现抛出（仅预览用；真实适配器不会抛此错误）。
    case notWiredYet
    /// 无可用配置（未导入订阅、且自营节点配置尚未下发/已过期）。
    case noProfileAvailable
    /// 启动失败，关联值为人话原因。
    case startFailed(String)

    public var userFacingMessage: String {
        switch self {
        case .notWiredYet:
            return "连接功能正在接入中，请稍后再试。"
        case .noProfileAvailable:
            return "还没有可用的线路，请先导入订阅或开通自营节点。"
        case .startFailed(let reason):
            return reason
        }
    }
}

extension IntrowayTunnelError: LocalizedError {
    public var errorDescription: String? { userFacingMessage }
}

/// 业务层依赖的隧道控制协议。真实实现
/// ExtensionProfileTunnelAdapter 对接上游 ExtensionProfile，
/// 业务层不感知上游类型。
@MainActor
public protocol IntrowayTunnelControlling: AnyObject {
    /// 当前状态。变化时通过 onStatusChange 通知订阅方
    /// （试用计时、首页刷新都挂在这里）。
    var status: IntrowayTunnelStatus { get }

    /// 状态变化回调。单订阅者设计：由 App 协调层统一接收后分发，
    /// 避免多处各自挂回调互相覆盖。
    var onStatusChange: (@MainActor (IntrowayTunnelStatus) -> Void)? { get set }

    /// 当前节点展示名（如「日本 · 东京」），未知时为 nil。
    var currentNodeName: String? { get }

    /// 当前节点延迟（毫秒），未知/未测时为 nil，不编造数据。
    var currentNodeLatencyMs: Int? { get }

    /// 启动连接。失败时抛错且 status 置为 .failed(人话原因)。
    func start() async throws

    /// 断开连接。不抛错：断开失败也以状态回落为准。
    func stop() async
}

// MARK: - 占位实现

/// 占位隧道控制器：仅供 SwiftUI 预览 / UI 走查，
/// 正式路径一律用 ExtensionProfileTunnelAdapter。
///
/// - simulated = false（默认）：start() 直接以 .failed 报错，
///   绝不假装连接成功。
/// - simulated = true：模拟 connecting -> connected 的状态流转，
///   不产生真实流量。
@MainActor
public final class PlaceholderTunnelController: ObservableObject, IntrowayTunnelControlling {
    @Published public private(set) var status: IntrowayTunnelStatus = .disconnected {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }

    public var onStatusChange: (@MainActor (IntrowayTunnelStatus) -> Void)?

    public private(set) var currentNodeName: String?
    public private(set) var currentNodeLatencyMs: Int?

    private let simulated: Bool
    private var transitionTask: Task<Void, Never>?

    public init(simulated: Bool = false, simulatedNodeName: String? = "日本 · 东京") {
        self.simulated = simulated
        self.currentNodeName = simulated ? simulatedNodeName : nil
        self.currentNodeLatencyMs = simulated ? 42 : nil
    }

    public func start() async throws {
        guard simulated else {
            let error = IntrowayTunnelError.notWiredYet
            status = .failed(error.userFacingMessage)
            throw error
        }
        transitionTask?.cancel()
        status = .connecting
        transitionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self else { return }
            self.status = .connected
        }
    }

    public func stop() async {
        transitionTask?.cancel()
        guard status != .disconnected else { return }
        status = .disconnecting
        if simulated {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        status = .disconnected
    }

    /// 预览/测试用：直接把状态设为失败，验证首页失败卡片。
    public func simulateFailure(reason: String) {
        transitionTask?.cancel()
        status = .failed(reason)
    }
}
