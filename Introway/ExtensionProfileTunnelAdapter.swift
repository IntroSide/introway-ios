//
//  ExtensionProfileTunnelAdapter.swift
//  路引 Introway — 业务层（Introway 新增文件，2026-12-13）
//
//  IntrowayTunnelControlling 的真实实现，对接上游 sing-box-for-apple
//  固定 commit e2bc06de 的真实符号（逐项核对过源码，非猜测）：
//
//  - 隧道状态：Library/Network/ExtensionProfile.swift:14
//    `@MainActor @Perceptible public class ExtensionProfile`，
//    `status: NEVPNStatus`（:22），register() 内监听
//    NEVPNStatusDidChange 更新 status（:50-79）。本适配器不重复监听
//    系统通知，而是用 Perception 的 Perceptions 异步序列观察
//    environments.extensionProfile?.status 与 commandClient.groups
//    （上游同款用法：SFI/MainView.swift 的
//    `for await newState in Perceptions({ Self.currentButtonState(environments) })`、
//    ApplicationLibrary/Views/Groups/GroupListView.swift:44 的
//    `Perceptions({ environments.commandClient.groups })`）。
//  - 环境对象：Library/Network/ExtensionEnvironments.swift:186
//    `@MainActor @Perceptible public class ExtensionEnvironments`，
//    extensionProfile / extensionProfileLoading / emptyProfiles（:201-203）、
//    commandClient（:187，订阅 .log/.status/.groups/.clashMode）、
//    profileUpdate / selectedProfileUpdate（:214-215）、
//    reload()（:267）、connect()（:292，连接后启动 commandClient）。
//    实例由 SFI/Application.swift:10 以 @StateModel 创建并注入，
//    本适配器接收同一实例，不另建。
//  - 启停：ExtensionProfile.start() async throws（:180）、
//    stop() async throws（:284）、install()（:337，首次添加 VPN 配置）、
//    load()（:325）。start() 内部读 SharedPreferences.selectedProfileID
//    并要求对应 Profile 存在（:243-248），否则抛
//    "Missing selected profile"。
//  - Profile 管理：Library/Database/Profile.swift:7 Profile（GRDB Record）、
//    ProfileType.local/icloud/remote（:100-102）；
//    Library/Database/ProfileManager.swift:106 起
//    create/get/get(by:)/delete/update/list/nextID/uniqueName（均为
//    nonisolated static async throws）；当前选中配置 =
//    SharedPreferences.selectedProfileID（Library/Database/
//    SharedPreferences.swift:23，Preference<Int64>，get/set 见
//    SharedPreferences+Database.swift:18-33）。切换选中配置的上游
//    标准动作见 ApplicationLibrary/Views/Dashboard/Overview/
//    OverviewViewModel.swift:12-14（set + selectedProfileUpdate.send()）。
//  - 配置文件落盘：本地/远程 Profile 内容在 App Group 共享容器的
//    configs/config_<id>.json（ApplicationLibrary/Views/Profile/
//    NewProfileViewModel.swift:111-131、Library/Database/
//    Profile+Transferable.swift:130-152）；Profile.writeAsync /
//    readAsync 见 Library/Database/Profile+RW.swift:28-53；
//    写入前用 Libbox 的 checkConfig(_:) 校验（调用点：
//    NewProfileViewModel.swift:127/149、Library/Database/
//    Profile+Update.swift:13，均 import Libbox 后直接调用，
//    且在 BlockingIO.run 内执行）。BlockingIO / FilePath 见
//    Library/Shared/BlockingIO.swift、FilePath.swift（均为 public）。
//  - 分组/节点/延迟：Library/Network/CommandClient.swift:83
//    CommandClient（@Perceptible，非 @MainActor），groups:
//    [OutboundGroup]?（:117）；Library/Network/OutboundGroup.swift:4
//    OutboundGroup{tag,type,selected,selectable,items}、
//    OutboundGroupItem{tag,type,urlTestTime,urlTestDelay}（:35-62，
//    urlTestDelay 为毫秒，0 表示未测）。urltest 组（type == "urltest"）
//    的 selected 即当前自动选出的最快节点；selector 组（type ==
//    "selector"）的 selected 指向当前生效出站（可以是 urltest 组）。
//  - 切换出站/测速：CommandTarget.standaloneClient()
//    （Library/Network/CommandTarget.swift:54）返回 Libbox.CommandClient，
//    selectOutbound(groupTag, outboundTag) 与 urlTest(tag) 的上游
//    调用点见 ApplicationLibrary/Views/Groups/GroupListViewModel.swift:77、:123
//    （nonisolated 上下文直接调用，本适配器放进 BlockingIO 以免阻塞主线程）。
//
//  自动选择最快节点的生效机制：自营配置内含 urltest 组（后端模板
//  的 auto 组）且 selector 指向它时，内核按 urltest 结果自动切换；
//  本适配器的 applyAutoSelectFastest(_:) 在连接后把 selector 的
//  selected 切到 urltest 组（开）或切到 urltest 当前选中的具体节点
//  （关，即锁定当前节点）。配置里没有 urltest 组或没有指向它的
//  selector 时返回 false，开关不产生效果（不编造生效）。
//

