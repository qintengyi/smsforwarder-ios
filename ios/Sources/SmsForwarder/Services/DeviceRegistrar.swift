import Foundation
import Observation
import UIKit

/// iPhone 本机「自动注册 / 自动匹配」
///
/// 和安卓模块是同一套逻辑：
/// 1. 先用本地设备令牌去面板自检（GET /api/ios/device），有效就直接用；
/// 2. 没有令牌 / 令牌失效，就用本机硬件标识当注册码提交 `POST /agent/register`（type=ios）；
/// 3. 服务端如果发现这个硬件标识以前批准过，会直接返回原设备令牌（无感复用）；
/// 4. 否则申请进入待审批，本机每 8 秒轮询一次结果，管理员在 QQ / 面板点同意后自动拿到令牌并开始上报。
@Observable
final class DeviceRegistrar {
    static let shared = DeviceRegistrar()

    enum Phase: Equatable {
        case idle
        case verifying
        case registering
        case waitingApproval(requestId: Int)
        case approved(deviceId: Int)
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "未开始"
            case .verifying: return "校验现有令牌…"
            case .registering: return "提交注册申请…"
            case .waitingApproval(let id): return "等待管理员审批（申请 #\(id)）"
            case .approved(let id): return "已接入面板（设备 #\(id)）"
            case .failed(let msg): return "注册失败：\(msg)"
            }
        }

        var color: String {
            switch self {
            case .approved: return "green"
            case .failed: return "red"
            case .waitingApproval: return "orange"
            default: return "secondary"
            }
        }
    }

    var phase: Phase = .idle
    var message: String = ""
    var isBusy: Bool = false

    private let store = LocalReportStore.shared
    private let settingsStore = SettingsStore.shared
    private var pollTask: Task<Bool, Never>?
    private var running: Task<Bool, Never>?

    private let requestIdKey = "io.smsforwarder.register.requestId"
    private let pollTokenKey = "io.smsforwarder.register.pollToken"

    // MARK: - 设备信息

    /// 本机硬件标识（identifierForVendor 在删 App 重装后会变，但同一次安装内稳定）
    var hwID: String {
        UIDevice.current.identifierForVendor?.uuidString
            ?? UIDevice.current.name + "-" + LocalReporter.hardwareIdentifier()
    }

    var modelName: String { LocalReporter.hardwareIdentifier() }

    var osName: String { "iOS \(UIDevice.current.systemVersion)" }

    var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.5"
    }

    /// 面板根地址（注册与自检都走面板，不用上报域名，避免反代路径差异）
    private var panelBase: String {
        var s = settingsStore.settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty {
            // 没登录过就用上报域名反推
            s = SmsForwarderAPI.deviceAPIBase(from: store.settings.reportURL)
            if let range = s.range(of: "/api/ios") {
                s = String(s[s.startIndex..<range.lowerBound])
            }
        }
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    var hasToken: Bool {
        !store.settings.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - 对入口

    /// 确保本机已经注册并被面板认可。返回 true 表示拿到了可用设备令牌。
    @discardableResult
    func ensureRegistered(forceNewToken: Bool = false) async -> Bool {
        if let running { return await running.value }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.run(forceNewToken: forceNewToken)
        }
        running = task
        let ok = await task.value
        running = nil
        return ok
    }

    /// 只跑一次「校验 + 提交注册」，不阻塞等审批（发短信这类即时动作用）
    /// 返回 true 表示现在就有可用设备令牌。
    func ensureRegisteredQuick() async -> Bool {
        if hasToken, await verifyExistingToken() { return true }
        saveToken("")
        switch await submitRegister() {
        case .approved(let deviceID, let token, let name):
            saveToken(token)
            await MainActor.run {
                self.phase = .approved(deviceId: deviceID)
                self.message = "已自动匹配到面板设备「\(name)」"
            }
            return true
        case .pending(let requestID, let pollToken):
            storePoll(requestID, pollToken)
            await MainActor.run {
                self.phase = .waitingApproval(requestId: requestID)
                self.message = "已提交注册申请 #\(requestID)，等管理员在 QQ / 面板点同意"
            }
            pollTask?.cancel()
            pollTask = Task { [weak self] in
                guard let self else { return false }
                return await self.waitForApproval(requestID: requestID, pollToken: pollToken)
            }
            return false
        case .rejected(let reason):
            await MainActor.run {
                self.phase = .failed(reason)
                self.message = reason
            }
            return false
        case .failure(let err):
            await MainActor.run {
                self.phase = .failed(err)
                self.message = err
            }
            return false
        }
    }

    private func run(forceNewToken: Bool) async -> Bool {
        await MainActor.run { self.isBusy = true }

        // 1. 已有令牌：先自检
        if !forceNewToken, hasToken {
            await MainActor.run { self.phase = .verifying }
            if await verifyExistingToken() {
                await MainActor.run { self.isBusy = false }
                return true
            }
            print("[Registrar] 现有令牌无效，重新走注册")
            saveToken("")
        }

        // 2. 提交注册申请（同一台机器只会有一条申请，服务端幂等）
        await MainActor.run { self.phase = .registering }
        let result = await processRegister()
        await MainActor.run { self.isBusy = false }
        return result
    }

    private func processRegister() async -> Bool {
        switch await submitRegister() {
        case .approved(let deviceID, let token, let name):
            saveToken(token)
            await MainActor.run {
                self.phase = .approved(deviceId: deviceID)
                self.message = "已自动匹配到面板设备「\(name)」"
            }
            return true
        case .pending(let requestID, let pollToken):
            storePoll(requestID, pollToken)
            await MainActor.run {
                self.phase = .waitingApproval(requestId: requestID)
                self.message = "已提交申请 #\(requestID)，等管理员在 QQ / 面板点同意"
            }
            return await waitForApproval(requestID: requestID, pollToken: pollToken)
        case .rejected(let reason):
            await MainActor.run {
                self.phase = .failed(reason)
                self.message = reason
            }
            return false
        case .failure(let err):
            await MainActor.run {
                self.phase = .failed(err)
                self.message = err
            }
            return false
        }
    }

    // MARK: - 自检

    private func verifyExistingToken() async -> Bool {
        guard let url = URL(string: panelBase + "/api/ios/device") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        req.setValue(store.settings.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines),
                     forHTTPHeaderField: "X-Device-Token")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        guard http.statusCode == 200 else { return false }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code == 200,
           let d = obj["data"] as? [String: Any] {
            let id = (d["id"] as? NSNumber)?.intValue ?? 0
            let name = d["name"] as? String ?? "iPhone"
            await MainActor.run {
                self.phase = .approved(deviceId: id)
                self.message = "令牌有效，已匹配面板设备「\(name)」"
            }
            return true
        }
        return false
    }

    // MARK: - 注册

    private enum RegisterResult {
        case approved(deviceID: Int, token: String, name: String)
        case pending(requestID: Int, pollToken: String)
        case rejected(String)
        case failure(String)
    }

    private func submitRegister() async -> RegisterResult {
        guard let url = URL(string: panelBase + "/agent/register") else {
            return .failure("面板地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "code": hwID,
            "type": "ios",
            "hw_id": hwID,
            "name": UIDevice.current.name,
            "model": modelName,
            "os": osName,
            "firmware": appVersion,
            "extra_mark": "ios-app"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure("请求构造失败")
        }
        req.httpBody = data

        guard let (raw, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else {
            return .failure("网络请求失败")
        }
        guard http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let d = obj["data"] as? [String: Any] else {
            let text = String(data: raw, encoding: .utf8) ?? ""
            return .failure("面板返回 \(http.statusCode) \(text.prefix(60))")
        }

        let status = (d["status"] as? String ?? "").lowercased()
        let token = d["device_token"] as? String ?? ""
        if status == "approved", !token.isEmpty {
            let id = (d["device_id"] as? NSNumber)?.intValue ?? 0
            let name = d["device_name"] as? String ?? UIDevice.current.name
            return .approved(deviceID: id, token: token, name: name)
        }
        if status == "rejected" {
            return .rejected(d["reason"] as? String ?? "管理员拒绝了本次申请")
        }
        let requestID = (d["request_id"] as? NSNumber)?.intValue ?? 0
        let pollToken = d["poll_token"] as? String ?? ""
        guard requestID > 0, !pollToken.isEmpty else {
            return .failure("注册响应缺少 request_id")
        }
        return .pending(requestID: requestID, pollToken: pollToken)
    }

    private func waitForApproval(requestID: Int, pollToken: String) async -> Bool {
        pollTask?.cancel()
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            let deadline = Date().addingTimeInterval(25 * 60)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if Task.isCancelled { break }
                guard let url = URL(string: self.panelBase + "/agent/register/status?id=\(requestID)&poll_token=\(pollToken)") else { break }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.timeoutInterval = 12
                guard let (raw, response) = try? await URLSession.shared.data(for: req),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                      let d = obj["data"] as? [String: Any] else { continue }
                let status = (d["status"] as? String ?? "").lowercased()
                if status == "approved" {
                    let token = d["device_token"] as? String ?? ""
                    let id = (d["device_id"] as? NSNumber)?.intValue ?? 0
                    if !token.isEmpty {
                        self.saveToken(token)
                        self.clearPollState()
                        await MainActor.run {
                            self.phase = .approved(deviceId: id)
                            self.message = "审批通过，已开始上报"
                        }
                        return true
                    }
                } else if status == "rejected" || status == "expired" {
                    self.clearPollState()
                    await MainActor.run {
                        let reason = status == "rejected"
                            ? (d["reason"] as? String ?? "管理员拒绝了本次申请")
                            : "申请已过期，请重新提交"
                        self.phase = .failed(reason)
                        self.message = reason
                    }
                    return false
                }
            }
            return false
        }
        pollTask = task
        return await task.value
    }

    /// 继续上次没审批完的申请（App 重开时调用）
    func resumePendingIfAny() {
        let id = UserDefaults.standard.integer(forKey: requestIdKey)
        let token = UserDefaults.standard.string(forKey: pollTokenKey) ?? ""
        guard id > 0, !token.isEmpty, !hasToken else { return }
        phase = .waitingApproval(requestId: id)
        Task { _ = await waitForApproval(requestID: id, pollToken: token) }
    }

    func cancel() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - 存储

    private func saveToken(_ token: String) {
        var s = store.settings
        s.deviceToken = token
        store.settings = s
        LocalReporter.shared.apply()
    }

    private func storePoll(_ id: Int, _ token: String) {
        UserDefaults.standard.set(id, forKey: requestIdKey)
        UserDefaults.standard.set(token, forKey: pollTokenKey)
    }

    private func clearPollState() {
        UserDefaults.standard.removeObject(forKey: requestIdKey)
        UserDefaults.standard.removeObject(forKey: pollTokenKey)
    }
}
