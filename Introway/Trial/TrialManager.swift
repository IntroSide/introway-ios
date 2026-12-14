//
//  TrialManager.swift
//  路引 Introway — 业务层
//
//  自营节点免费试用：每台设备一次、累计 15 分钟、连接时计时、
//  断开暂停，用完锁定自营节点（自备订阅导入不受影响）。
//
//  计时与上报：
//  - 连接自营节点且无有效订阅时开始计时；本地每秒递减剩余秒数
//    驱动倒计时 UI；每满 60 秒向后端 POST /v1/trial/consume 上报
//    1 分钟；断开时把不满 1 分钟的尾巴按小数分钟上报，
//    保证累计口径不丢不重。
//  - 上报失败不丢账：未上报分钟数留在 pendingReportMinutes，
//    下一分钟或下次连接时重试；本地倒计时照常走，到期照常锁定，
//    不因网络问题让用户无限试用。
//  - 后端是试用额度的最终裁决者：本地状态与后端不一致时
//    以后端为准（refresh / start 的返回会覆盖本地）。
//
//  设备标识与防重复：
//  - device_id 兜底用 IDFV（identifierForVendor）；IDFV 取不到时
//    生成随机 UUID 存 UserDefaults。IDFV 在同厂商 App 全部卸载后
//    会变化，单独靠它防不住卸载重装重复试用。
//  - 主防线是 DeviceCheck：本类负责获取 DCDevice token
//    （generateToken），生产环境应把 token 交后端，由后端调用
//    Apple DeviceCheck API 校验并读写每设备 2 个 bit
//    （卸载重装仍保留）。当前后端 MVP 尚无接收 token 的接口，
//    token 只保存在本地 lastDeviceCheckToken 待接入；
//    切记不要把 token 本身当 device_id（token 不保证稳定、
//    且含敏感校验语义）。
//  - 辅防线（账号维度）待登录流程就绪后在后端叠加。
//

import Combine
import DeviceCheck
import Foundation
import UIKit

@MainActor
public final class TrialManager: ObservableObject {
    /// 试用总额（分钟）。以服务端返回为准，此为本地初始值。
    public static let totalTrialMinutes: Double = 15

    /// 后端确认的试用状态。
    @Published public private(set) var state: TrialState

    /// 本地倒计时剩余秒数（连接计时中每秒递减；
    /// 未计时时与 state.remainingSeconds 一致）。
    @Published public private(set) var remainingSeconds: TimeInterval

    /// 是否正在累计计时（已连接自营节点且靠试用额度使用）。
    @Published public private(set) var isCounting: Bool = false

    /// 最近一次操作的人话错误（供 UI 提示），成功后清空。
    @Published public private(set) var lastErrorMessage: String?

    /// 最近一次获取的 DeviceCheck token（base64）。
    /// 待后端提供校验接口后随试用请求上送；当前仅本地保存。
    @Published public private(set) var lastDeviceCheckTokenBase64: String?

    /// 试用到期锁定回调：协调层应在此断开自营节点连接
    /// 并引导订阅。单订阅者，由 App 协调层设置。
    public var onTrialExhausted: (@MainActor () -> Void)?

    /// 本设备试用标识（IDFV 兜底，见文件头说明）。
    public let deviceID: String

    private let backend: BackendClient

    /// 已计时但尚未成功上报后端的分钟数。
    private var pendingReportMinutes: Double = 0
    /// 本次计时会话中已累计的秒数（用于凑满 60 秒上报）。
    private var unreportedSeconds: TimeInterval = 0
    private var tickTask: Task<Void, Never>?
    private var lastTickDate: Date?

    /// - Parameters:
    ///   - backend: 后端客户端。
    ///   - deviceID: 显式指定设备标识（测试/联调）；nil 时用 IDFV 兜底生成。
    ///   - initialState: 初始状态（预览/测试注入）；nil 时用占位状态，
    ///     真实状态需调用 refresh() 向后端查询。
    public init(
        backend: BackendClient,
        deviceID: String? = nil,
        initialState: TrialState? = nil
    ) {
        self.backend = backend
        let resolvedDeviceID = deviceID ?? Self.fallbackDeviceID()
        self.deviceID = resolvedDeviceID
        let resolvedState = initialState ?? .placeholder(deviceID: resolvedDeviceID)
        self.state = resolvedState
        self.remainingSeconds = resolvedState.remainingSeconds
    }

    deinit {
        tickTask?.cancel()
    }

    // MARK: - 派生状态

    /// 试用是否已用完（自营节点应锁定）。
    public var isExhausted: Bool {
        state.isExhausted || (state.status != .notStarted && remainingSeconds <= 0)
    }

    /// 是否还能靠试用使用自营节点。
    public var canUseTrial: Bool {
        !isExhausted && remainingSeconds > 0
    }

