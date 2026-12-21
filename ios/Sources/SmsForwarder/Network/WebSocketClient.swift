import Foundation
import Observation

// MARK: - WebSocket 收到的短信记录

struct WSSmsRecord: Decodable {
    let name: String?
    let number: String?
    let content: String?
}

// MARK: - WebSocket 客户端

/// 连接面板 /api/ws，接收实时短信推送
@Observable
final class WebSocketClient {
    static let shared = WebSocketClient()

    var isConnected: Bool = false
    var isConnecting: Bool = false
    var lastError: String?
    var connectCount: Int = 0
    var failCount: Int = 0
    var lastReceivedSMSContent: String = ""
    var lastReceivedSMSTime: String = ""
    /// 最近一次真正连上（收到服务端 hello/任意消息）的时间
    var lastConnectedAt: Date?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var pingTimer: Timer?
    private var handshakeTimer: Timer?
    private var reconnectAttempts: Int = 0
    /// 连续失败次数：决定退避时长，收到消息后清零
    private var consecutiveFailures: Int = 0
    private var shouldRun: Bool = false
    private let settingsStore = SettingsStore.shared

    /// 连接代次（每次 connect() 递增），用于识别过期的回调
    private var generation: Int = 0
    /// 是否已在走登录态自愈，避免重复触发
    private var authHealing: Bool = false

    /// 收到匹配设备的短信回调：(deviceId, deviceName, sms)
    var onSMS: ((Int, String, WSSmsRecord) -> Void)?

    /// 最近一次收到服务端消息的时间（死连接探测用）
    private var lastMessageAt: Date = .distantPast

    // MARK: - 连接管理

