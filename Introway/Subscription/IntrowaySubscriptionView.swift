//
//  IntrowaySubscriptionView.swift
//  路引 Introway — 业务层（Introway 新增文件，2026-12-13）
//
//  自营节点订阅页：展示 StoreKit 商品（价格一律用
//  Product.displayPrice，不写死金额）、购买与恢复购买。
//  商品未在 App Store Connect 创建时 loadProducts 返回空，
//  本页显示「订阅暂未开放」，不报错、不假装可买。
//  权益判定与交易监听在 SubscriptionManager。
//

import StoreKit
import SwiftUI

@MainActor
public struct IntrowaySubscriptionView: View {
    @ObservedObject private var subscriptionManager: SubscriptionManager
    @Environment(\.dismiss) private var dismiss

    public init(subscriptionManager: SubscriptionManager) {
        _subscriptionManager = ObservedObject(wrappedValue: subscriptionManager)
    }

    public var body: some View {
        NavigationView {
            List {
                Section {
                    if subscriptionManager.entitlement.isSubscribed {
                        Label(
                            "当前套餐：\(subscriptionManager.entitlement.displayName)",
                            systemImage: "checkmark.seal.fill"
                        )
                        .foregroundColor(.green)
                    } else {
                        Text("订阅后可使用自营节点，不限时连接。导入自备订阅已含在下载价内，不受影响。")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("自营节点订阅")) {
                    if subscriptionManager.isLoadingProducts {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("正在加载订阅信息…")
                                .foregroundColor(.secondary)
                        }
                    } else if subscriptionManager.products.isEmpty {
                        Text("订阅暂未开放，请稍后再来。")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(subscriptionManager.products, id: \.id) { product in
                            productRow(product)
                        }
                    }
                }

                Section(header: Text("付费说明")) {
                    explanationRow(
                        title: "下载费 $2.99，只付一次",
                        body: "包含全部工具功能、导入自己的订阅不限量（不另外收费），以及自营节点每台设备免费试用 15 分钟（只能试一次）。"
                    )
                    explanationRow(
                        title: "自营节点订阅另收费",
                        body: "基础版 $4.99/月、高级版 $7.99/月，年付更优惠（以上为建议价，待定）。不订阅也能一直用导入的自己的订阅。"
                    )
                    explanationRow(
                        title: "怎么付钱",
                        body: "全部通过 Apple App Store 付款。下载费在购买 App 时付；订阅在 App 内点开通即可，用你 Apple ID 绑定的付款方式扣款（Apple 账户余额或绑定的银行卡都可以），不用另外注册账号或绑卡。"
                    )
                    explanationRow(
                        title: "续费与取消",
                        body: "订阅到期自动续费，随时可以在 iPhone「设置 → 你的名字 → 订阅」里取消，取消后可用到本期结束。退款按 Apple 的政策在 App Store 申请。"
                    )
                }

                Section {
                    NavigationLink {
                        IntrowayHelpView()
                    } label: {
                        Label("使用说明：怎么用、怎么买、自己的订阅怎么导入", systemImage: "book")
                    }
                }

                Section {
                    Button("恢复购买") {
                        Task { await subscriptionManager.restorePurchases() }
                    }
                    .disabled(subscriptionManager.isPurchasing)
                } footer: {
                    Text("价格为美元，实际以 App Store 显示为准。")
                }

                if let errorMessage = subscriptionManager.lastErrorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("订阅套餐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await subscriptionManager.loadProducts()
                await subscriptionManager.refreshEntitlements()
            }
        }
        .navigationViewStyle(.stack)
    }

    private func explanationRow(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.semibold)
            Text(body)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func productRow(_ product: Product) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(product.displayName)
                    .font(.headline)
                if !product.description.isEmpty {
                    Text(product.description)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if subscriptionManager.activeProductIDs.contains(product.id) {
                    Text("使用中")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }
            Spacer()
            Button(product.displayPrice) {
                Task { await subscriptionManager.purchase(product) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                subscriptionManager.isPurchasing
                    || subscriptionManager.activeProductIDs.contains(product.id)
            )
        }
        .padding(.vertical, 4)
    }
}