    /// 倒计时展示文案，如 14:32。
    public var remainingText: String {
        Self.formatMinutesSeconds(remainingSeconds)
    }

    /// 总额展示文案，如 15:00。
    public var totalText: String {
        Self.formatMinutesSeconds(state.trialTotalMinutes * 60)
    }

    /// 剩余占比 0...1（进度条用）。
    public var remainingFraction: Double {
        let total = state.trialTotalMinutes * 60
        guard total > 0 else { return 0 }
        return min(max(remainingSeconds / total, 0), 1)
    }

    public static func formatMinutesSeconds(_ seconds: TimeInterval) -> String {
        let clamped = max(Int(seconds.rounded()), 0)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    // MARK: - 后端同步

    /// 向后端查询试用状态并覆盖本地（计时中不覆盖倒计时，
    /// 只更新状态与锁定判断，避免倒计时跳动）。
    public func refresh() async {
        do {
            let remote = try await backend.fetchTrialState(deviceID: deviceID)
            applyRemoteState(remote)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = Self.userFacingMessage(for: error)
        }
    }

    /// 开始试用（未开始时调用；已在试用中后端幂等返回）。
    /// 已用完时后端返回 409 trial_exhausted，本方法置锁定状态并返回 false。
    /// - Returns: 是否可以进入试用连接。
    @discardableResult
    public func startTrialIfNeeded() async -> Bool {
        if isExhausted {
            return false
        }
        if state.status == .active {
            return canUseTrial
        }
        do {
            let remote = try await backend.startTrial(deviceID: deviceID)
            applyRemoteState(remote)
            lastErrorMessage = nil
            return canUseTrial
        } catch let error as BackendClientError where error.isTrialExhausted {
            markExhausted()
            lastErrorMessage = error.userFacingMessage
            return false
        } catch {
            lastErrorMessage = Self.userFacingMessage(for: error)
            return false
        }
    }

    // MARK: - 计时控制（由协调层按连接状态调用）

    /// 连接已建立时调用。
    /// - Parameters:
    ///   - isUsingOwnedNodes: 本次连接走的是否为自营节点
    ///     （自备订阅连接不消耗试用）。
    ///   - hasActiveSubscription: 是否有有效自营节点订阅
    ///     （有订阅不消耗试用）。
    /// 仅当「自营节点 + 无订阅」时开始累计计时；
    /// 调用前应先 startTrialIfNeeded() 确保后端已记录试用开始。
    public func connectionDidStart(isUsingOwnedNodes: Bool, hasActiveSubscription: Bool) {
        guard isUsingOwnedNodes, !hasActiveSubscription else { return }
        guard canUseTrial, !isCounting else { return }
        isCounting = true
        lastTickDate = Date()
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.tick()
            }
        }
    }

    /// 连接断开（或切换到自备订阅/订阅生效）时调用：
    /// 停止计时，并把未上报的尾巴分钟数上报后端。
    public func connectionDidStop() async {
        guard isCounting else { return }
        isCounting = false
        tickTask?.cancel()
        tickTask = nil
        accumulateElapsedSinceLastTick()
        // 不满 1 分钟的尾巴也计入待上报（小数分钟），累计口径不丢。
        if unreportedSeconds > 0 {
            pendingReportMinutes += unreportedSeconds / 60
            unreportedSeconds = 0
        }
        await flushPendingReport()
    }

    // MARK: - DeviceCheck

    /// 获取 DeviceCheck token 并保存在 lastDeviceCheckTokenBase64。
    /// 模拟器/不支持的设备返回 nil。生产接入时把 token 交后端校验
    /// （后端需 Apple 开发者账号的 DeviceCheck 密钥），
    /// 并在试用开始/用完时读写设备 bit 防卸载重装重复试用。
    /// TODO(真机联调)：后端增加接收 token 的接口后，在
    /// startTrialIfNeeded / refresh 前调用本方法并随请求上送。
    @discardableResult
    public func prepareDeviceCheckToken() async -> String? {
        guard DCDevice.current.isSupported else {
            return nil
        }
        do {
            let tokenData: Data = try await withCheckedThrowingContinuation { continuation in
                DCDevice.current.generateToken { data, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "Introway.DeviceCheck",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "DeviceCheck 未返回 token"]
                            )
                        )
                    }
                }
            }
            let base64 = tokenData.base64EncodedString()
            lastDeviceCheckTokenBase64 = base64
            return base64
        } catch {
            // DeviceCheck 失败不阻断试用（IDFV 兜底仍在），
            // 只记录，不向用户报错。
            return nil
        }
    }

    // MARK: - 内部计时

    private func tick() async {
        guard isCounting else { return }
        accumulateElapsedSinceLastTick()

        if remainingSeconds <= 0 {
            remainingSeconds = 0
            // 到期：先把尾巴上报，再锁定并通知协调层断开。
            if unreportedSeconds > 0 {
                pendingReportMinutes += unreportedSeconds / 60
                unreportedSeconds = 0
            }
            isCounting = false
            tickTask?.cancel()
            tickTask = nil
            await flushPendingReport()
            markExhausted()
            onTrialExhausted?()
            return
        }

        if unreportedSeconds >= 60 {
            let wholeMinutes = (unreportedSeconds / 60).rounded(.down)
            pendingReportMinutes += wholeMinutes
            unreportedSeconds -= wholeMinutes * 60
            await flushPendingReport()
        }
    }

    /// 按真实流逝时间扣减倒计时（App 切后台时 Timer/Task 会被挂起，
    /// 回到前台后按时间差一次补扣，避免后台期间免费使用；
    /// 隧道在后台的实际连接时长以后端 consume 累计为准，
    /// 此处补扣上限为剩余秒数）。
    private func accumulateElapsedSinceLastTick() {
        let now = Date()
        guard let lastTickDate else {
            self.lastTickDate = now
            return
        }
        let elapsed = max(now.timeIntervalSince(lastTickDate), 0)
        self.lastTickDate = now
        let deducted = min(elapsed, remainingSeconds)
        remainingSeconds -= deducted
        unreportedSeconds += deducted
    }

    /// 把待上报分钟数发给后端；失败保留待下次重试。
    private func flushPendingReport() async {
        guard pendingReportMinutes > 0 else { return }
        var didRetryAfterStart = false
        // 后端校验 minutes 范围 (0, 15]，分批发送。
        while pendingReportMinutes > 0 {
            let chunk = min(pendingReportMinutes, Self.totalTrialMinutes)
            do {
                let remote = try await backend.consumeTrial(
                    deviceID: deviceID,
                    minutes: chunk
                )
                pendingReportMinutes -= chunk
                // 计时中不覆盖本地倒计时（本地已按秒扣减，
                // 后端只扣到已上报部分，覆盖会让倒计时回跳）；
                // 只同步状态与锁定判断。
                state = remote
                if remote.isExhausted, !isCounting {
                    remainingSeconds = 0
                }
                lastErrorMessage = nil
            } catch let error as BackendClientError
                where error.serverCode == BackendErrorCode.trialNotStarted {
                // 后端无试用记录（异常情况）：先补 start 再重试一次，
                // 避免待上报分钟数永久卡住；只重试一次防死循环。
                guard !didRetryAfterStart else {
                    lastErrorMessage = error.userFacingMessage
                    return
                }
                didRetryAfterStart = true
                do {
                    _ = try await backend.startTrial(deviceID: deviceID)
                    continue
                } catch {
                    lastErrorMessage = Self.userFacingMessage(for: error)
                    return
                }
            } catch {
                lastErrorMessage = Self.userFacingMessage(for: error)
                return
            }
        }
    }

    private func applyRemoteState(_ remote: TrialState) {
        state = remote
        if !isCounting {
            remainingSeconds = remote.remainingSeconds
            // 本地未上报的尾巴（上次上报失败）应从剩余中扣除，
            // 避免刷新后把已用时间加回来。
            if pendingReportMinutes > 0 {
                remainingSeconds = max(remainingSeconds - pendingReportMinutes * 60, 0)
            }
        }
        if remote.isExhausted {
            remainingSeconds = 0
        }
    }

    private func markExhausted() {
        remainingSeconds = 0
        state = TrialState(
            deviceID: state.deviceID,
            status: .exhausted,
            trialTotalMinutes: state.trialTotalMinutes,
            usedMinutes: state.trialTotalMinutes,
            remainingMinutes: 0,
            startedAt: state.startedAt,
            exhaustedAt: state.exhaustedAt ?? Date()
        )
    }

    private static func userFacingMessage(for error: Error) -> String {
        if let backendError = error as? BackendClientError {
            return backendError.userFacingMessage
        }
        return "网络连接不上，请检查网络后重试。"
    }

    // MARK: - 设备标识兜底

    private static let fallbackDeviceIDDefaultsKey = "introway.trial.fallbackDeviceID"

    /// IDFV 优先；取不到时生成随机 UUID 并持久化到 UserDefaults。
    /// 注意：两者都防不住卸载重装（IDFV 在同厂商 App 全卸后变化、
    /// UserDefaults 随卸载清除），防重复主防线是 DeviceCheck，
    /// 见文件头说明。
    private static func fallbackDeviceID() -> String {
        if let idfv = UIDevice.current.identifierForVendor?.uuidString {
            return "ios-" + idfv.lowercased()
        }
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: fallbackDeviceIDDefaultsKey) {
            return stored
        }
        let generated = "ios-" + UUID().uuidString.lowercased()
        defaults.set(generated, forKey: fallbackDeviceIDDefaultsKey)
        return generated
    }
}
