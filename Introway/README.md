# 路引 Introway — 业务层 Swift 代码

iOS 代理 App 业务层，fork 官方 sing-box-for-apple（GPL-3.0）之上的自有代码。
产品口径：付费下载 $2.99、自营节点订阅（基础 $4.99/月、高级 $7.99/月建议价，
实际以 App Store 显示为准）、自营节点每台设备免费试用 15 分钟一次
（DeviceCheck 防重复）、中文新手友好、功能/易用/稳定优先。

本目录已移入工程根目录 `Introway/`，作为 SFI target 的文件系统同步组参与构建。目标：Swift 5.9+ / iOS 15+。
与上游的对接集中在 `ExtensionProfileTunnelAdapter`（真实符号证据见其文件头），
首页/试用/订阅经自有协议 `IntrowayTunnelControlling` 与协调层
`IntrowayCoordinator` 隔离。新手首页已挂载到 SFI/MainView 的 dashboard
页位置（上游 Dashboard 从首页「高级」进入）。

## 文件清单

| 文件 | 内容 |
| --- | --- |
| `Backend/BackendModels.swift` | Codable 模型：节点、订阅、配置包装（`ConfigEnvelope` + `JSONValue` 承载 sing-box 配置本体）、用量、试用状态、统一错误体；未知枚举值落 `.unknown` 不抛错；`BackendJSON` 统一 ISO8601 编解码 |
| `Backend/BackendClient.swift` | async/await URLSession 客户端：基址可配置（默认 `https://api.introside.com` 占位）、Bearer token 注入点 `tokenProvider`、本地 MVP 联调开关 `localDebugUserID`（X-User-Id 头，正式构建必须为 nil）；错误映射为人话文案 |
| `Trial/TrialManager.swift` | `@MainActor ObservableObject`：15 分钟累计试用、连接时每秒倒计时、每分钟上报 `consume`、断开上报小数尾巴、上报失败留账重试、到期锁定自营节点并回调；DeviceCheck token 获取（`DCDevice.current.generateToken`）、IDFV 兜底 `device_id` |
| `Subscription/SubscriptionManager.swift` | StoreKit 2：商品 ID 占位（basic/premium 月付+年付）、`loadProducts` / `purchase` / `restorePurchases`、`Transaction.updates` 监听、`currentEntitlements` 权益判定、交易验证回调注入点 |
| `Home/IntrowayHomeView.swift` | SwiftUI 新手首页：大连接按钮四态、当前节点卡、自动选择最快开关（默认开）、试用倒计时卡 / 已订阅流量卡、失败人话原因 + 一键重试、导入订阅入口、订阅入口；纯展示 + 回调闭包 |
| `Home/IntrowayHomeContainerView.swift` | 协调层 `IntrowayCoordinator` + 首页容器：真实状态镜像、连接决策（自备直连 / 订阅拉配置 / 试用拉配置）、试用计时接线、自动选优应用、导入后自动选中新配置；挂载上游 NewProfileMenuView / GroupsSheetContent / DashboardView |
| `Subscription/IntrowaySubscriptionView.swift` | 订阅页：StoreKit 商品列表（displayPrice）、购买、恢复购买；商品未建时显示「订阅暂未开放」 |
| `ExtensionProfileTunnelAdapter.swift` | 真实适配器：Perceptions 观察 `ExtensionProfile.status`（NEVPNStatus）与 `commandClient.groups`（节点/延迟）、`profile.start()/stop()/install()`、自营配置经 ProfileManager 写入 `configs/config_<id>.json` 并设为选中、selector↔urltest 切换实现自动选优 |
| `IntrowayTunnelControlling.swift` | 适配层协议 + 状态枚举（disconnected/connecting/connected/reasserting/disconnecting/failed）+ 占位实现（仅供预览，默认明确报错不假装成功） |

## 接口对齐（后端本地 MVP，project/backend/server.py）

- `GET /v1/nodes` → `{nodes:[...]}`，`BackendClient.fetchNodes()`
- `GET /v1/subscription` → `SubscriptionInfo`（plan: download/basic/premium）
- `GET /v1/config` → `ConfigEnvelope{version, expires_at, config:{sing-box 配置}}`，
  写入隧道前只取 `config` 本体（`configJSONData()`），元信息不混入内核配置
- `GET /v1/usage` → `UsageInfo`（仅总量，无明细）
- `POST /v1/internal/usage-report` → 仅占位封装
  `reportUsageInternalPlaceholder`，**生产不对 App 开放**（节点专用密钥鉴权），
  正式业务代码不得调用
