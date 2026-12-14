//
//  IntrowayHomeContainerView.swift
//  路引 Introway — 业务层（Introway 新增文件，2026-12-13）
//
//  新手首页的协调层：把 ExtensionProfileTunnelAdapter（真实隧道状态）、
//  BackendClient（自营配置下发）、TrialManager（15 分钟试用计时）、
//  SubscriptionManager（StoreKit 权益）接成一条连接流程，
//  再把状态喂给纯展示的 IntrowayHomeView。
//
//  连接决策（点「一键连接」时）：
//  1. 当前选中自备订阅 Profile → 直接启动它，不消耗试用、
//     不请求后端（付费下载含不限量自备导入）。
//  2. 无 Profile 或选中自营 Profile，且有 StoreKit 订阅权益 →
//     GET /v1/config 拉自营配置 → installOwnedConfig 写入上游
//     Profile 并设为选中 → 启动。后端拉取失败但本地已有自营
//     Profile 时回退启动本地配置（可能稍旧，但不断线）。
//  3. 无订阅 → 先 startTrialIfNeeded（后端记录试用开始，
//     用完返回 trial_exhausted）→ 拉配置 → 启动 →
//     连接成功后开始试用计时；断开/失败停止计时并上报尾巴。
//  试用到期回调（onTrialExhausted）在自营连接时断开隧道。
//
//  入口接线（均为上游真实视图，public init 已核对）：
//  - 导入自备订阅：ApplicationLibrary NewProfileMenuView
//    （Views/Profile/NewProfileMenuView.swift:25 public init(onComplete:)），
//    导入后自动把新 Profile 设为选中；
//  - 节点选择：GroupsSheetContent（Views/Abstract/
//    NavigationSheetContent.swift:35，内含 GroupListView 分组/测速）；
//  - 高级（上游 Dashboard）：DashboardView（Views/Dashboard/
//    DashboardView.swift:22 public init()），Profile 管理/日志等
//    上游功能从这里进，不删不藏；
//  - 订阅套餐：IntrowaySubscriptionView（本目录上级 Subscription/）。
//  上述视图都依赖 @EnvironmentModel ExtensionEnvironments，
//  sheet 内显式 .environmentModel(environments) 传入同一实例。
//

import ApplicationLibrary
import Combine
import Foundation
import Library
import SwiftUI

@MainActor
public final class IntrowayCoordinator: ObservableObject {
    public let trialManager: TrialManager
    public let subscriptionManager: SubscriptionManager
    public let adapter: ExtensionProfileTunnelAdapter

    @Published public private(set) var status: IntrowayTunnelStatus = .disconnected
    @Published public private(set) var currentNodeName: String?
    @Published public private(set) var currentNodeLatencyMs: Int?
    @Published public private(set) var subscriptionInfo: SubscriptionInfo?
    @Published public private(set) var autoSelectFastest: Bool
    @Published public private(set) var isBusy = false

    private let backend: BackendClient
    private static let autoSelectDefaultsKey = "introway.autoSelectFastest"

    /// 本次连接走的是否为自营节点（试用计时与到期断开的依据）。
    private var connectionIsOwned = false
    private var autoSelectAppliedForConnection = false
    private var autoSelectApplyInFlight = false
    /// 导入订阅前已存在的 Profile ID，导入后对比出新配置并自动选中。
    private var profileIDsBeforeImport: Set<Int64> = []

    public init(environments: ExtensionEnvironments) {
        let backend = BackendClient()
        self.backend = backend
        trialManager = TrialManager(backend: backend)
        subscriptionManager = SubscriptionManager()
        adapter = ExtensionProfileTunnelAdapter(environments: environments)
        autoSelectFastest = UserDefaults.standard
            .object(forKey: Self.autoSelectDefaultsKey) as? Bool ?? true

        adapter.onStatusChange = { [weak self] newStatus in
            self?.handleStatusChange(newStatus)
        }
        adapter.onNodeChange = { [weak self] in
            self?.mirrorAdapter()
            self?.applyAutoSelectIfNeeded()
        }
        trialManager.onTrialExhausted = { [weak self] in
            guard let self, self.connectionIsOwned else { return }
            Task { await self.adapter.stop() }
        }
        adapter.startObserving()
        mirrorAdapter()
    }