import Combine
import Foundation
import Libbox
import Library
import NetworkExtension
import Perception

@MainActor
public final class ExtensionProfileTunnelAdapter: ObservableObject, IntrowayTunnelControlling {
    /// 自营节点 Profile 的保留名。用户自备配置请勿使用此名：
    /// installOwnedConfig 会按此名查找并覆盖其内容。
    public static let ownedProfileName = "路引自营节点"

    private static let ownedProfileIDDefaultsKey = "introway.ownedProfileID"

    private let environments: ExtensionEnvironments

    @Published public private(set) var status: IntrowayTunnelStatus = .disconnected
    @Published public private(set) var currentNodeName: String?
    @Published public private(set) var currentNodeLatencyMs: Int?
    /// 当前选中 Profile 的名称（未选中/无配置时为 nil）。
    @Published public private(set) var selectedProfileName: String?
    /// 是否存在任意 Profile（自营或自备）。不依赖
    /// environments.emptyProfiles（该值只在上游 Dashboard
    /// reload 时更新，用户没打开过 Dashboard 时不准），
    /// 以 ProfileManager.list() 实查为准。
    @Published public private(set) var hasAnyProfile = false
    /// 当前选中 Profile 是否为自营节点配置。
    @Published public private(set) var isSelectedProfileOwned = false

    public var onStatusChange: (@MainActor (IntrowayTunnelStatus) -> Void)?
    /// 节点名/延迟/选中配置信息变化回调（协调层镜像到首页）。
    public var onNodeChange: (@MainActor () -> Void)?

    /// 最近一次启动失败的人话原因。NEVPNStatus 本身没有失败态，
    /// 失败来自 start() 抛错或连接中途回落到 disconnected，
    /// 由本适配器合成 .failed，见 apply(_:)。
    private var lastFailureReason: String?
    private var observationTask: Task<Void, Never>?
    /// 本次启动尝试是否已真正连上过（区分「连接中失败」与正常断开）。
    private var startAttemptActive = false
    private var reachedConnected = false
    private var userRequestedStop = false

    public init(environments: ExtensionEnvironments) {
        self.environments = environments
    }

    deinit {
        observationTask?.cancel()
    }

    // MARK: - 状态观察

    /// 观察上游状态的快照。Equatable 使 Perceptions 只在
    /// 有意义的变化时产出新值。
    private struct Snapshot: Equatable {
        var vpnStatus: NEVPNStatus?
        var extensionProfileLoading: Bool
        var nodeName: String?
        var nodeLatencyMs: Int?
    }

    private static func snapshot(environments: ExtensionEnvironments) -> Snapshot {
        let node = currentNode(groups: environments.commandClient.groups)
        return Snapshot(
            vpnStatus: environments.extensionProfile?.status,
            extensionProfileLoading: environments.extensionProfileLoading,
            nodeName: node.name,
            nodeLatencyMs: node.latencyMs
        )
    }

    /// 开始观察上游状态（幂等）。协调层创建适配器后调用一次。
    public func startObserving() {
        guard observationTask == nil else { return }
        apply(Self.snapshot(environments: environments))
        let capturedEnvironments = environments
        observationTask = Task { [weak self] in
            for await snapshot in Perceptions({ Self.snapshot(environments: capturedEnvironments) }) {
                guard let self else { return }
                self.apply(snapshot)
            }
        }
    }

