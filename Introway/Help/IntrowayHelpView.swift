//
//  IntrowayHelpView.swift
//  路引 Introway — 业务层（Introway 新增文件，2026-12-16）
//
//  使用说明页：普通人语言，分三块——怎么使用、怎么购买
//  我们的订阅、用自己的订阅（自备订阅）。文案与 UI 原型
//  prototype/index.html 的「使用说明」页保持一致。
//

import SwiftUI

public struct IntrowayHelpView: View {
    public init() {}

    public var body: some View {
        List {
            Section {
                Text("不用懂技术，照着下面三步看就行。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            Section(header: Text("一、怎么使用")) {
                step("1. 打开路引，点首页中间的大按钮「一键连接」。")
                step("2. 节点保持「自动选择」就好（默认就是），App 会自己挑最快的。")
                step("3. 按钮变成「已连接」后，正常打开浏览器和 App 上网即可，不用再管它。")
                step("4. 不想用了，回到首页再点一下大按钮就断开。")
                note(
                    title: "连不上怎么办？",
                    body: "先点「一键重试」，App 会自动换一个节点再连；还不行就去「节点」页手动换个地区（比如东京换新加坡）再连。多数情况换个节点就好了。"
                )
            }

            Section(header: Text("二、怎么购买我们的订阅")) {
                step("1. 下载路引时在 App Store 付 $2.99，只付一次，工具功能全部包含。")
                step("2. 我们的节点可以先免费试用 15 分钟（每台手机一次），在首页点连接就开始计时。")
                step("3. 试用满意后，到「订阅」页点基础版或高级版的购买按钮，用 Apple ID 绑定的付款方式付款（Apple 账户余额或银行卡），不用另外注册或绑卡。")
                step("4. 订阅到期自动续费；不想续了，随时在 iPhone「设置 → 你的名字 → 订阅」里取消，取消后可用到本期结束。退款按 Apple 的政策在 App Store 申请。")
            }

            Section(header: Text("三、用自己的订阅（自备订阅）")) {
                note(
                    title: "什么是自备订阅？",
                    body: "就是你自己去一家「订阅服务商」（大家俗称「机场」）买的节点服务，和买会员差不多：按月或按年付费，服务商给你一条专属的订阅链接（或二维码），里面包含它家的全部节点。"
                )
                note(
                    title: "去哪里买、怎么买",
                    body: "在服务商的网站上注册账号、选套餐付款，付款后在它的用户中心找到「订阅链接」或二维码，复制下来。路引不卖别家的订阅，只负责帮你使用它。"
                )
                step("怎么导入路引：1. 打开路引的「导入」页；2. 把订阅链接粘贴进去点导入，或者点扫码、扫服务商给的二维码；3. 导入成功后回首页点「一键连接」，用的就是你自己订阅的节点了。")
                note(
                    title: "费用",
                    body: "导入自己的订阅不限量、不另外收费，已包含在 $2.99 下载价里。你付给服务商的钱和路引无关。"
                )
                note(
                    title: "提醒",
                    body: "选服务商看口碑，别贪太便宜的，跑路和限速的很多；订阅链接等于你的账号密码，不要发给别人、不要发到网上。"
                )
            }
        }
        .navigationTitle("使用说明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .padding(.vertical, 2)
    }

    private func note(title: String, body: String) -> some View {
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
}
