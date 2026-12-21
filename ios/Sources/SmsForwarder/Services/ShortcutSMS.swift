import Foundation
import Observation
import UIKit

/// 快捷指令短信通道
///
/// 推荐用法（锁屏也能跑，不跳转 App）：快捷指令「获取 URL 内容」直接 POST 到面板
/// `/api/ios/sms`（请求头 X-Device-Token），App 在后台轮询面板拿到新短信后弹灵动岛。
///
/// 备用用法（App 在前台时才可用）：自动化选「信息」→「信息包含」关键字 →
/// 「查找信息」取最新一条 → 动作「打开 URL」
///   `smsforwarder://sms?text=<短信正文>&sender=<发件号码>&name=<发件人名称>&time=<收到时间>`
///   正文需先「URL 编码」；很长时改用 `b64=<Base64>`；sender / name / time 均可省略
///
/// App 收到 URL 后会：
/// 1. 立即在本地记录；
/// 2. POST 到面板 `/api/ios/sms`（与电量上报同一个设备令牌）；
/// 3. 面板入库后可在「iOS 设备」里看到这条短信。
@Observable
final class ShortcutSMS {
    static let shared = ShortcutSMS()

    private let key = "io.smsforwarder.shortcutSms"
    private let maxHistory = 50

    struct Item: Codable, Identifiable, Equatable {
        var id: UUID = UUID()
        var sender: String = ""
        /// 发件人显示名（通讯录名称），没有则为空
        var senderName: String?
        var body: String = ""
        var receivedAt: Date = Date()
        /// 上报状态描述
        var state: String = "待上报"

        /// 列表 / 灵动岛上展示的发件人：优先名称，其次号码
        var displaySender: String {
            let n = senderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return n.isEmpty ? sender : n
        }
    }

    /// 最近收到的短信（新的在前）
    var history: [Item] = [] {
        didSet { persist() }
    }

    /// 最近一次处理结果
    var lastResult: String = "还没有收到快捷指令短信"

    init() { load() }

    // MARK: - 入口

    /// 处理 `smsforwarder://sms?...`，返回是否识别成功
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "smsforwarder" else { return false }
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let allItems = comps?.queryItems ?? []

        // 灵动岛「复制」按钮：smsforwarder://code/copy?code=123456
        if host == "code" || path.hasPrefix("/code") {
            let code = allItems.first(where: { $0.name.lowercased() == "code" })?.value ?? ""
            guard !code.isEmpty else { return false }
            UIPasteboard.general.string = code
            lastResult = "已复制验证码 \(code)"
            return true
        }

        guard host == "sms" || path == "/sms" || path.hasSuffix("/sms") else { return false }

        let items = allItems

        func pick(_ names: [String]) -> String? {
            for n in names {
                if let v = items.first(where: { $0.name.lowercased() == n })?.value,
                   !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return v
                }
            }
            return nil
        }

        // 有的快捷指令会把整段写成 base64 塞在 text 里，兼容一下
        var text = pick(["text", "body", "content", "sms"]) ?? ""
        if text.isEmpty, let b64 = pick(["b64", "base64"]), let data = Data(base64Encoded: b64),
           let decoded = String(data: data, encoding: .utf8) {
            text = decoded
        }
        guard !text.isEmpty else {
            lastResult = "短信内容为空，已忽略"
            return false
        }

        // 发件人：sender/from/phone 为号码，name/sender_name 为通讯录名称（可选）
        var sender = pick(["sender", "from", "phone", "number"]) ?? ""
        let senderName = pick(["name", "sender_name", "sendername", "contact"]) ?? ""
        if sender.isEmpty { sender = senderName }
        if sender.isEmpty { sender = "未知号码" }
        var received = Date()
        if let t = pick(["time", "date", "ts", "received_at"]) {
            received = Self.parseDate(t) ?? Date()
        }

        let item = Item(sender: sender, senderName: senderName, body: text, receivedAt: received, state: "上报中…")
        history.insert(item, at: 0)
        if history.count > maxHistory { history = Array(history.prefix(maxHistory)) }
        lastResult = "已收到 \(item.displaySender) 的短信，正在上报…"

        // 先上灵动岛（不依赖网络与面板上报结果）
        LiveActivityManager.shared.handleShortcutSMS(
            sender: item.displaySender, body: text, receivedAt: received
        )

        upload(item)
        return true
    }

    // MARK: - 上报面板

    private func upload(_ item: Item) {
        let settings = LocalReportStore.shared.settings
        guard !settings.deviceToken.isEmpty, let url = Self.smsEndpoint(from: settings.reportURL) else {
            mark(item.id, state: "未配置设备令牌，仅本地留存")
            lastResult = "未配置设备令牌，短信只存在本地"
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(settings.deviceToken, forHTTPHeaderField: "X-Device-Token")
        var payload: [String: Any] = [
            "sender": item.sender,
            "body": item.body,
            "received_at": Int(item.receivedAt.timeIntervalSince1970),
            "source": "ios-shortcut"
        ]
        if let name = item.senderName, !name.isEmpty {
            payload["sender_name"] = name
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            DispatchQueue.main.async {
                if let err {
                    self.mark(item.id, state: "上报失败：\(err.localizedDescription)")
                    self.lastResult = "上报失败：\(err.localizedDescription)"
                    return
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(code) {
                    self.mark(item.id, state: "已上报")
                    self.lastResult = "已上报到面板（\(code)）"
                } else {
                    let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    self.mark(item.id, state: "面板返回 \(code)")
                    self.lastResult = "面板返回 \(code)：\(body.prefix(80))"
                }
            }
        }.resume()
    }

    /// `https://api.xiaoyyua.top/api/ios/report` → `https://api.xiaoyyua.top/api/ios/sms`
    static func smsEndpoint(from reportURL: String) -> URL? {
        guard var comps = URLComponents(string: reportURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        var parts = comps.path.split(separator: "/").map(String.init)
        if parts.isEmpty { return nil }
        parts[parts.count - 1] = "sms"
        comps.path = "/" + parts.joined(separator: "/")
        comps.query = nil
        return comps.url
    }

    private func mark(_ id: UUID, state: String) {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return }
        history[idx].state = state
    }

    // MARK: - 持久化

    private func persist() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([Item].self, from: data) else { return }
        history = decoded
    }

    private static func parseDate(_ raw: String) -> Date? {
        if let ts = Double(raw) {
            return Date(timeIntervalSince1970: ts > 1e12 ? ts / 1000 : ts)
        }
        let fmts = ["yyyy-MM-dd HH:mm:ss", "yyyy/MM/dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssZ"]
        for f in fmts {
            let df = DateFormatter()
            df.locale = Locale(identifier: "zh_CN")
            df.dateFormat = f
            if let d = df.date(from: raw) { return d }
        }
        return nil
    }
}