- `GET /v1/trial?device_id=` / `POST /v1/trial/start`（用完 409 `trial_exhausted`）/
  `POST /v1/trial/consume`（minutes 可为小数，范围 (0, 15]）
- 错误统一 `{error:{code,message}}`，App 按 code 映射中文人话，不展示英文原文
- 鉴权：生产 Bearer JWT（`tokenProvider` 注入，登录流程待实现）；
  本地 MVP 用 X-User-Id 头（`BackendClientConfiguration.localMVP()`，仅 DEBUG 联调）

## 接入状态（2026-12-13 已对接上游真实符号，静态核查，未编译）

1. **隧道适配器**：`ExtensionProfileTunnelAdapter` 已实现。状态经
   Perception `Perceptions` 观察 `environments.extensionProfile?.status`
   与 `commandClient.groups`；启停走 `ExtensionProfile.start()/stop()`，
   首次使用先 `install()` 添加 VPN 配置；失败合成 `.failed(人话原因)`。
2. **连接协调**：`IntrowayCoordinator.connect` 已按「自备选中直连 /
   有订阅拉 `/v1/config` 写 Profile 启动 / 无订阅先试用再拉配置启动」
   实现；试用计时在状态变 connected/disconnected 时接线，
   到期回调断开自营连接。
3. **导入订阅**：首页入口打开上游 `NewProfileMenuView`，导入后自动
   选中新 Profile；节点卡打开上游 `GroupsSheetContent`（分组/测速）；
   「高级」打开上游 `DashboardView`。
4. **订阅页**：`IntrowaySubscriptionView` 用 `Product.displayPrice`
   展示、购买/恢复走 SubscriptionManager。
5. **自动选择最快**：连接后把 selector 切到 urltest 组（开）或锁定
   urltest 当前节点（关），经 `CommandTarget.standaloneClient()
   .selectOutbound`；配置无 urltest 组时无效果。
6. **仍待外部条件**：登录与后端校验（Sign in with Apple → JWT 注入
   `tokenProvider`；购买后 `onTransactionVerified` 上报后端
   `/iap/verify`；DeviceCheck token 上送后端校验）——后端接口未就绪，
   注入点已留。

## 未验证项

- **未编译**：本机无 Xcode/Swift 工具链对 iOS SDK 的验证，代码按
  Swift 5.9 / iOS 15 API 编写（StoreKit 2、DeviceCheck、SwiftUI），
  需在 Mac 上首次编译并处理可能的并发标注/可用性警告。
- **上游对接已静态核对、未编译验证**：停止方法 `stop() async throws`、
  Perception `Perceptions` 状态观察、ProfileManager 创建/选择、
  commandClient.groups 节点/延迟均已按上游源码行号对接
  （见 ExtensionProfileTunnelAdapter 文件头）；仍需 CI/Mac 首次编译
  确认并发标注与 Libbox 符号（checkConfig / selectOutbound / urlTest）。
- **StoreKit 未联调**：商品 ID 为占位，需 App Store Connect 建自动续订
  订阅组与商品后，用沙盒账号真机验证购买/续订/退款/恢复；
  商品未建时 `loadProducts` 返回空，UI 提示「订阅暂未开放」。
- **DeviceCheck 未联调**：token 获取代码已写，但后端尚无校验接口，
  防卸载重装重复试用尚未闭环；当前 `device_id` 为 IDFV 兜底，
  卸载重装可能变化。需开发者账号 + 真机 + 后端密钥联调。
- **后端为本地 MVP**：节点 host 为 example 占位、配置凭证为确定性派生
  占位、X-User-Id 非鉴权、`/v1/internal/usage-report` 未做节点密钥鉴权；
  生产基址 `api.introside.com` 为占位域名，待后端部署后确认。
  本地 HTTP 联调注意 iOS ATS，真机默认拦截明文 HTTP。
- **试用计时边界**：App 切后台时本地 tick 挂起，回前台按时间差补扣；
  隧道在后台的实际时长与本地补扣可能有偏差，最终以
  `consume` 累计上报与后端裁决为准，需真机验证后台连接场景。
- **自动选择最快开关**已接线（selector↔urltest 切换），前提是
  配置含 urltest 组且有 selector 指向它；后端模板的 auto 组
  结构需与此对齐，真机验证切换效果。