    private func apply(_ snapshot: Snapshot) {
        let nodeChanged = snapshot.nodeName != currentNodeName
            || snapshot.nodeLatencyMs != currentNodeLatencyMs
        currentNodeName = snapshot.nodeName
        currentNodeLatencyMs = snapshot.nodeLatencyMs
        if nodeChanged {
            onNodeChange?()
        }

        let mapped: IntrowayTunnelStatus
        switch snapshot.vpnStatus {
        case .connected:
            reachedConnected = true
            startAttemptActive = false
            lastFailureReason = nil
            mapped = .connected
            // 连接后确保 commandClient 在跑，groups（节点/延迟）才有数据；
            // 上游 ActiveDashboardView 在 status 变为已连接时同样调用。
            environments.connect()
        case .connecting:
            mapped = .connecting
        case .reasserting:
            mapped = .reasserting
        case .disconnecting:
            mapped = .disconnecting
        case .disconnected, .invalid, nil:
            // .invalid 表示 VPN 配置未启用/不存在，start() 内会
            // manager.isEnabled = true（ExtensionProfile.swift:190），
            // 对新手按「未连接」呈现而非报错。
            if startAttemptActive, !reachedConnected, !userRequestedStop, lastFailureReason == nil {
                // 点了连接却没连上就回落：合成失败态给重试入口。
                lastFailureReason = "连接没有成功，请重试；如果一直失败，线路可能已失效。"
            }
            startAttemptActive = false
            if let lastFailureReason {
                mapped = .failed(lastFailureReason)
            } else {
                mapped = .disconnected
            }
        @unknown default:
            mapped = .disconnected
        }
        setStatus(mapped)
    }

    private func setStatus(_ newStatus: IntrowayTunnelStatus) {
        guard newStatus != status else { return }
        status = newStatus
        onStatusChange?(newStatus)
    }

    /// 由协调层报告业务层失败（如试用用完、后端拉配置失败），
    /// 首页以四态中的「连接失败」呈现并给出重试。
    public func reportFailure(reason: String) {
        lastFailureReason = reason
        if case .connected = status {
            return
        }
        setStatus(.failed(reason))
    }

    // MARK: - 当前节点推导

    /// 从 commandClient.groups 推导当前生效节点与延迟。
    /// 优先 urltest 组的 selected（自动选优结果）；没有 urltest 组时
    /// 沿 selector 链跟随 selected 直到具体节点。
    /// 延迟取该节点在任意组中的 urlTestDelay（毫秒，0 视为未知）。
    static func currentNode(groups: [Library.OutboundGroup]?) -> (name: String?, latencyMs: Int?) {
        guard let groups, !groups.isEmpty else { return (nil, nil) }

        func latencyMs(forTag tag: String) -> Int? {
            for group in groups {
                if let item = group.items.first(where: { $0.tag == tag }),
                   item.urlTestDelay > 0 {
                    return Int(item.urlTestDelay)
                }
            }
            return nil
        }

        if let urlTestGroup = groups.first(where: { $0.type.lowercased() == "urltest" }),
           !urlTestGroup.selected.isEmpty {
            return (urlTestGroup.selected, latencyMs(forTag: urlTestGroup.selected))
        }

        // 优先选包含 urltest 组的 selector，其次任意 selector。
        let urlTestTags = Set(groups.filter { $0.type.lowercased() == "urltest" }.map(\.tag))
        var group = groups.first(where: { group in
            group.type.lowercased() == "selector"
                && group.items.contains(where: { urlTestTags.contains($0.tag) })
        }) ?? groups.first(where: { $0.type.lowercased() == "selector" })

        var visited: Set<String> = []
        while let current = group, !visited.contains(current.tag) {
            visited.insert(current.tag)
            let selected = current.selected
            guard !selected.isEmpty else { break }
            if let next = groups.first(where: { $0.tag == selected }) {
                group = next
                continue
            }
            return (selected, latencyMs(forTag: selected))
        }
        return (nil, nil)
    }

    // MARK: - Profile 信息

    private var ownedProfileID: Int64? {
        let stored = UserDefaults.standard.integer(forKey: Self.ownedProfileIDDefaultsKey)
        return stored > 0 ? Int64(stored) : nil
    }

    /// 实查 Profile 列表与当前选中项，刷新 hasAnyProfile /
    /// selectedProfileName / isSelectedProfileOwned。
    /// 选中项失效（被删）时按上游 DashboardViewModel.reload 的
    /// 同款逻辑回退到第一个 Profile 并写回 selectedProfileID。
    public func refreshProfileInfo() async {
        let profiles = (try? await ProfileManager.list()) ?? []
        hasAnyProfile = !profiles.isEmpty
        environments.emptyProfiles = profiles.isEmpty

        let selectedID = await SharedPreferences.selectedProfileID.get()
        var selected = profiles.first(where: { $0.id == selectedID })
        if selected == nil, let first = profiles.first {
            selected = first
            if let firstID = first.id {
                await SharedPreferences.selectedProfileID.set(firstID)
                environments.selectedProfileUpdate.send()
            }
        }
        selectedProfileName = selected?.name
        if let selected, let selectedIDValue = selected.id {
            isSelectedProfileOwned = selectedIDValue == ownedProfileID
                || selected.name == Self.ownedProfileName
        } else {
            isSelectedProfileOwned = false
        }
        onNodeChange?()
    }

