//
//  IntrowayHomeView.swift
//  路引 Introway — 业务层
//
//  新手首页（简体中文，与原型口径一致）：
//  - 大连接按钮四态：未连接「一键连接」/ 连接中 / 已连接 / 连接失败；
//  - 当前节点卡（点按更换）；
//  - 自动选择最快节点开关，默认开启；
//  - 自营节点免费试用倒计时卡（15 分钟、每台设备一次）；
//  - 连接失败人话原因 + 一键重试（自动换节点）；
//  - 导入自备订阅入口、订阅套餐入口。
//
//  本视图只负责展示与回调，不直接操作隧道/后端：
//  连接动作、试用开始、节点选择、页面跳转都由协调层经闭包处理，
//  隧道状态以 IntrowayTunnelStatus 值传入（真实状态由
//  ExtensionProfileTunnelAdapter 从上游 ExtensionProfile 映射，
//  协调层见 IntrowayHomeContainerView.swift）。
//

import SwiftUI
import UIKit

public struct IntrowayHomeView: View {
    /// 隧道状态（协调层从 IntrowayTunnelControlling 同步进来）。
    private let status: IntrowayTunnelStatus
    /// 当前节点展示名，如「日本 · 东京」；未知时传 nil 显示占位文案。
    private let currentNodeName: String?
    /// 当前节点延迟（毫秒）；未知时传 nil 不显示数字，不编造数据。
    private let currentNodeLatencyMs: Int?
    /// 后端订阅信息（流量用量展示）；未加载时传 nil 隐藏流量行。
    private let subscriptionInfo: SubscriptionInfo?

    @ObservedObject private var trialManager: TrialManager
    @ObservedObject private var subscriptionManager: SubscriptionManager

    /// 自动选择最快节点开关状态（协调层持有并持久化，默认开启；
    /// 生效机制见 ExtensionProfileTunnelAdapter.applyAutoSelectFastest）。
    private let autoSelectFastest: Bool

    private let onToggleConnection: @MainActor () -> Void
    private let onRetry: @MainActor () -> Void
    private let onStartTrial: @MainActor () -> Void
    private let onSelectNode: @MainActor () -> Void
    private let onImportSubscription: @MainActor () -> Void
    private let onOpenSubscription: @MainActor () -> Void
    private let onAutoSelectFastestChanged: @MainActor (Bool) -> Void

