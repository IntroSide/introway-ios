//
//  SubscriptionManager.swift
//  路引 Introway — 业务层
//
//  StoreKit 2 自营节点订阅：基础版建议价 $4.99/月、高级版 $7.99/月
//  （实际价格以 App Store Connect 配置与用户所在地区显示为准，
//  UI 一律展示 Product.displayPrice，不写死金额）。
//  App 本体为 $2.99 付费下载（付费 App，非内购），不在本类处理。
//
//  权益判定：以 Transaction.currentEntitlements 为准
//  （已验证、未撤销、未过期的自动续订订阅）。
//  注意客户端判定只用于 UI 与本地功能开关；生产环境后端必须用
//  App Store Server API + Server Notifications V2 独立校验
//  originalTransactionId 后再下发自营节点配置，不信任客户端自报。
//
//  TODO(App Store Connect)：在 App Store Connect 建自动续订订阅组
//  与下列商品 ID 后联调（沙盒账号真机测试购买/续订/退款/恢复）；
//  商品未建时 loadProducts 返回空，UI 应提示「订阅暂未开放」
//  而不是报错。本地 StoreKit 配置文件（.storekit）可先行模拟。
//

import Combine
import Foundation
import StoreKit

/// 订阅商品 ID（占位，须与 App Store Connect 配置逐字一致）。
public enum IntrowayProductID {
    public static let basicMonthly = "com.introside.introway.basic.monthly"
    public static let basicYearly = "com.introside.introway.basic.yearly"
    public static let premiumMonthly = "com.introside.introway.premium.monthly"
    public static let premiumYearly = "com.introside.introway.premium.yearly"

    public static let all: [String] = [
        basicMonthly,
        basicYearly,
        premiumMonthly,
        premiumYearly,
    ]

    /// 商品对应的套餐档位；未知 ID 返回 nil。
    public static func plan(for productID: String) -> SubscriptionPlan? {
        switch productID {
        case basicMonthly, basicYearly:
            return .basic
        case premiumMonthly, premiumYearly:
            return .premium
        default:
            return nil
        }
    }
}

/// 本地权益状态（StoreKit 视角；后端 SubscriptionInfo 为另一视角，
/// 两者不一致时以更严格者为准决定自营节点可用性）。
public enum SubscriptionEntitlement: Equatable, Sendable {
    /// 无订阅（仅下载版：自备订阅 + 15 分钟试用）。
    case none
    case basic
    case premium

    public var plan: SubscriptionPlan {
        switch self {
        case .none: return .download
        case .basic: return .basic
        case .premium: return .premium
        }
    }

    public var isSubscribed: Bool { self != .none }

    public var displayName: String { plan.displayName }
}

@MainActor
public final class SubscriptionManager: ObservableObject {
    /// 已加载的订阅商品（按价格升序）。为空可能表示
    /// App Store Connect 尚未建商品或网络失败，见 lastErrorMessage。
    @Published public private(set) var products: [Product] = []

    /// 当前权益（最高档位）。
    @Published public private(set) var entitlement: SubscriptionEntitlement = .none

    /// 当前有效订阅的商品 ID 集合。
    @Published public private(set) var activeProductIDs: Set<String> = []

    @Published public private(set) var isLoadingProducts: Bool = false
    @Published public private(set) var isPurchasing: Bool = false

    /// 最近一次操作的人话错误（供 UI 提示），成功后清空。
    /// 用户主动取消购买不算错误，不写入此处。
    @Published public private(set) var lastErrorMessage: String?

    /// 交易验证通过后的回调：生产环境在此把 transactionID 上报后端
    /// （POST /iap/verify，后端用 App Store Server API 校验激活）。
    /// 当前后端 MVP 无此接口，默认 nil。单订阅者，由协调层设置。
    public var onTransactionVerified: ((UInt64) async -> Void)?

    private var updatesTask: Task<Void, Never>?

    /// 本类按 App 生命周期单例使用：init 即开始监听
    /// Transaction.updates（续订、退款、家庭共享变更等）。
    /// - Parameter startListening: 预览/测试可传 false。
    public init(startListening: Bool = true) {
        if startListening {
            startListeningForTransactions()
        }
    }