    /// 首页出现时刷新真实状态：选中配置、StoreKit 权益。
    /// 试用状态不在此主动向后端查询（后端未部署时避免首页
    /// 一打开就报网络错误）；点连接/开始试用时由
    /// startTrialIfNeeded 同步后端裁决。
    public func onAppear() {
        Task {
            await adapter.refreshProfileInfo()
            await subscriptionManager.refreshEntitlements()
            if status.isConnected {
                // App 启动时隧道已在跑（上次连接未断）：
                // 按当前选中配置判断是否自营，试用计时随之接续。
                connectionIsOwned = adapter.isSelectedProfileOwned
                if connectionIsOwned {
                    trialManager.connectionDidStart(
                        isUsingOwnedNodes: true,
                        hasActiveSubscription: subscriptionManager.entitlement.isSubscribed
                    )
                }
            }
            await refreshSubscriptionInfo()
        }
    }

    private func mirrorAdapter() {
        status = adapter.status
        currentNodeName = adapter.currentNodeName
        currentNodeLatencyMs = adapter.currentNodeLatencyMs
    }

    private func handleStatusChange(_ newStatus: IntrowayTunnelStatus) {
        mirrorAdapter()
        switch newStatus {
        case .connected:
            if connectionIsOwned {
                trialManager.connectionDidStart(
                    isUsingOwnedNodes: true,
                    hasActiveSubscription: subscriptionManager.entitlement.isSubscribed
                )
            }
            applyAutoSelectIfNeeded()
            Task { await refreshSubscriptionInfo() }
        case .disconnected, .failed:
            autoSelectAppliedForConnection = false
            Task { await trialManager.connectionDidStop() }
        case .connecting, .reasserting, .disconnecting:
            break
        }
    }

    private func refreshSubscriptionInfo() async {
        guard subscriptionManager.entitlement.isSubscribed else {
            subscriptionInfo = nil
            return
        }
        subscriptionInfo = try? await backend.fetchSubscription()
    }

    // MARK: - 连接流程

    public func toggleConnection() {
        switch status {
        case .connected:
            Task { await adapter.stop() }
        case .connecting, .reasserting, .disconnecting:
            break
        case .disconnected, .failed:
            Task { await connect(forceOwned: false) }
        }
    }

    /// 失败卡片「一键重试（自动换节点）」：自营连接重新拉配置
    /// （拿到最新节点集）再启动，连接后对 urltest 组测速换最快；
    /// 自备订阅直接重启并测速。
    public func retry() {
        Task {
            let forceOwned = connectionIsOwned
                || !adapter.hasAnyProfile
                || adapter.isSelectedProfileOwned
            await connect(forceOwned: forceOwned)
            if status.isConnected {
                await adapter.performURLTest()
            }
        }
    }

    /// 试用卡片「开始 15 分钟免费试用」：强制走自营节点。
    public func startTrial() {
        Task { await connect(forceOwned: true) }
    }

    public func connect(forceOwned: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        await adapter.refreshProfileInfo()
        await subscriptionManager.refreshEntitlements()
        let entitled = subscriptionManager.entitlement.isSubscribed

        // 自备订阅路径：选中了非自营 Profile 且未强制自营。
        if !forceOwned, adapter.hasAnyProfile, !adapter.isSelectedProfileOwned {
            connectionIsOwned = false
            try? await adapter.start()
            return
        }

        // 自营路径：有订阅权益，或靠 15 分钟试用。
        if !entitled {
            await trialManager.prepareDeviceCheckToken()
            guard await trialManager.startTrialIfNeeded() else {
                adapter.reportFailure(
                    reason: trialManager.lastErrorMessage
                        ?? "这台设备的免费试用已经用完了，订阅后可继续使用自营节点；导入自备订阅不受影响。"
                )
                return
            }
        }
        connectionIsOwned = true
        do {
            let envelope = try await backend.fetchConfig()
            guard !envelope.isExpired else {
                adapter.reportFailure(reason: "自营节点配置已过期，请重试。")
                return
            }
            let configJSON = String(decoding: try envelope.configJSONData(), as: UTF8.self)
            try await adapter.installOwnedConfig(configJSON: configJSON)
            try await adapter.start()
        } catch let error as BackendClientError {
            // 后端暂时拉不到配置：本地已有自营 Profile 时回退启动它，
            // 没有才把人话原因报给首页失败卡片。
            if adapter.hasAnyProfile, adapter.isSelectedProfileOwned {
                try? await adapter.start()
            } else {
                connectionIsOwned = false
                adapter.reportFailure(reason: error.userFacingMessage)
            }
        } catch let error as IntrowayTunnelError {
            // installOwnedConfig / start 已把失败态置好。
            _ = error
        } catch {
            connectionIsOwned = false
            adapter.reportFailure(reason: "连接没有成功，请重试。")
        }
    }