    public init(
        status: IntrowayTunnelStatus,
        currentNodeName: String?,
        currentNodeLatencyMs: Int? = nil,
        subscriptionInfo: SubscriptionInfo? = nil,
        trialManager: TrialManager,
        subscriptionManager: SubscriptionManager,
        autoSelectFastest: Bool = true,
        onToggleConnection: @escaping @MainActor () -> Void,
        onRetry: @escaping @MainActor () -> Void,
        onStartTrial: @escaping @MainActor () -> Void,
        onSelectNode: @escaping @MainActor () -> Void,
        onImportSubscription: @escaping @MainActor () -> Void,
        onOpenSubscription: @escaping @MainActor () -> Void,
        onAutoSelectFastestChanged: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.status = status
        self.currentNodeName = currentNodeName
        self.currentNodeLatencyMs = currentNodeLatencyMs
        self.subscriptionInfo = subscriptionInfo
        _trialManager = ObservedObject(wrappedValue: trialManager)
        _subscriptionManager = ObservedObject(wrappedValue: subscriptionManager)
        self.autoSelectFastest = autoSelectFastest
        self.onToggleConnection = onToggleConnection
        self.onRetry = onRetry
        self.onStartTrial = onStartTrial
        self.onSelectNode = onSelectNode
        self.onImportSubscription = onImportSubscription
        self.onOpenSubscription = onOpenSubscription
        self.onAutoSelectFastestChanged = onAutoSelectFastestChanged
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                header
                connectButton
                if let reason = status.failureReason {
                    failureCard(reason: reason)
                }
                nodeCard
                if subscriptionManager.entitlement.isSubscribed {
                    subscriptionStatusCard
                } else {
                    trialCard
                }
                autoSelectCard
                entryButtons
                Text("隐私优先，不记录使用日志")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 4) {
            Text("路引 Introway")
                .font(.title2)
                .fontWeight(.bold)
            Text("智能分流工具 · 一键连接，自动选择最快节点")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - 大连接按钮（四态）

    private var connectButton: some View {
        Button(action: onToggleConnection) {
            VStack(spacing: 8) {
                Image(systemName: buttonIconName)
                    .font(.system(size: 44, weight: .semibold))
                Text(status.headlineText)
                    .font(.title3)
                    .fontWeight(.bold)
                Text(status.subheadlineText)
                    .font(.footnote)
                    .opacity(0.85)
            }
            .foregroundColor(.white)
            .frame(width: 200, height: 200)
            .background(Circle().fill(buttonColor))
            .shadow(color: buttonColor.opacity(0.35), radius: 16, x: 0, y: 8)
        }
        .buttonStyle(.plain)
        .disabled(status.isTransitioning)
        .accessibilityLabel(accessibilityLabelForButton)
    }

    private var buttonIconName: String {
        switch status {
        case .disconnected:
            return "power"
        case .connecting, .reasserting, .disconnecting:
            return "arrow.triangle.2.circlepath"
        case .connected:
            return "checkmark.shield.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    private var buttonColor: Color {
        switch status {
        case .disconnected:
            return .blue
        case .connecting, .reasserting, .disconnecting:
            return .orange
        case .connected:
            return .green
        case .failed:
            return .red
        }
    }

    private var accessibilityLabelForButton: String {
        switch status {
        case .disconnected:
            return "一键连接"
        case .connecting, .reasserting:
            return "连接中"
        case .connected:
            return "已连接，点按断开"
        case .disconnecting:
            return "断开中"
        case .failed:
            return "连接失败，点按重试"
        }
    }

    // MARK: - 失败卡片（人话原因 + 一键重试）

    private func failureCard(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("连接失败", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundColor(.red)
            Text(Self.humanFailureReason(reason))
                .font(.subheadline)
                .foregroundColor(.secondary)
            Button(action: onRetry) {
                Text("一键重试（自动换节点）")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    /// 把底层错误描述翻译成新手能懂的人话。
    /// 已是人话的文案（业务层映射过的）原样返回。
    public static func humanFailureReason(_ rawReason: String) -> String {
        let lowered = rawReason.lowercased()
        if lowered.contains("trial_exhausted") || rawReason.contains("试用已经用完") {
            return "这台设备的免费试用已经用完了，订阅后可继续使用自营节点；导入自备订阅不受影响。"
        }
        if lowered.contains("timeout") || lowered.contains("timed out") {
            return "连接超时，可能是当前网络不稳定。点一键重试，我们会自动换一条线路。"
        }
        if lowered.contains("not connected to the internet")
            || lowered.contains("network connection was lost")
            || lowered.contains("offline") {
            return "当前没有网络连接，请检查 Wi-Fi 或移动数据后重试。"
        }
        if lowered.contains("permission") || rawReason.contains("权限") {
            return "系统没有允许建立连接，请在弹窗中允许添加 VPN 配置后重试。"
        }
        if lowered.contains("invalid") && lowered.contains("config") {
            return "线路配置有问题，请重试；如果一直失败，导入的订阅可能已失效。"
        }
        if rawReason.contains("还没有可用的线路") {
            return rawReason
        }
        // 业务层已映射的中文人话直接展示；其余英文原文不展示给新手。
        let containsChinese = rawReason.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value)
        }
        if containsChinese {
            return rawReason
        }
        return "连接没有成功，点一键重试，我们会自动换一条线路。"
    }

    // MARK: - 当前节点

    private var nodeCard: some View {
        Button(action: onSelectNode) {
            HStack(spacing: 12) {
                Image(systemName: "globe.asia.australia.fill")
                    .font(.title3)
                    .foregroundColor(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前节点")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(currentNodeName ?? "自动选择")
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text(autoSelectFastest ? "自动选择 · 已为你挑最快的线路" : "手动选择节点")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let latency = currentNodeLatencyMs {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(latency) ms")
                            .font(.headline)
                            .foregroundColor(.primary)
                        Text("延迟")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(16)
            .background(cardBackground)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("当前节点，点按可更换")
    }

    // MARK: - 试用卡片

    private var trialCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("自营节点免费试用", systemImage: "timer")
                    .font(.headline)
                Spacer()
                Text("每台设备一次")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if trialManager.isExhausted {
                Text("试用已用完，自营节点已锁定。订阅后可继续使用；导入自备订阅不限量，不受影响。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Button(action: onOpenSubscription) {
                    Text("查看订阅套餐")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("试用剩余")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text(trialManager.remainingText)
                        .font(.title3)
                        .fontWeight(.bold)
                        .monospacedDigit()
                    Text("/ \(trialManager.totalText)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                    if trialManager.isCounting {
                        Text("计时中")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
                ProgressView(value: trialManager.remainingFraction)
                Text("连接自营节点时累计计时，断开暂停。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if trialManager.state.status == .notStarted {
                    Button(action: onStartTrial) {
                        Text("开始 15 分钟免费试用")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if let errorMessage = trialManager.lastErrorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: - 已订阅状态卡

    private var subscriptionStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(
                    "自营节点 · \(subscriptionManager.entitlement.displayName)",
                    systemImage: "checkmark.seal.fill"
                )
                .font(.headline)
                .foregroundColor(.green)
                Spacer()
                Text("使用中")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let info = subscriptionInfo, info.trafficQuotaBytes > 0 {
                ProgressView(value: info.trafficUsedFraction)
                Text(
                    "本月已用 \(Self.formatBytes(info.trafficUsedBytes))"
                        + "，共 \(Self.formatBytes(info.trafficQuotaBytes))"
                        + "，剩余 \(Self.formatBytes(info.trafficRemainingBytes))"
                )
                .font(.caption)
                .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.allowedUnits = [.useGB, .useMB]
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: - 自动选择开关

    private var autoSelectCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.fill")
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("自动选择最快节点")
                    .font(.headline)
                Text("默认开启，连接时自动挑延迟最低的线路")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { autoSelectFastest },
                set: { onAutoSelectFastestChanged($0) }
            ))
            .labelsHidden()
            .accessibilityLabel("自动选择最快节点")
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 入口按钮

    private var entryButtons: some View {
        VStack(spacing: 12) {
            Button(action: onImportSubscription) {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导入自备订阅")
                            .font(.headline)
                        Text("支持 sing-box 等订阅，不限量，已含在下载价内")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(16)
                .background(cardBackground)
            }
            .buttonStyle(.plain)

            Button(action: onOpenSubscription) {
                HStack {
                    Image(systemName: "star.fill")
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("订阅套餐")
                            .font(.headline)
                        Text(subscriptionEntrySubtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(16)
                .background(cardBackground)
            }
            .buttonStyle(.plain)
        }
    }

    private var subscriptionEntrySubtitle: String {
        if subscriptionManager.entitlement.isSubscribed {
            return "当前\(subscriptionManager.entitlement.displayName)，点按管理订阅"
        }
        // 建议价文案；实际价格以 App Store 显示为准，订阅页展示
        // Product.displayPrice，不在此写死为承诺价。
        return "基础版 $4.99/月起，高级版 $7.99/月，价格以 App Store 显示为准"
    }

    // MARK: - 通用样式

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground))
    }
}

// MARK: - 预览

#if DEBUG
struct IntrowayHomeView_Previews: PreviewProvider {
    @MainActor
    static var previews: some View {
        Group {
            IntrowayHomeView(
                status: .disconnected,
                currentNodeName: "日本 · 东京",
                currentNodeLatencyMs: 42,
                trialManager: TrialManager(backend: BackendClient()),
                subscriptionManager: SubscriptionManager(startListening: false),
                onToggleConnection: {},
                onRetry: {},
                onStartTrial: {},
                onSelectNode: {},
                onImportSubscription: {},
                onOpenSubscription: {}
            )
            .previewDisplayName("未连接")

            IntrowayHomeView(
                status: .failed("连接超时，可能是当前网络不稳定。"),
                currentNodeName: "日本 · 东京",
                trialManager: TrialManager(backend: BackendClient()),
                subscriptionManager: SubscriptionManager(startListening: false),
                onToggleConnection: {},
                onRetry: {},
                onStartTrial: {},
                onSelectNode: {},
                onImportSubscription: {},
                onOpenSubscription: {}
            )
            .previewDisplayName("连接失败")
        }
    }
}
#endif
