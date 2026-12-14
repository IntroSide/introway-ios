//
//  BackendClient.swift
//  路引 Introway — 业务层
//
//  async/await URLSession 客户端，对接后端 /v1 接口。
//
//  鉴权：
//  - 生产：Authorization: Bearer <JWT>，token 由注入的 tokenProvider
//    提供（登录流程 Sign in with Apple -> 后端签发 JWT，尚未实现，
//    tokenProvider 是预留注入点）。
//  - 本地 MVP 联调：后端用 X-User-Id 头标识演示用户（不是鉴权，
//    任何人可冒充）。只有显式传入 localDebugUserID 时才发送该头；
//    正式构建不得传入。建议联调入口只放在 #if DEBUG 的代码路径里。
//
//  基址默认 https://api.introside.com（占位生产域名，待后端部署后确认）；
//  本地联调传 http://127.0.0.1:8787 之类的地址时注意 iOS ATS：
//  明文 HTTP 在真机上默认被拦截，模拟器联调或临时 ATS 例外需在
//  Mac 上按工程设置处理，不要为此在生产包放宽 ATS。
//

import Foundation

/// Bearer token 注入点。返回 nil 表示当前未登录（不发送 Authorization 头）。
public typealias BackendTokenProvider = @Sendable () async -> String?

public struct BackendClientConfiguration: Sendable {
    /// 基址，不含 /v1（路径在各方法内拼接）。
    public var baseURL: URL
    /// 生产 Bearer JWT 提供者；未登录流程就绪前可传 nil。
    public var tokenProvider: BackendTokenProvider?
    /// 本地 MVP 联调开关：非 nil 时发送 X-User-Id 头。
    /// 警告：这不是鉴权，正式构建必须为 nil。
    public var localDebugUserID: String?
    public var requestTimeout: TimeInterval

    public init(
        baseURL: URL = URL(string: "https://api.introside.com")!,
        tokenProvider: BackendTokenProvider? = nil,
        localDebugUserID: String? = nil,
        requestTimeout: TimeInterval = 15
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.localDebugUserID = localDebugUserID
        self.requestTimeout = requestTimeout
    }

    /// 本地 MVP 联调配置（后端 server.py 默认 127.0.0.1:8787）。
    /// 仅供 DEBUG 联调使用，不要进入正式构建路径。
    public static func localMVP(userID: String = "demo") -> BackendClientConfiguration {
        BackendClientConfiguration(
            baseURL: URL(string: "http://127.0.0.1:8787")!,
            tokenProvider: nil,
            localDebugUserID: userID
        )
    }
}

public enum BackendClientError: Error, Equatable, Sendable {
    /// URL 拼装失败（基址配置错误）。
    case invalidURL(String)
    /// 网络层错误（无网络、超时、连接被拒等），message 为底层描述。
    case transport(String)
    /// 服务端返回非 2xx。body 为解析出的统一错误体（解析失败时为 nil）。
    case http(statusCode: Int, body: BackendErrorBody?)
    /// 响应 JSON 与模型不匹配。
    case decoding(String)

    /// 服务端错误码（http 且带错误体时），如 trial_exhausted。
    public var serverCode: String? {
        if case .http(_, let body) = self {
            return body?.code
        }
        return nil
    }

    public var isTrialExhausted: Bool {
        serverCode == BackendErrorCode.trialExhausted
    }

    /// 面向新手用户的人话原因。UI 层可直接展示，
    /// 不暴露状态码与英文原文。
    public var userFacingMessage: String {
        switch self {
        case .invalidURL:
            return "服务地址配置有误，请更新 App 后重试。"
        case .transport:
            return "网络连接不上，请检查网络后重试。"
        case .decoding:
            return "服务返回的数据有问题，请稍后重试。"
        case .http(let statusCode, let body):
            switch body?.code {
            case BackendErrorCode.trialExhausted:
                return "这台设备的免费试用已经用完了，订阅后可继续使用自营节点。"
            case BackendErrorCode.trialNotStarted:
                return "免费试用还没有开始。"
            case BackendErrorCode.validationError:
                return "请求有误，请重试。"
            default:
                if statusCode == 401 || statusCode == 403 {
                    return "登录状态已失效，请重新登录。"
                }
                if statusCode >= 500 {
                    return "服务器暂时忙不过来，请稍后重试。"
                }
                return "请求失败，请稍后重试。"
            }
        }
    }
}

extension BackendClientError: LocalizedError {
    public var errorDescription: String? { userFacingMessage }
}

/// 后端 API 客户端。无内部可变状态，可跨并发域共享。
public final class BackendClient: Sendable {
    private let configuration: BackendClientConfiguration
    private let session: URLSession

