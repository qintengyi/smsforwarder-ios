import Foundation
import Observation
import CoreLocation

// MARK: - API 错误

enum APIError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpError(Int)
    case decodeError(String)
    case businessError(code: Int, message: String?)
    case emptyData
    case authRequired
    case noDeviceSelected

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "面板地址无效，请在设置中检查服务器地址。"
        case .invalidResponse:
            return "服务器响应格式异常。"
        case .httpError(let code):
            return "网络请求失败（HTTP \(code)）。"
        case .decodeError(let msg):
            return "数据解析失败：\(msg)"
        case .businessError(let code, let message):
            return message ?? "业务错误（code=\(code)）"
        case .emptyData:
            return "服务器未返回数据。"
        case .authRequired:
            return "登录已过期，请重新登录。"
        case .noDeviceSelected:
            return "请先在设备管理中选择一台设备。"
        }
    }
}

// MARK: - SmsForwarderAPI

/// Go 面板 API 网络层
/// 通过 Go 面板的 JSON API 获取数据，面板内部代理转发到 SmsForwarder 设备
final class SmsForwarderAPI {
    static let shared = SmsForwarderAPI()

    private let session: URLSession
    private let settingsStore: SettingsStore
    private let deviceStore: DeviceStore

    init(session: URLSession = .shared, settingsStore: SettingsStore = .shared, deviceStore: DeviceStore = .shared) {
        self.session = session
        self.settingsStore = settingsStore
        self.deviceStore = deviceStore
    }

    // MARK: - URL 构建

    /// 把「用户填的服务器地址 + 面板路径」拼成干净的 URL 路径。
    ///
    /// 这里必须做归一化，否则很容易拼出 `/api//devices/1/unlock` 这种双斜杠：
    /// 调用方习惯写 `path: "/devices/1/unlock"`（带前导斜杠），用户填地址时又可能带尾斜杠，
    /// 甚至直接把 `https://xxx/api` 整个填进来。三种情况在这里统一吃掉。
    private func joinedAPIPath(baseURL: String, suffix: String, queryItems: [URLQueryItem]) -> URL? {
        var components = URLComponents(string: baseURL)
        var base = components?.path ?? ""
        // 去掉首尾斜杠，统一成 "sub/dir" 形式
        while base.hasPrefix("/") { base.removeFirst() }
        while base.hasSuffix("/") { base.removeLast() }
        // 用户可能把 /api 也填进了服务器地址，避免再拼一次
        if base == "api" { base = "" }
        else if base.hasSuffix("/api") { base.removeLast(4) } // 去掉结尾的 "/api"

        var tail = suffix
        while tail.hasPrefix("/") { tail.removeFirst() }

        // 中间也可能出现 "proxy//sms/query" 这种双斜杠，统一压成一个
        while tail.contains("//") {
            tail = tail.replacingOccurrences(of: "//", with: "/")
        }

        components?.path = "/" + (base.isEmpty ? "" : base + "/") + "api/" + tail
        if !queryItems.isEmpty { components?.queryItems = queryItems }
        return components?.url
    }

