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

                Section {
                    Button("恢复购买") {
                        Task { await subscriptionManager.restorePurchases() }
                    }
                    .disabled(subscriptionManager.isPurchasing)
                } footer: {
                    Text("订阅通过 App Store 扣款，可在系统设置中取消自动续订。价格以 App Store 显示为准。")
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