    public init(
        configuration: BackendClientConfiguration = BackendClientConfiguration(),
        session: URLSession = .shared
    ) {
        self.configuration = configuration
        self.session = session
    }

    // MARK: - 节点 / 订阅 / 配置 / 用量

    /// GET /v1/nodes — 自营节点列表（不含凭证）。
    public func fetchNodes() async throws -> [BackendNode] {
        let response: NodeListResponse = try await request(path: "v1/nodes")
        return response.nodes
    }

    /// GET /v1/subscription — 当前用户订阅状态。
    public func fetchSubscription() async throws -> SubscriptionInfo {
        try await request(path: "v1/subscription")
    }

    /// GET /v1/config — 包装结构，取 .config 作为 sing-box 配置本体。
    public func fetchConfig() async throws -> ConfigEnvelope {
        try await request(path: "v1/config")
    }

    /// GET /v1/usage — 本周期用量（仅总量）。
    public func fetchUsage() async throws -> UsageInfo {
        try await request(path: "v1/usage")
    }

    /// POST /v1/internal/usage-report — 占位封装。
    ///
    /// 警告：这是节点侧内部接口，生产环境不对 App 开放
    /// （节点专用密钥鉴权，由节点上报流量增量）。
    /// 此方法仅供本地 MVP 联调时模拟节点上报，
    /// 正式构建的业务代码不得调用。
    public func reportUsageInternalPlaceholder(
        userID: String,
        bytesUp: Int64,
        bytesDown: Int64
    ) async throws -> UsageInfo {
        try await request(
            path: "v1/internal/usage-report",
            method: "POST",
            body: UsageReportRequest(userID: userID, bytesUp: bytesUp, bytesDown: bytesDown)
        )
    }

    // MARK: - 免费试用

    /// GET /v1/trial?device_id= — 查询设备试用状态。
    public func fetchTrialState(deviceID: String) async throws -> TrialState {
        try await request(
            path: "v1/trial",
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)]
        )
    }

    /// POST /v1/trial/start — 开始试用；已在试用中幂等返回当前状态；
    /// 已用完抛 BackendClientError.http(409, trial_exhausted)。
    public func startTrial(deviceID: String) async throws -> TrialState {
        try await request(
            path: "v1/trial/start",
            method: "POST",
            body: TrialStartRequest(deviceID: deviceID)
        )
    }

    /// POST /v1/trial/consume — 累计消耗试用分钟（可为小数）。
    /// 未开始抛 409 trial_not_started。
    public func consumeTrial(deviceID: String, minutes: Double) async throws -> TrialState {
        try await request(
            path: "v1/trial/consume",
            method: "POST",
            body: TrialConsumeRequest(deviceID: deviceID, minutes: minutes)
        )
    }

    // MARK: - 请求管线

    private func request<Response: Decodable & Sendable>(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = []
    ) async throws -> Response {
        try await perform(path: path, method: method, queryItems: queryItems, bodyData: nil)
    }

    private func request<Body: Encodable & Sendable, Response: Decodable & Sendable>(
        path: String,
        method: String,
        body: Body
    ) async throws -> Response {
        let bodyData: Data
        do {
            bodyData = try BackendJSON.encoder.encode(body)
        } catch {
            throw BackendClientError.decoding("请求体编码失败：\(error.localizedDescription)")
        }
        return try await perform(path: path, method: method, queryItems: [], bodyData: bodyData)
    }

    private func perform<Response: Decodable & Sendable>(
        path: String,
        method: String,
        queryItems: [URLQueryItem],
        bodyData: Data?
    ) async throws -> Response {
        var url = configuration.baseURL
        for component in path.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        if !queryItems.isEmpty {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw BackendClientError.invalidURL(url.absoluteString)
            }
            components.queryItems = queryItems
            guard let resolved = components.url else {
                throw BackendClientError.invalidURL(url.absoluteString)
            }
            url = resolved
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = configuration.requestTimeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bodyData {
            urlRequest.httpBody = bodyData
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let tokenProvider = configuration.tokenProvider,
           let token = await tokenProvider(),
           !token.isEmpty {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let localDebugUserID = configuration.localDebugUserID {
            // 本地 MVP 联调头，非鉴权。正式构建 localDebugUserID 必须为 nil。
            urlRequest.setValue(localDebugUserID, forHTTPHeaderField: "X-User-Id")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw BackendClientError.transport(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw BackendClientError.transport("非 HTTP 响应")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let envelope = try? BackendJSON.decoder.decode(BackendErrorEnvelope.self, from: data)
            throw BackendClientError.http(statusCode: httpResponse.statusCode, body: envelope?.error)
        }

        do {
            return try BackendJSON.decoder.decode(Response.self, from: data)
        } catch {
            throw BackendClientError.decoding(error.localizedDescription)
        }
    }
}