    func start() {
        shouldRun = true
        // 已连接或正在握手中就不重复连，避免连接次数无谓增长
        guard !isConnected, !isConnecting else { return }
        if Thread.isMainThread {
            connect()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.connect()
            }
        }
    }

    /// 手动重连（设置页/Debug 用）
    func restart() {
        shouldRun = true
        if Thread.isMainThread {
            teardown()
            connect()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.teardown()
                self?.connect()
            }
        }
    }

    func stop() {
        shouldRun = false
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.teardown()
            }
        }
    }

    private func teardown() {
        pingTimer?.invalidate()
        pingTimer = nil
        handshakeTimer?.invalidate()
        handshakeTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isConnected = false
        isConnecting = false
    }

    /// 必须在主线程调用
    private func connect() {
        assert(Thread.isMainThread, "connect() must be on main thread")
        guard shouldRun else { return }
        let settings = settingsStore.settings
        guard settings.isLoggedIn, let token = settings.token, !token.isEmpty else { return }
        // JWT 已过期就别浪费一次握手：先静默续期，成功后再连
        if AuthSession.shared.isTokenExpired {
            healAuthIfNeeded()
            return
        }
        guard let url = buildWSURL(serverURL: settings.serverURL, token: token) else { return }

        teardown()
        generation += 1
        let gen = generation

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()

        // 握手阶段：还没真正连上，等收到第一条服务端消息再置为已连接
        isConnecting = true
        isConnected = false
        connectCount += 1
        lastError = nil

        receiveLoop(generation: gen)
        startPing()
        startHandshakeWatchdog(generation: gen)

        // 连接建立后立即订阅（URLSessionWebSocketTask 会排队消息，等连接就绪后发送）
        subscribeAll()
    }

    /// 握手看门狗：12 秒内没收到任何服务端消息就认为握手失败，强制换连接
    private func startHandshakeWatchdog(generation gen: Int) {
        handshakeTimer?.invalidate()
        handshakeTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            guard let self else { return }
            guard self.generation == gen, self.isConnecting else { return }
            print("[WSClient] handshake timeout, forcing reconnect")
            self.lastError = "握手超时（12s 内没收到服务端响应）"
            self.isConnecting = false
            self.isConnected = false
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
            self.reconnect()
        }
    }

    /// WS 握手被判 401 时，交给 AuthSession 静默续期；续期成功立刻用新 JWT 重连
    private func healAuthIfNeeded() {
        guard !authHealing else { return }
        authHealing = true
        lastError = "登录态可能已过期，正在静默续期后重连…"
        Task { @MainActor in
            let ok = await AuthSession.shared.heal(reason: "WebSocket 握手被拒（多为 JWT 过期）")
            self.authHealing = false
            if ok {
                self.lastError = nil
                self.consecutiveFailures = 0
                self.restart()
            }
        }
    }

    private func markConnected() {        isConnecting = false
        isConnected = true
        handshakeTimer?.invalidate()
        handshakeTimer = nil
        consecutiveFailures = 0
        lastConnectedAt = Date()
        lastMessageAt = Date()
    }

    private func reconnect() {
        guard shouldRun else { return }
        reconnectAttempts += 1
        consecutiveFailures += 1
        failCount += 1

        let gen = generation  // 捕获当前代次，防止 start() 后旧定时器干扰新连接

        // 连续失败：指数退避 2 → 4 → 8 → 16 → 30 秒（带 ±25% 抖动，避免所有端同时重连）
        var delay: Double
        if consecutiveFailures >= 5 {
            // 连续 5 次都连不上（多半是 CDN/网络问题），先歇 60 秒，期间靠 HTTP 轮询兜底
            delay = 60
            lastError = (lastError ?? "连接失败") + "（已暂停 60 秒，转由轮询兜底）"
        } else {
            delay = min(pow(2.0, Double(consecutiveFailures)), 30)
        }
        let jitter = delay * Double.random(in: -0.25...0.25)
        delay = max(1, delay + jitter)

        print("[WSClient] reconnect in \(Int(delay))s (attempt \(reconnectAttempts), failures \(consecutiveFailures))")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            guard self.shouldRun else { return }
            // 代次不匹配说明 start() 已发起新连接，跳过这次重连
            guard self.generation == gen else {
                print("[WSClient] stale reconnect (gen \(gen), current \(self.generation)), skipping")
                return
            }
            self.connect()
        }
    }

    // MARK: - URL 构建

    /// https://host → wss://host/api/ws?token=xxx
    private func buildWSURL(serverURL: String, token: String) -> URL? {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("http://") { s = "ws://" + s.dropFirst(7) }
        else if s.hasPrefix("https://") { s = "wss://" + s.dropFirst(8) }
        else if !s.hasPrefix("ws://") && !s.hasPrefix("wss://") { s = "wss://" + s }
        if s.hasSuffix("/") { s.removeLast() }
        let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        s += "/api/ws?token=\(encoded)"
        return URL(string: s)
    }

    // MARK: - 接收循环

    /// 带代次标记的接收循环，过期回调不会触发重连
    private func receiveLoop(generation gen: Int) {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            // 切到主线程处理，确保 generation 检查安全
            DispatchQueue.main.async {
                // 如果代次不匹配，说明这是旧连接的回调，忽略
                guard self.generation == gen else {
                    print("[WSClient] stale receive callback (gen \(gen), current \(self.generation)), ignoring")
                    return
                }
                switch result {
                case .failure(let error):
                    self.isConnected = false
                    self.isConnecting = false
                    // 主动断开（stop() 被调用）时不设置 lastError 也不重连，
                    // 避免 iOS 后台强制中断的 "Software caused connection abort" 暴露给用户
                    if self.shouldRun {
                        // 握手被拒（HTTP 4xx/5xx 升级失败）也走这里：URLSession 会把它报成
                        // "There was a bad response from the server."
                        self.lastError = Self.friendly(error)
                        print("[WSClient] receive error: \(error.localizedDescription)")
                        let ns = error as NSError
                        let rejected = ns.domain == NSURLErrorDomain && ns.code == NSURLErrorBadServerResponse
                        self.reconnect()
                        // 401 也会被报成 bad response：连续两次就当登录态过期，先静默续期再重连，
                        // 否则 JWT 一过期 WS 就会永远握手失败，灵动岛再也弹不出来。
                        if rejected && self.consecutiveFailures >= 2 {
                            self.healAuthIfNeeded()
                        }
                    } else {
                        print("[WSClient] connection closed by stop(), ignoring error")
                    }
                case .success(let msg):
                    // 收到任何服务端消息就算握手成功（服务端连上后会先发 hello）
                    self.markConnected()
                    switch msg {
                    case .data(let data):
                        self.handleData(data)
                    case .string(let str):
                        if let data = str.data(using: .utf8) {
                            self.handleData(data)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveLoop(generation: gen)
                }
            }
        }
    }

    /// 把系统错误翻译成人话：握手被拒时 URLSession 只会给 "bad response from the server"
    private static func friendly(_ error: Error) -> String {
        let raw = error.localizedDescription
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorBadServerResponse:
                return "服务端握手失败（HTTP 升级被拒，检查 /api/ws 反代是否放行 Upgrade）"
            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
                return "连接被中断，正在重连"
            case NSURLErrorTimedOut:
                return "连接超时，正在重连"
            case NSURLErrorNotConnectedToInternet:
                return "当前没有网络"
            default:
                break
            }
        }
        return raw
    }

    private func handleData(_ data: Data) {
        lastMessageAt = Date()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let type = json["type"] as? String ?? ""
        switch type {
        case "sms":
            let deviceId = (json["device_id"] as? NSNumber)?.intValue
                ?? (json["device_id"] as? Int) ?? 0
            let deviceName = json["device_name"] as? String ?? ""
            guard deviceId > 0, let smsJson = json["sms"] else { return }
            guard let smsData = try? JSONSerialization.data(withJSONObject: smsJson),
                  let sms = try? JSONDecoder().decode(WSSmsRecord.self, from: smsData) else { return }
            print("[WSClient] received SMS: device=\(deviceId) name=\(deviceName) content=\(String((sms.content ?? "").prefix(60)))")
            self.lastReceivedSMSContent = String((sms.content ?? "").prefix(100))
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            self.lastReceivedSMSTime = formatter.string(from: Date())
            self.onSMS?(deviceId, deviceName, sms)
        case "ack":
            // 订阅确认，记录但不处理
            if let ok = json["ok"] as? Bool, let devId = json["device_id"] as? NSNumber {
                print("[WSClient] subscribe ack: device=\(devId.intValue) ok=\(ok)")
            }
        case "pong":
            break
        default:
            print("[WSClient] unknown message type: \(type)")
        }
    }

    // MARK: - 订阅

    func subscribeAll() {
        let ids = RuleStore.shared.subscribedDeviceIds
        print("[WSClient] subscribeAll: deviceIds = \(ids.map { String($0) }.joined(separator: ","))")
        for id in ids { subscribe(deviceId: id) }
    }

    func subscribe(deviceId: Int) {
        send(["action": "subscribe", "device_id": deviceId])
    }

    func unsubscribe(deviceId: Int) {
        send(["action": "unsubscribe", "device_id": deviceId])
    }

    private func send(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(str)) { error in
            if let error = error {
                print("[WSClient] send error: \(error.localizedDescription)")
            }
        }
    }

    private func startPing() {
        pingTimer?.invalidate()
        // Timer 必须在主线程创建才能在主 RunLoop 上调度
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            // 死连接探测：pong 都收不到的连接，直接掐掉重连（比等系统超时快得多）
            if self.isConnected, Date().timeIntervalSince(self.lastMessageAt) > 75 {
                print("[WSClient] no message for 75s, forcing reconnect")
                self.lastError = "连接静默超时，正在重连"
                self.task?.cancel(with: .goingAway, reason: nil)
                self.task = nil
                self.isConnected = false
                self.reconnect()
                return
            }
            self.send(["action": "ping"])
        }
    }
}