    /// 全部 Profile 的 ID 集合（导入前后对比识别新导入配置用）。
    public func profileIDs() async -> Set<Int64> {
        let profiles = (try? await ProfileManager.list()) ?? []
        return Set(profiles.compactMap(\.id))
    }

    /// 把指定 Profile 设为当前选中（上游标准动作：
    /// 写 selectedProfileID + 发 selectedProfileUpdate）。
    public func selectProfile(id: Int64) async {
        await SharedPreferences.selectedProfileID.set(id)
        environments.selectedProfileUpdate.send()
        await refreshProfileInfo()
    }

    // MARK: - 自营配置下发

    /// 把后端下发的 sing-box 配置本体写入上游 Profile 机制并设为
    /// 当前选中配置。复用名为 ownedProfileName 的本地 Profile
    /// （存在则覆盖内容，不存在则按上游 NewProfileViewModel 的
    /// 同款路径新建 configs/config_<id>.json）。
    /// - Returns: 自营 Profile 的 ID。
    @discardableResult
    public func installOwnedConfig(configJSON: String) async throws -> Int64 {
        // 写入前用内核校验配置，坏配置不落盘、不切换选中项。
        do {
            try await BlockingIO.run {
                try checkConfig(configJSON)
            }
        } catch {
            let reason = "自营节点配置有问题，请重试。"
            reportFailure(reason: reason)
            throw IntrowayTunnelError.startFailed(reason)
        }

        let profile: Profile
        if let existing = try await ProfileManager.get(by: Self.ownedProfileName),
           existing.type == .local {
            try await existing.writeAsync(configJSON)
            profile = existing
        } else {
            if let existing = try await ProfileManager.get(by: Self.ownedProfileName) {
                // 同名但非本地类型（用户手动建的远程/iCloud 配置占用了
                // 保留名）：删除后按本地类型重建，保证 writeAsync 落点一致。
                try await ProfileManager.delete(existing)
            }
            let nextProfileID = try await ProfileManager.nextID()
            let relativePath = "configs/config_\(nextProfileID).json"
            let configDirectory = FilePath.sharedDirectory
                .appendingPathComponent("configs", isDirectory: true)
            let configURL = configDirectory
                .appendingPathComponent("config_\(nextProfileID).json")
            try await BlockingIO.run {
                try FileManager.default.createDirectory(
                    at: configDirectory,
                    withIntermediateDirectories: true
                )
                try configJSON.write(to: configURL, atomically: true, encoding: .utf8)
            }
            let created = Profile(
                name: Self.ownedProfileName,
                type: .local,
                path: relativePath
            )
            try await ProfileManager.create(created)
            profile = created
        }

        guard let profileID = profile.id else {
            let reason = "自营节点配置保存失败，请重试。"
            reportFailure(reason: reason)
            throw IntrowayTunnelError.startFailed(reason)
        }
        UserDefaults.standard.set(Int(profileID), forKey: Self.ownedProfileIDDefaultsKey)
        await SharedPreferences.selectedProfileID.set(profileID)
        environments.emptyProfiles = false
        environments.profileUpdate.send()
        environments.selectedProfileUpdate.send()
        await refreshProfileInfo()
        return profileID
    }

    // MARK: - 启停

    /// 确保 VPN 配置已安装并拿到 ExtensionProfile。
    /// 首次使用时 extensionProfile 为 nil，需先 install()
    /// （系统弹「添加 VPN 配置」授权框），再 reload() 取回
    /// （上游 DashboardView.swift:166-172 的 InstallProfileButton 同款流程）。
    private func ensureExtensionProfile() async throws -> ExtensionProfile {
        if let profile = environments.extensionProfile {
            return profile
        }
        await environments.reload()
        if let profile = environments.extensionProfile {
            return profile
        }
        try await ExtensionProfile.install()
        await environments.reload()
        guard let profile = environments.extensionProfile else {
            throw IntrowayTunnelError.startFailed(
                "系统没有允许添加 VPN 配置，请在弹窗中允许后重试。"
            )
        }
        return profile
    }

