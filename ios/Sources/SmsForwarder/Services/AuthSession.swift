import Foundation
import Observation
import UIKit

/// 登录态自愈
///
/// 以前的毛病：面板 JWT 过期后，客户端只会在各个页面弹「登录已过期」，
/// 用户得自己退出再登。现在统一由这里接管：
///
/// 1. 请求前先看 JWT 的 exp，快过期就先续期；
/// 2. 任何接口回 401，先尝试用上次 OIDC 登录拿到的 refresh_token 静默换新 JWT，
///    换到就地重放原请求，界面完全无感；
/// 3. refresh_token 也不行了（被吊销/过期），清掉登录态回到登录页，
///    并打上「需要重新验证」标记，登录页会自动拉起上次账号的 OIDC 授权，
///    用户只要在 QQ 里点一下验证链接就能回来。
@Observable
final class AuthSession {
    static let shared = AuthSession()

    /// 是否正在自愈（界面上显示「登录续期中…」）
    var isHealing: Bool = false
    /// 累计自愈次数
    var healCount: Int = 0
    /// 最近一次自愈结果（给设置页展示）
    var lastResult: String = "尚未触发"
    /// 最近一次自愈时间
    var lastHealAt: Date?

    /// 续期失败、需要回登录页时回调（AppStateManager 接线）
    var onLoggedOut: (() -> Void)?
    /// 续期成功、登录态恢复时回调
    var onRestored: (() -> Void)?

    /// 需要自动重新验证的标记，登录页读取后自动拉起 OIDC
    static let needsReauthKey = "io.smsforwarder.needsReauth"

    private let store = SettingsStore.shared
    private var inflight: Task<Bool, Never>?

    private init() {}

    // MARK: - JWT 过期判断

    /// 解析 JWT 的 exp（秒），失败返回 nil
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = obj["exp"] as? NSNumber else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    /// 当前 token 是否已过期（留 60 秒余量）
    var isTokenExpired: Bool {
        guard let token = store.settings.token, !token.isEmpty else { return false }
        guard let exp = Self.jwtExpiry(token) else { return false }
        return exp.timeIntervalSinceNow < 60
    }

    // MARK: - 自愈

    /// 触发一次自愈；并发调用会复用同一个任务。返回 true 表示登录态已恢复。
    @discardableResult
    func heal(reason: String) async -> Bool {
        if let inflight { return await inflight.value }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.performHeal(reason: reason)
        }
        inflight = task
        let ok = await task.value
        inflight = nil
        return ok
    }

    private func performHeal(reason: String) async -> Bool {
        await MainActor.run {
            self.isHealing = true
            self.healCount += 1
        }
        log("开始自愈：\(reason)")

        let settings = store.settings
        var healed = false

        if let refresh = settings.refreshToken, !refresh.isEmpty {
            do {
                let result = try await OIDCManager.shared.refreshPanelJWT(
                    panelURL: settings.serverURL,
                    refreshToken: refresh
                )
                store.saveLogin(
                    token: result.jwt,
                    username: result.username ?? settings.username ?? "OIDC用户",
                    refreshToken: result.refreshToken ?? refresh
                )
                log("静默续期成功")
                await MainActor.run {
                    self.isHealing = false
                    self.lastHealAt = Date()
                    self.lastResult = "续期成功（\(reason)）"
                    self.onRestored?()
                }
                healed = true
            } catch {
                log("静默续期失败：\(error.localizedDescription)")
            }
        } else {
            log("没有 refresh_token，只能走重新验证")
        }

        if !healed {
            await MainActor.run {
                // 清掉失效的 token（保留用户名与面板地址，供自动重登使用）
                self.store.clearLogin()
                UserDefaults.standard.set(true, forKey: Self.needsReauthKey)
                self.isHealing = false
                self.lastHealAt = Date()
                self.lastResult = "登录已失效，已回到登录页等待重新验证"
                self.onLoggedOut?()
            }
        }
        return healed
    }

    /// 主动登出（用户点击退出登录）：顺便把 refresh_token 一起丢掉
    func userLogout() {
        store.clearLogin()
        UserDefaults.standard.set(false, forKey: Self.needsReauthKey)
        lastResult = "已退出登录"
    }

    /// 登录页处理完自动重登标记后调用
    func consumeReauthFlag() -> Bool {
        let need = UserDefaults.standard.bool(forKey: Self.needsReauthKey)
        if need { UserDefaults.standard.set(false, forKey: Self.needsReauthKey) }
        return need
    }

    private func log(_ msg: String) {
        print("[AuthSession] \(msg)")
    }
}