    deinit {
        updatesTask?.cancel()
    }

    /// 停止监听交易更新（一般不需要调用，App 生命周期内常驻）。
    public func stopListening() {
        updatesTask?.cancel()
        updatesTask = nil
    }

    // MARK: - 商品加载

    public func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        do {
            let loaded = try await Product.products(for: IntrowayProductID.all)
            products = loaded.sorted { $0.price < $1.price }
            if products.isEmpty {
                // 商品未在 App Store Connect 创建时走到这里；
                // 不是网络错误，文案与报错区分。
                lastErrorMessage = "订阅暂未开放，请稍后再来。"
            } else {
                lastErrorMessage = nil
            }
        } catch {
            lastErrorMessage = "订阅信息加载失败，请检查网络后重试。"
        }
    }

    /// 按档位取月付商品（订阅页默认展示月付）。
    public func monthlyProduct(for plan: SubscriptionPlan) -> Product? {
        let targetID: String
        switch plan {
        case .basic:
            targetID = IntrowayProductID.basicMonthly
        case .premium:
            targetID = IntrowayProductID.premiumMonthly
        case .download, .unknown(_):
            return nil
        }
        return products.first { $0.id == targetID }
    }

    // MARK: - 购买 / 恢复

    /// 购买指定商品。返回是否已获得权益；
    /// 用户取消或待处理（家长审批等）返回 false 且不报错。
    @discardableResult
    public func purchase(_ product: Product) async -> Bool {
        guard !isPurchasing else { return false }
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                await onTransactionVerified?(transaction.id)
                await transaction.finish()
                await refreshEntitlements()
                lastErrorMessage = nil
                return entitlement.isSubscribed
            case .userCancelled:
                return false
            case .pending:
                lastErrorMessage = "购买正在等待确认，确认后会自动开通。"
                return false
            @unknown default:
                lastErrorMessage = "购买未完成，请重试。"
                return false
            }
        } catch {
            lastErrorMessage = "购买失败，请重试。如已扣款，可点「恢复购买」。"
            return false
        }
    }

    /// 恢复购买：同步 App Store 交易后刷新权益
    /// （换机/重装后找回订阅的标准入口，订阅页必须提供）。
    @discardableResult
    public func restorePurchases() async -> Bool {
        do {
            try await AppStore.sync()
        } catch {
            lastErrorMessage = "恢复购买失败，请检查网络后重试。"
            return false
        }
        await refreshEntitlements()
        if entitlement.isSubscribed {
            lastErrorMessage = nil
            return true
        }
        lastErrorMessage = "没有找到可恢复的订阅。"
        return false
    }

    // MARK: - 权益刷新

    /// 从 Transaction.currentEntitlements 重算权益。
    /// App 启动、购买后、收到交易更新时调用。
    public func refreshEntitlements() async {
        var activeIDs: Set<String> = []
        var highest: SubscriptionEntitlement = .none

        for await result in Transaction.currentEntitlements {
            guard let transaction = try? checkVerified(result) else {
                continue
            }
            // 已退款/撤销的不算权益（currentEntitlements 理论上
            // 只给有效权益，这里再防御一层）。
            guard transaction.revocationDate == nil else { continue }
            if let expirationDate = transaction.expirationDate,
               expirationDate <= Date() {
                continue
            }
            guard IntrowayProductID.all.contains(transaction.productID) else {
                continue
            }
            activeIDs.insert(transaction.productID)
            switch IntrowayProductID.plan(for: transaction.productID) {
            case .premium:
                highest = .premium
            case .basic:
                if highest == .none {
                    highest = .basic
                }
            case .download, .unknown(_), .none:
                break
            }
        }

        activeProductIDs = activeIDs
        entitlement = highest
    }

    // MARK: - 交易监听

    private func startListeningForTransactions() {
        updatesTask?.cancel()
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                guard let transaction = try? self.checkVerified(result) else {
                    continue
                }
                await self.onTransactionVerified?(transaction.id)
                await transaction.finish()
                await self.refreshEntitlements()
            }
        }
    }

    /// 校验 StoreKit 签名；未通过验证的交易一律不授予权益。
    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value):
            return value
        case .unverified(_, let error):
            throw error
        }
    }
}