    public func start() async throws {
        lastFailureReason = nil
        userRequestedStop = false
        reachedConnected = false
        startAttemptActive = true
        apply(Self.snapshot(environments: environments))

        do {
            // start() 内部要求 selectedProfileID 对应 Profile 存在，
            // 先实查给出人话原因，而不是把 "Missing selected profile"
            // 英文原文抛给新手。
            let selectedID = await SharedPreferences.selectedProfileID.get()
            let selectedProfile = selectedID > 0
                ? try await ProfileManager.get(selectedID)
                : nil
            guard selectedProfile != nil else {
                throw IntrowayTunnelError.noProfileAvailable
            }
            let profile = try await ensureExtensionProfile()
            try await profile.start()
            environments.connect()
        } catch let error as IntrowayTunnelError {
            startAttemptActive = false
            reportFailure(reason: error.userFacingMessage)
            throw error
        } catch {
            startAttemptActive = false
            let reason = Self.humanReason(for: error)
            reportFailure(reason: reason)
            throw IntrowayTunnelError.startFailed(reason)
        }
    }

    public func stop() async {
        userRequestedStop = true
        startAttemptActive = false
        lastFailureReason = nil
        guard let profile = environments.extensionProfile else {
            setStatus(.disconnected)
            return
        }
        // stop() 抛错也以状态回落为准（协议约定不抛错）。
        try? await profile.stop()
        apply(Self.snapshot(environments: environments))
    }

    /// 把底层错误映射为新手人话。NEVPNErrorDomain 错误码：
    /// 1 configurationInvalid / 2 configurationDisabled /
    /// 3 connectionFailed / 4 configurationStale /
    /// 5 configurationReadWriteFailed（常见于用户拒绝授权）/
    /// 6 configurationUnknown。
    static func humanReason(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NEVPNErrorDomain {
            // 错误码字面量对应 NEVPNError.Code（见上方注释），
            // 避免依赖 Swift overlay 的具体嵌套形态。
            switch nsError.code {
            case 1, 6: // configurationInvalid / configurationUnknown
                return "线路配置有问题，请重试；如果一直失败，导入的订阅可能已失效。"
            case 2, 5: // configurationDisabled / configurationReadWriteFailed
                return "系统没有允许建立连接，请在弹窗中允许添加 VPN 配置后重试。"
            case 4: // configurationStale
                return "系统配置已变更，请重试。"
            case 3: // connectionFailed
                return "连接没有成功，请重试；如果一直失败，线路可能已失效。"
            default:
                break
            }
        }
        if nsError.domain == "ExtensionProfile",
           nsError.localizedDescription.contains("Missing selected profile") {
            return IntrowayTunnelError.noProfileAvailable.userFacingMessage
        }
        let description = nsError.localizedDescription
        let containsChinese = description.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value)
        }
        if containsChinese {
            return description
        }
        return "连接没有成功，请重试；如果一直失败，线路可能已失效。"
    }

    // MARK: - 自动选优 / 测速

    /// 应用「自动选择最快节点」开关（连接中才有效）。
    /// 开：把指向 urltest 组的 selector 切到 urltest 组；
    /// 关：把 selector 从 urltest 组切到其当前选中的具体节点（锁定）。
    /// - Returns: 配置里存在 urltest 组及指向它的 selector 时为 true；
    ///   未连接、groups 未加载或配置无 urltest 组时为 false（无效果）。
    @discardableResult
    public func applyAutoSelectFastest(_ enabled: Bool) async -> Bool {
        guard status.isConnected || status == .connecting,
              let groups = environments.commandClient.groups,
              !groups.isEmpty,
              let urlTestGroup = groups.first(where: { $0.type.lowercased() == "urltest" })
        else {
            return false
        }
        let selectors = groups.filter { group in
            group.type.lowercased() == "selector"
                && group.items.contains(where: { $0.tag == urlTestGroup.tag })
        }
        guard !selectors.isEmpty else { return false }

        let targetTag: String
        if enabled {
            targetTag = urlTestGroup.tag
        } else {
            // 关：仅当 selector 当前指向 urltest 组时才锁定到当前节点，
            // 不覆盖用户手动选的节点。
            guard !urlTestGroup.selected.isEmpty else { return false }
            targetTag = urlTestGroup.selected
        }

        for selector in selectors {
            let needsSwitch = enabled
                ? selector.selected != targetTag
                : selector.selected == urlTestGroup.tag
            guard needsSwitch else { continue }
            let groupTag = selector.tag
            do {
                try await BlockingIO.run {
                    try CommandTarget.standaloneClient().selectOutbound(groupTag, targetTag)
                }
            } catch {
                return false
            }
        }
        return true
    }

    /// 对 urltest 组触发一次测速（重试/换节点时用）。
    /// 未连接或无 urltest 组时无效果。
    public func performURLTest() async {
        guard let groups = environments.commandClient.groups,
              let urlTestGroup = groups.first(where: { $0.type.lowercased() == "urltest" })
        else {
            return
        }
        let tag = urlTestGroup.tag
        try? await BlockingIO.run {
            try CommandTarget.standaloneClient().urlTest(tag)
        }
    }
}