    /// 构建面板 API URL（如 /api/auth/login, /api/devices）
    private func buildAPIURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let settings = settingsStore.settings
        guard !settings.serverURL.isEmpty else {
            throw APIError.invalidURL
        }
        guard let url = joinedAPIPath(baseURL: settings.serverURL, suffix: path, queryItems: queryItems) else {
            throw APIError.invalidURL
        }
        return url
    }

    /// 构建设备代理 URL（如 /api/device/1/proxy/sms/query）
    private func buildProxyURL(deviceId: Int, path: String) throws -> URL {
        let settings = settingsStore.settings
        guard !settings.serverURL.isEmpty else {
            throw APIError.invalidURL
        }
        let suffix = "device/\(deviceId)/proxy/\(path)"
        guard let url = joinedAPIPath(baseURL: settings.serverURL, suffix: suffix, queryItems: []) else {
            throw APIError.invalidURL
        }
        return url
    }

    // MARK: - 统一请求

    /// 面板 API GET 请求
    func get<T: Decodable>(path: String, queryItems: [URLQueryItem] = []) async throws -> APIResponse<T> {
        let url = try buildAPIURL(path: path, queryItems: queryItems)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        return try await perform(req)
    }

    /// 面板 API POST 请求
    func post<T: Decodable>(path: String, body: [String: Any] = [:]) async throws -> APIResponse<T> {
        let url = try buildAPIURL(path: path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 15
        if !body.isEmpty {
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        }
        return try await perform(req)
    }

    /// 执行面板 API 请求（自动附加认证 header）
    ///
    /// 登录自愈：token 快过期先续期；遇到 401 先静默续期再重放一次，
    /// 续期不成才把「登录已过期」抛给界面（AuthSession 会把 App 送回登录页）。
    private func perform<T: Decodable>(_ req: URLRequest) async throws -> APIResponse<T> {
        if AuthSession.shared.isTokenExpired {
            _ = await AuthSession.shared.heal(reason: "登录凭证即将过期")
        }
        do {
            return try await performOnce(req)
        } catch APIError.authRequired {
            if await AuthSession.shared.heal(reason: "接口返回 401") {
                return try await performOnce(req)
            }
            throw APIError.authRequired
        }
    }

    private func performOnce<T: Decodable>(_ req: URLRequest) async throws -> APIResponse<T> {
        var req = req
        if let token = settingsStore.settings.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (rawData, response): (Data, URLResponse)
        do {
            (rawData, response) = try await session.data(for: req)
        } catch {
            throw APIError.invalidResponse
        }

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 {
                throw APIError.authRequired
            }
            if !(200..<300).contains(http.statusCode) {
                throw APIError.httpError(http.statusCode)
            }
        }

        do {
            let decoded = try JSONDecoder().decode(APIResponse<T>.self, from: rawData)
            if decoded.code == 401 {
                throw APIError.authRequired
            }
            return decoded
        } catch let err as APIError {
            throw err
        } catch {
            throw APIError.decodeError(error.localizedDescription)
        }
    }

    // MARK: - 设备代理调用

    /// 通过面板代理调用设备 API
    /// - Parameters:
    ///   - path: 设备 API 路径，如 "/sms/query"
    ///   - body: 请求参数
    /// - Returns: 解码后的 APIResponse<T>
    func proxyCall<T: Decodable>(path: String, body: [String: Any] = [:], timeout: TimeInterval = 30) async throws -> APIResponse<T> {
        do {
            return try await proxyCallOnce(path: path, body: body, timeout: timeout)
        } catch APIError.authRequired {
            if await AuthSession.shared.heal(reason: "代理接口返回 401") {
                return try await proxyCallOnce(path: path, body: body, timeout: timeout)
            }
            throw APIError.authRequired
        }
    }

    private func proxyCallOnce<T: Decodable>(path: String, body: [String: Any], timeout: TimeInterval) async throws -> APIResponse<T> {
        guard let deviceId = deviceStore.currentDeviceId else {
            throw APIError.noDeviceSelected
        }

        let url = try buildProxyURL(deviceId: deviceId, path: path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout // 代理调用可能较慢（实时定位要等 GPS）
        if let token = settingsStore.settings.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let (rawData, response): (Data, URLResponse)
        do {
            (rawData, response) = try await session.data(for: req)
        } catch {
            throw APIError.invalidResponse
        }

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 {
                throw APIError.authRequired
            }
            if !(200..<300).contains(http.statusCode) {
                throw APIError.httpError(http.statusCode)
            }
        }

        do {
            let decoded = try JSONDecoder().decode(APIResponse<T>.self, from: rawData)
            if decoded.code == 401 {
                throw APIError.authRequired
            }
            if !decoded.isSuccess {
                throw APIError.businessError(code: decoded.code, message: decoded.msg)
            }
            return decoded
        } catch let err as APIError {
            throw err
        } catch {
            throw APIError.decodeError(error.localizedDescription)
        }
    }

    /// 代理调用并返回列表数据（兼容 data 为数组或 {list: [...]} 的情况）
    private func proxyFetchList<T: Decodable>(path: String, body: [String: Any] = [:]) async throws -> [T] {
        do {
            return try await proxyFetchListOnce(path: path, body: body)
        } catch APIError.authRequired {
            if await AuthSession.shared.heal(reason: "列表接口返回 401") {
                return try await proxyFetchListOnce(path: path, body: body)
            }
            throw APIError.authRequired
        }
    }

    private func proxyFetchListOnce<T: Decodable>(path: String, body: [String: Any]) async throws -> [T] {
        guard let deviceId = deviceStore.currentDeviceId else {
            throw APIError.noDeviceSelected
        }

        let url = try buildProxyURL(deviceId: deviceId, path: path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 30
        if let token = settingsStore.settings.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let (rawData, response) = try await session.data(for: req)

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 {
                throw APIError.authRequired
            }
            if !(200..<300).contains(http.statusCode) {
                throw APIError.httpError(http.statusCode)
            }
        }

        // 先尝试直接解析 APIResponse<[T]>
        if let arrResp = try? JSONDecoder().decode(APIResponse<[T]>.self, from: rawData) {
            if arrResp.code == 401 {
                throw APIError.authRequired
            }
            if !arrResp.isSuccess {
                throw APIError.businessError(code: arrResp.code, message: arrResp.msg)
            }
            return arrResp.data ?? []
        }

        // 再尝试解析 { code, msg, data: { list: [...] } }
        if let jsonObj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
           let code = jsonObj["code"] as? Int, code == 200,
           let dataObj = jsonObj["data"] as? [String: Any],
           let listObj = dataObj["list"] {
            let listData = try JSONSerialization.data(withJSONObject: listObj, options: [])
            let list = try JSONDecoder().decode([T].self, from: listData)
            return list
        }

        return []
    }

    // MARK: - 认证

    /// 获取 Turnstile 配置
    func fetchTurnstileConfig(serverURL: String) async throws -> TurnstileConfig {
        guard !serverURL.isEmpty else { throw APIError.invalidURL }

        var components = URLComponents(string: serverURL)
        var basePath = components?.path ?? ""
        if basePath.hasSuffix("/") { basePath.removeLast() }
        components?.path = basePath + "/api/auth/turnstile"

        guard let url = components?.url else { throw APIError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10

        let (rawData, response) = try await session.data(for: req)

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.httpError(http.statusCode)
        }

        let decoded = try JSONDecoder().decode(APIResponse<TurnstileConfig>.self, from: rawData)
        return decoded.data ?? TurnstileConfig(enabled: false, siteKey: "")
    }

    /// 登录认证
    /// - Parameters:
    ///   - username: 用户名
    ///   - password: 密码
    ///   - turnstileToken: Turnstile 人机验证 token（如启用）
    ///   - serverURL: 面板地址
    /// - Returns: 登录成功后的 token
    func login(username: String, password: String, turnstileToken: String, serverURL: String) async throws -> String {
        guard !serverURL.isEmpty else { throw APIError.invalidURL }

        var components = URLComponents(string: serverURL)
        var basePath = components?.path ?? ""
        if basePath.hasSuffix("/") { basePath.removeLast() }
        components?.path = basePath + "/api/auth/login"

        guard let url = components?.url else { throw APIError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 15

        let body: [String: Any] = [
            "username": username,
            "password": password,
            "turnstile_token": turnstileToken
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let (rawData, response) = try await session.data(for: req)

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // 尝试解析错误消息
            if let errorResp = try? JSONDecoder().decode(APIResponse<EmptyData>.self, from: rawData) {
                throw APIError.businessError(code: errorResp.code, message: errorResp.msg)
            }
            throw APIError.httpError(http.statusCode)
        }

        struct LoginData: Decodable {
            let token: String
            let id: Int?
            let username: String?
            let remark: String?
        }

        let decoded = try JSONDecoder().decode(APIResponse<LoginData>.self, from: rawData)
        if !decoded.isSuccess {
            throw APIError.businessError(code: decoded.code, message: decoded.msg)
        }
        guard let token = decoded.data?.token, !token.isEmpty else {
            throw APIError.decodeError("登录响应中缺少 token")
        }
        return token
    }

    /// 获取用户信息
    func fetchProfile() async throws -> UserProfile {
        let resp: APIResponse<UserProfile> = try await get(path: "auth/profile")
        return resp.data ?? UserProfile(id: nil, username: nil, remark: nil)
    }

    // MARK: - 设备管理

    /// 获取设备列表
    func fetchDevices() async throws -> [Device] {
        let resp: APIResponse<[Device]> = try await get(path: "devices")
        return resp.data ?? []
    }

    /// 检查设备健康状态（面板级别）
    func checkDeviceHealth(deviceId: Int) async throws -> DeviceHealth {
        let resp: APIResponse<DeviceHealth> = try await get(path: "device/\(deviceId)/health")
        return resp.data ?? DeviceHealth(online: false, duration_ms: 0)
    }

    // MARK: - 设备代理业务方法

    /// 查询设备配置（通过代理）
    func queryConfig() async throws -> DeviceConfig {
        let resp: APIResponse<DeviceConfig> = try await proxyCall(path: "/config/query", body: [:])
        return resp.data ?? DeviceConfig()
    }

    /// 检查设备在线状态（面板级健康检查）
    /// 使用面板专用探活接口 GET /api/device/:id/health，面板内部会先尝试 /health（Magisk daemon 专有），
    /// 失败后回退 /config/query（SMS Forwarder APK 原版也有），兼容两种设备类型。
    /// 面板还维护了在线状态缓存（Hub 4s 轮询的副产物），避免单次探活因网络抖动误判离线。
    /// 网络错误时返回 false（视为离线），authRequired 向上抛出要求重新登录。
    func checkProxyHealth() async throws -> Bool {
        guard let deviceId = deviceStore.currentDeviceId else {
            throw APIError.noDeviceSelected
        }
        if AuthSession.shared.isTokenExpired {
            _ = await AuthSession.shared.heal(reason: "探活前续期")
        }

        let url = try buildAPIURL(path: "device/\(deviceId)/health")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20 // 面板探活可能需要 /health + /config/query 两次探测（缓存命中时秒回）
        if let token = settingsStore.settings.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (rawData, response): (Data, URLResponse)
        do {
            (rawData, response) = try await session.data(for: req)
        } catch {
            // 网络错误（超时、无法连接等），视为离线
            return false
        }

        guard let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 401 {
            // 探活 401：先自愈，下一次轮询就能恢复
            _ = await AuthSession.shared.heal(reason: "探活返回 401")
            return false
        }
        if !(200..<300).contains(http.statusCode) { return false }

        // 解析 {code:200, data:{online:true, duration_ms:N, probe:"/health"|"/config/query"|"cache"}}
        if let resp = try? JSONDecoder().decode(APIResponse<DeviceHealth>.self, from: rawData) {
            if resp.code == 401 { throw APIError.authRequired }
            return resp.data?.online ?? false
        }

        // 容错：JSONSerialization 解析
        if let jsonObj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] {
            if let code = jsonObj["code"] as? Int {
                if code == 401 { throw APIError.authRequired }
                if code != 200 { return false }
                if let dataObj = jsonObj["data"] as? [String: Any] {
                    return dataObj["online"] as? Bool ?? false
                }
            }
        }

        return false
    }

    /// 发送短信（通过代理）
    func sendSMS(simSlot: Int, phoneNumbers: String, msgContent: String) async throws -> String {
        struct EmptyResult: Decodable {}
        let body: [String: Any] = [
            "sim_slot": simSlot,
            "phone_numbers": phoneNumbers,
            "msg_content": msgContent
        ]
        let resp: APIResponse<EmptyResult> = try await proxyCall(path: "/sms/send", body: body)
        return resp.msg ?? "发送成功"
    }

    /// 查询短信列表（通过代理）
    func querySMS(type: Int, pageNum: Int, pageSize: Int, keyword: String) async throws -> [SmsRecord] {
        let body: [String: Any] = [
            "type": type,
            "page_num": pageNum,
            "page_size": pageSize,
            "keyword": keyword
        ]
        return try await proxyFetchList(path: "/sms/query", body: body)
    }

    /// 查询通话列表（通过代理）
    func queryCalls(type: Int, phoneNumber: String, pageNum: Int, pageSize: Int) async throws -> [CallRecord] {
        let body: [String: Any] = [
            "type": type,
            "phone_number": phoneNumber,
            "page_num": pageNum,
            "page_size": pageSize
        ]
        return try await proxyFetchList(path: "/call/query", body: body)
    }

    /// 查询电量（通过代理）
    func queryBattery() async throws -> BatteryInfo {
        let resp: APIResponse<BatteryInfo> = try await proxyCall(path: "/battery/query", body: [:])
        return resp.data ?? BatteryInfo(level: nil, status: nil, health: nil, plugged: nil, voltage: nil, temperature: nil)
    }

    // MARK: - iPhone 发短信（服务端队列 + 快捷指令执行）

    /// 把短信提交到服务端队列，等「快捷指令」下次运行时报取并发送
    ///
    /// 401 说明本机还没有（或已丢）设备令牌：自动走一次「校验 + 提交注册」再重放，
    /// 免去用户手动去找令牌。
    /// - Parameter targetDeviceId: 真正负责发送的那台 iOS 设备（同账号下任意一台）。
    ///   传 nil 表示由本机自己发。
    func enqueueIOSMS(to: String, content: String, targetDeviceId: Int? = nil) async throws -> IOSOutboxItem {
        do {
            return try await enqueueIOSMSOnce(to: to, content: content, targetDeviceId: targetDeviceId)
        } catch {
            guard Self.isUnauthorized(error) else { throw error }
            let ok = await DeviceRegistrar.shared.ensureRegisteredQuick()
            guard ok else {
                throw APIError.businessError(
                    code: 401,
                    message: "本机还没接入面板（\(DeviceRegistrar.shared.phase.text)）。已自动提交注册，管理员在 QQ 点同意后就能提交。"
                )
            }
            return try await enqueueIOSMSOnce(to: to, content: content, targetDeviceId: targetDeviceId)
        }
    }

    /// 判断是不是「设备令牌无效」这类 401
    static func isUnauthorized(_ error: Error) -> Bool {
        switch error {
        case APIError.businessError(let code, _): return code == 401 || code == 403
        case APIError.httpError(let code): return code == 401 || code == 403
        default: return false
        }
    }

    private func enqueueIOSMSOnce(to: String, content: String, targetDeviceId: Int? = nil) async throws -> IOSOutboxItem {
        let settings = LocalReportStore.shared.settings
        let base = SmsForwarderAPI.deviceAPIBase(from: settings.reportURL)
        guard let url = URL(string: base + "/sms/send") else { throw APIError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(settings.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines),
                     forHTTPHeaderField: "X-Device-Token")
        var payload: [String: Any] = ["to": to, "content": content, "source": "app"]
        if let targetDeviceId { payload["device_id"] = targetDeviceId }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw APIError.businessError(code: (response as? HTTPURLResponse)?.statusCode ?? -1, message: "提交失败：\(body.prefix(80))")
        }
        struct Envelope: Decodable {
            let code: Int
            let msg: String?
            let data: IOSOutboxItem?
        }
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        guard let item = env.data else {
            throw APIError.businessError(code: env.code, message: env.msg ?? "提交失败")
        }
        return item
    }

    /// 查看发送队列（最近 N 条）
    /// - Parameter targetDeviceId: 查哪台设备的队列（默认本机）
    func fetchIOSOutbox(limit: Int = 20, targetDeviceId: Int? = nil) async throws -> [IOSOutboxItem] {
        let settings = LocalReportStore.shared.settings
        let base = SmsForwarderAPI.deviceAPIBase(from: settings.reportURL)
        guard var comps = URLComponents(string: base + "/sms/outbox/list") else { throw APIError.invalidURL }
        var items = [URLQueryItem(name: "limit", value: String(limit))]
        if let targetDeviceId { items.append(URLQueryItem(name: "device_id", value: String(targetDeviceId))) }
        comps.queryItems = items
        guard let url = comps.url else { throw APIError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue(settings.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines),
                     forHTTPHeaderField: "X-Device-Token")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct Envelope: Decodable {
            let code: Int
            let msg: String?
            let data: [IOSOutboxItem]?
        }
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        return env.data ?? []
    }

    /// `https://api.xiaoyyua.top/api/ios/report` → `https://api.xiaoyyua.top/api/ios`
    static func deviceAPIBase(from reportURL: String) -> String {
        var s = reportURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("/") { s.removeLast() }
        for suffix in ["/report", "/sms"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        return s
    }

    /// 查询定位（通过代理）
    /// 如果设备未返回地址（如 Magisk daemon 只返回坐标），用系统 CLGeocoder 做逆地理编码补充。
    func queryLocation() async throws -> LocationInfo {
        let resp: APIResponse<LocationInfo> = try await proxyCall(path: "/location/query", body: [:])
        var loc = resp.data ?? LocationInfo(address: nil, latitude: nil, longitude: nil, time: nil, provider: nil)
        // Magisk daemon 的 /location/query 不返回 address 字段，用系统逆地理编码补充
        if (loc.address == nil || loc.address?.isEmpty == true),
           let lat = loc.latitude, let lng = loc.longitude {
            if let addr = await reverseGeocode(latitude: lat, longitude: lng) {
                loc = LocationInfo(address: addr, latitude: lat, longitude: lng, time: loc.time, provider: loc.provider, accuracy: loc.accuracy, timestamp: loc.timestamp)
            }
        }
        return loc
    }

    /// 实时定位：让手机端立刻去要一次 GPS（面板 /location/locate），
    /// 拿不到新点时会退回最近一次已知位置。超时给足 45s。
    func locateNow() async throws -> LocationInfo {
        let resp: APIResponse<LocationInfo> = try await proxyCall(path: "/location/locate", body: [:], timeout: 45)
        var loc = resp.data ?? LocationInfo(address: nil, latitude: nil, longitude: nil, time: nil, provider: nil)
        if (loc.address == nil || loc.address?.isEmpty == true),
           let lat = loc.latitude, let lng = loc.longitude {
            if let addr = await reverseGeocode(latitude: lat, longitude: lng) {
                loc = LocationInfo(address: addr, latitude: lat, longitude: lng, time: loc.time, provider: loc.provider, accuracy: loc.accuracy, timestamp: loc.timestamp)
            }
        }
        return loc
    }

    /// 抓一帧安卓设备当前屏幕（模块 /screen/capture）。
    ///
    /// 面板返回 `{code,msg,data}`，`data` 才是设备侧的原始响应；不同模块版本
    /// 这一层可能是对象、字符串，甚至是一个错误信封，所以这里做宽进严出：
    /// 先按信封判错，再从 data 里尽可能挖出 base64 画面。挖不到就给出可读原因
    /// （最常见的是设备模块版本过低，没有 /screen/capture 这个接口）。
    func captureScreen(maxWidth: Int = 720, quality: Int = 75) async throws -> ScreenShotResult {
        try await captureImage(path: "/screen/capture",
                               body: ["max_width": maxWidth, "quality": quality],
                               timeout: 40,
                               minModule: "1.4.8",
                               disabledHint: "这台设备关掉了接口开关，请在模块配置里允许截图接口。")
    }

    /// 抓一帧远程摄像头画面（模块 /camera/capture，1.5.0+）。
    ///
    /// 单帧、不推流：设备端以 root 身份走 Camera2，机型差异很大（部分小米
    /// 会直接拒绝 uid 0）。失败原因由设备端翻成中文，这里原样透出。
    /// - Parameters:
    ///   - camera: "back" 后置 / "front" 前置
    ///   - quality: JPEG 质量 1–100
    ///   - maxWidth: 长边上限，控制回传体积
    func captureCamera(camera: String = "back", quality: Int = 80,
                       maxWidth: Int = 1280) async throws -> ScreenShotResult {
        let facing = camera == "front" ? "front" : "back"
        return try await captureImage(path: "/camera/capture",
                                      body: ["camera": facing, "quality": quality, "max_width": maxWidth],
                                      timeout: 45,
                                      minModule: "1.5.0",
                                      disabledHint: "这台设备关掉了总开关，请在模块配置里打开接口。")
    }

    /// 截图与摄像头共用同一条取图通道：两者返回同一套 envelope
    /// （image / width / height / bytes / ts / cost_ms），所以解析、报错都能复用。
    private func captureImage(path: String, body: [String: Any], timeout: TimeInterval,
                              minModule: String, disabledHint: String) async throws -> ScreenShotResult {
        guard let deviceId = deviceStore.currentDeviceId else {
            throw APIError.noDeviceSelected
        }
        let url = try buildProxyURL(deviceId: deviceId, path: path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout
        if let token = settingsStore.settings.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (rawData, response): (Data, URLResponse)
        do {
            (rawData, response) = try await session.data(for: req)
        } catch {
            throw APIError.invalidResponse
        }
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 { throw APIError.authRequired }
            if !(200..<300).contains(http.statusCode) {
                // 面板限流（429）带了可读原因，尽量透出来
                if http.statusCode == 429,
                   let root = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
                   let msg = root["msg"] as? String, !msg.isEmpty {
                    throw APIError.businessError(code: 429, message: msg)
                }
                throw APIError.httpError(http.statusCode)
            }
        }

        guard let root = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            throw APIError.decodeError("返回内容不是 JSON")
        }
        let code = root["code"] as? Int ?? -1
        let msg = root["msg"] as? String
        if code == 401 { throw APIError.authRequired }
        if code != 200 {
            throw APIError.businessError(code: code,
                                         message: Self.screenErrorText(code: code, msg: msg,
                                                                      minModule: minModule, disabledHint: disabledHint))
        }

        guard let payload = root["data"] else {
            throw APIError.businessError(code: code,
                                         message: Self.screenErrorText(code: code, msg: msg,
                                                                      minModule: minModule, disabledHint: disabledHint))
        }
        if let shot = Self.parseShotPayload(payload) {
            return shot
        }
        // data 里既不是画面也不是正常结构：尽量把设备侧的错误原因透出来
        if let dict = payload as? [String: Any] {
            let innerMsg = dict["msg"] as? String ?? (dict["message"] as? String)
            let innerCode = dict["code"] as? Int ?? code
            throw APIError.businessError(code: innerCode,
                                         message: Self.screenErrorText(code: innerCode, msg: innerMsg,
                                                                      minModule: minModule, disabledHint: disabledHint))
        }
        throw APIError.businessError(code: code,
                                     message: Self.screenErrorText(code: code, msg: msg,
                                                                  minModule: minModule, disabledHint: disabledHint))
    }

    /// 从设备侧 data 里解析画面：支持 {image:...}、{data:{image:...}}、纯 base64 字符串
    private static func parseShotPayload(_ payload: Any) -> ScreenShotResult? {
        if let dict = payload as? [String: Any] {
            if let img = dict["image"] as? String, !img.isEmpty {
                if let data = try? JSONSerialization.data(withJSONObject: dict),
                   let decoded = try? JSONDecoder().decode(ScreenShotResult.self, from: data) {
                    return decoded
                }
                return ScreenShotResult(imagePayload: img)
            }
            if let nested = dict["data"] {
                return parseShotPayload(nested)
            }
            return nil
        }
        if let s = payload as? String, !s.isEmpty {
            // 纯 base64，或 data:image/jpeg;base64,...
            return ScreenShotResult(imagePayload: s)
        }
        return nil
    }

    /// 把截图失败翻译成人话——最常见的两种情况是"模块太老没有这个接口"和"设备离线"。
    private static func screenErrorText(code: Int, msg: String?,
                                        minModule: String = "1.4.8",
                                        disabledHint: String = "这台设备关掉了接口开关，请在模块配置里允许截图接口。") -> String {
        let raw = (msg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let low = raw.lowercased()
        if low.contains("unknown") || low.contains("not found") || low.contains("未实现")
            || low.contains("不支持") || low.contains("404") || code == 404 {
            return "这台设备的模块还没有这个接口（需要模块 \(minModule) 及以上）。到「模块」页升级模块后重试。"
        }
        if low.contains("api disabled") {
            return disabledHint
        }
        if low.contains("timeout") || low.contains("超时") {
            return "抓取超时了，可能是设备息屏或刚唤醒，再点一次试试。"
        }
        if !raw.isEmpty { return raw }
        return "设备没有返回画面（code=\(code)）"
    }

    // MARK: - 远程操作（模块 1.4.9+）

    /// 当前前台应用：包名 / Activity / 应用显示名（模块 /app/foreground）。
    func foregroundApp() async throws -> ForegroundAppInfo {
        let res: APIResponse<ForegroundAppInfo> = try await proxyCall(path: "/app/foreground",
                                                                       body: [:], timeout: 20)
        guard let info = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "设备没有返回前台应用")
        }
        return info
    }

    /// 点击 / 长按。坐标用归一化 0~1，模块按真实分辨率换算成像素，
    /// 所以 iOS 侧不用关心画面被缩放成多大。
    func inputTap(nx: Double, ny: Double, durationMS: Int = 0) async throws -> InputActionResult {
        let res: APIResponse<InputActionResult> = try await proxyCall(
            path: "/input/tap",
            body: ["x": nx, "y": ny, "norm": true, "duration_ms": durationMS],
            timeout: 20
        )
        guard let r = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "点击注入失败")
        }
        return r
    }

    /// 滑动。durationMS 是滑动耗时，越小越"甩"，越大越"拖"。
    func inputSwipe(x1: Double, y1: Double, x2: Double, y2: Double,
                    durationMS: Int = 260) async throws -> InputActionResult {
        let res: APIResponse<InputActionResult> = try await proxyCall(
            path: "/input/swipe",
            body: ["x1": x1, "y1": y1, "x2": x2, "y2": y2,
                   "norm": true, "duration_ms": durationMS],
            timeout: 25
        )
        guard let r = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "滑动注入失败")
        }
        return r
    }

    /// 按键注入，key 用短名：back / home / recents / volume_up / volume_down / power。
    func inputKey(_ key: String) async throws -> InputActionResult {
        let res: APIResponse<InputActionResult> = try await proxyCall(
            path: "/input/key", body: ["key": key], timeout: 20
        )
        guard let r = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "按键注入失败")
        }
        return r
    }

    // MARK: - 远程解锁（模块 ≥ 1.5.2）

    /// 锁屏界面是 secure window，截图全黑，所以解锁走键值注入。
    /// 这一层只负责和面板说话，PIN 本身保存在面板云端，App 从不接触明文。
    func fetchUnlockStatus(deviceId: Int? = nil) async throws -> UnlockStatus {
        let id = try resolveDeviceId(deviceId)
        let res: APIResponse<UnlockStatus> = try await get(path: "/devices/\(id)/unlock")
        guard let s = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "读取解锁设置失败")
        }
        return s
    }

    /// 申请 6 位授权码（面板会私聊发到管理员 QQ）
    func requestUnlockTicket(deviceId: Int? = nil) async throws -> (ticketId: Int, expiresIn: Int) {
        let id = try resolveDeviceId(deviceId)
        struct Data: Decodable {
            let ticketId: Int
            let expiresIn: Int
            enum CodingKeys: String, CodingKey {
                case ticketId = "ticket_id"
                case expiresIn = "expires_in"
            }
        }
        let res: APIResponse<Data> = try await post(path: "/devices/\(id)/unlock/request")
        guard let d = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "申请授权失败")
        }
        return (d.ticketId, d.expiresIn)
    }

    /// 执行解锁。
    ///
    /// faceId 传 true 表示本机已经通过 Face ID；client_kind 固定 "ios"，
    /// 让面板知道这台是 iOS —— 组合授权（faceid+qq）时它要额外校验面容这一关，
    /// 而网页端做不了面容，只走 QQ 授权码。
    func runUnlock(deviceId: Int? = nil, ticketId: Int? = nil, code: String? = nil,
                   faceId: Bool = false) async throws -> UnlockResult {
        let id = try resolveDeviceId(deviceId)
        var body: [String: Any] = ["face_id": faceId, "client_kind": "ios"]
        if let ticketId { body["ticket_id"] = ticketId }
        if let code, !code.isEmpty { body["code"] = code }
        let res: APIResponse<UnlockResult> = try await post(
            path: "/devices/\(id)/unlock/run", body: body
        )
        guard let r = res.data else {
            throw APIError.businessError(code: res.code, message: res.msg ?? "解锁失败")
        }
        return r
    }

    private func resolveDeviceId(_ explicit: Int?) throws -> Int {
        if let explicit { return explicit }
        guard let id = deviceStore.currentDeviceId else { throw APIError.noDeviceSelected }
        return id
    }

    // MARK: - 动态页面（服务端驱动 UI）

    /// 拉取服务端下发的页面包：GET /api/client/ui
    ///
    /// 这里故意不解码成模型 —— 页面结构会随服务端演进，壳子只按字段名取，
    /// 新增组件类型不需要改 Swift 代码。
    func fetchDynamicUI(etag: String? = nil) async throws -> (body: [String: Any]?, notModified: Bool) {
        var req = URLRequest(url: try buildAPIURL(path: "/client/ui"))
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        if let etag, !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await sendWithAuth(req)
        if let http = response as? HTTPURLResponse, http.statusCode == 304 {
            return (nil, true)
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (obj, false)
    }

    /// 动态页里的「调用设备接口」：POST /api/device/:id/proxy/*，返回原始 JSON
    func proxyRaw(path: String, body: [String: Any] = [:], timeout: TimeInterval = 40) async throws -> [String: Any] {
        guard let deviceId = deviceStore.currentDeviceId else { throw APIError.noDeviceSelected }
        var req = URLRequest(url: try buildProxyURL(deviceId: deviceId, path: path))
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout
        if !body.isEmpty {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await sendWithAuth(req)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// 拉取 iOS 最新发布信息：GET /api/ios/latest
    func fetchIOSLatest() async throws -> [String: Any] {
        var req = URLRequest(url: try buildAPIURL(path: "/ios/latest"))
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        let (data, _) = try await sendWithAuth(req)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// 通用带鉴权请求：401 时尝试续期后重放一次
    private func sendWithAuth(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await sendOnce(req)
        } catch APIError.authRequired {
            if await AuthSession.shared.heal(reason: "动态页接口返回 401") {
                return try await sendOnce(req)
            }
            throw APIError.authRequired
        }
    }

    private func sendOnce(_ req: URLRequest) async throws -> (Data, URLResponse) {
        var req = req
        if let token = settingsStore.settings.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
            throw APIError.authRequired
        }
        return (data, resp)
    }

    /// 系统逆地理编码（CLGeocoder），在中国大陆使用高德数据源，精度可接受。
    /// 失败时返回 nil，不影响坐标显示。
    private func reverseGeocode(latitude: Double, longitude: Double) async -> String? {
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: latitude, longitude: longitude)
        return await withCheckedContinuation { continuation in
            geocoder.reverseGeocodeLocation(location) { placemarks, error in
                guard error == nil, let placemark = placemarks?.first else {
                    continuation.resume(returning: nil)
                    return
                }
                // 拼接：省 + 市 + 区 + 街道 + 门牌号
                var parts: [String] = []
                if let admin = placemark.administrativeArea, !admin.isEmpty { parts.append(admin) }
                if let locality = placemark.locality, !locality.isEmpty, locality != placemark.administrativeArea {
                    parts.append(locality)
                }
                if let subLocality = placemark.subLocality, !subLocality.isEmpty { parts.append(subLocality) }
                if let thoroughfare = placemark.thoroughfare, !thoroughfare.isEmpty { parts.append(thoroughfare) }
                if let subThoroughfare = placemark.subThoroughfare, !subThoroughfare.isEmpty { parts.append(subThoroughfare) }
                let address = parts.joined()
                continuation.resume(returning: address.isEmpty ? placemark.name : address)
            }
        }
    }
}

// MARK: - 空数据类型

struct EmptyData: Decodable {}