    // MARK: - 自动选择最快

    public func setAutoSelectFastest(_ enabled: Bool) {
        autoSelectFastest = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoSelectDefaultsKey)
        autoSelectAppliedForConnection = false
        applyAutoSelectIfNeeded()
    }

    private func applyAutoSelectIfNeeded() {
        guard status.isConnected,
              !autoSelectAppliedForConnection,
              !autoSelectApplyInFlight
        else {
            return
        }
        autoSelectApplyInFlight = true
        Task {
            let applied = await adapter.applyAutoSelectFastest(autoSelectFastest)
            autoSelectApplyInFlight = false
            // groups 未加载/配置无 urltest 组时 applied 为 false，
            // 保持未应用状态，节点数据到达（onNodeChange）时再试。
            autoSelectAppliedForConnection = applied
        }
    }

    // MARK: - 导入自备订阅

    public func beginImport() {
        Task {
            profileIDsBeforeImport = await adapter.profileIDs()
        }
    }

    /// 导入 sheet 关闭后：新导入的 Profile 自动设为选中，
    /// 首页下一次点连接直接走自备订阅。
    public func finishImport() {
        Task {
            let currentIDs = await adapter.profileIDs()
            let newIDs = currentIDs.subtracting(profileIDsBeforeImport)
            if let newID = newIDs.max() {
                await adapter.selectProfile(id: newID)
            } else {
                await adapter.refreshProfileInfo()
            }
        }
    }
}

/// 新手首页容器：持有协调层，挂载上游导入/分组/Dashboard 入口。
/// 由 SFI/MainView.swift 在 dashboard 页位置挂载（Introway 修改，
/// 见该文件注释），environments 为 App 注入的同一实例。
@MainActor
public struct IntrowayHomeContainerView: View {
    private let environments: ExtensionEnvironments
    @StateObject private var coordinator: IntrowayCoordinator

    @State private var showImport = false
    @State private var showSubscription = false
    @State private var showGroups = false
    @State private var showDashboard = false

    public init(environments: ExtensionEnvironments) {
        self.environments = environments
        _coordinator = StateObject(wrappedValue: IntrowayCoordinator(environments: environments))
    }

    public var body: some View {
        IntrowayHomeView(
            status: coordinator.status,
            currentNodeName: coordinator.currentNodeName,
            currentNodeLatencyMs: coordinator.currentNodeLatencyMs,
            subscriptionInfo: coordinator.subscriptionInfo,
            trialManager: coordinator.trialManager,
            subscriptionManager: coordinator.subscriptionManager,
            autoSelectFastest: coordinator.autoSelectFastest,
            onToggleConnection: { coordinator.toggleConnection() },
            onRetry: { coordinator.retry() },
            onStartTrial: { coordinator.startTrial() },
            onSelectNode: { showGroups = true },
            onImportSubscription: {
                coordinator.beginImport()
                showImport = true
            },
            onOpenSubscription: { showSubscription = true },
            onAutoSelectFastestChanged: { coordinator.setAutoSelectFastest($0) }
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("高级") {
                    showDashboard = true
                }
            }
        }
        .onAppear {
            coordinator.onAppear()
        }
        .sheet(isPresented: $showImport, onDismiss: { coordinator.finishImport() }) {
            NavigationStackCompat {
                NewProfileMenuView()
                    .environmentModel(environments)
            }
        }
        .sheet(isPresented: $showGroups) {
            GroupsSheetContent()
                .environmentModel(environments)
        }
        .sheet(isPresented: $showSubscription) {
            IntrowaySubscriptionView(subscriptionManager: coordinator.subscriptionManager)
        }
        .sheet(isPresented: $showDashboard, onDismiss: { coordinator.onAppear() }) {
            NavigationStackCompat {
                DashboardView()
                    .environmentModel(environments)
                    .navigationTitle("高级")
            }
        }
    }
}
