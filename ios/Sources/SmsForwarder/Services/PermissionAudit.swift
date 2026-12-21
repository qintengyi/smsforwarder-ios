import Foundation
import Observation
import UIKit
import UserNotifications
import CoreLocation
import ActivityKit

/// 冷启动权限体检
///
/// 以前的问题：通知权限没给、定位没给，App 照样跑，等到验证码来了才发现
/// 灵动岛/通知弹不出来。现在冷启动第一屏就一次性把需要的权限全查一遍，
/// 缺的当场向用户申请（系统弹窗），并把这些状态摆到设置页里，
/// 用户点一下就能跳去系统设置补授权。
@Observable
final class PermissionAudit {
    static let shared = PermissionAudit()

    struct Item: Identifiable, Equatable {
        let id: String
        let title: String
        let detail: String
        var granted: Bool
        var canRequest: Bool
    }

    var items: [Item] = []
    var summary: String = "尚未检查"
    var isRunning: Bool = false
    var lastRunAt: Date?

    @ObservationIgnored private let lm = CLLocationManager()
    @ObservationIgnored private let delegate = PermissionLocationDelegate()
    @ObservationIgnored private var ranThisLaunch = false
    @ObservationIgnored private var lastNotifGranted: Bool = false

    private init() {
        lm.delegate = delegate
    }

    /// 本次启动只跑一次（ContentView / LoginView 两处都调用也没事）
    func auditOnLaunch() {
        guard !ranThisLaunch else { return }
        ranThisLaunch = true
        Task { await run() }
    }

    /// 完整体检：先补申请，再刷新状态
    func run() async {
        await MainActor.run { self.isRunning = true }
        await requestNotifications()
        await requestLocation()
        await refreshStatusesAsync()
        await MainActor.run {
            self.isRunning = false
            self.lastRunAt = Date()
            self.summary = self.items.allSatisfy(\.granted) ? "全部已授权" : "有 \(self.items.filter { !$0.granted }.count) 项待授权"
        }
    }

    /// 只刷新状态，不弹系统弹窗（回前台时用）
    func refreshStatuses() {
        Task { await refreshStatusesAsync() }
    }

    // MARK: - 申请

    private func requestNotifications() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            lastNotifGranted = granted
            print("[Permission] 通知权限申请结果: \(granted)")
        case .authorized, .provisional, .ephemeral:
            lastNotifGranted = true
        default:
            lastNotifGranted = false
        }
    }

    private func requestLocation() async {
        let status = lm.authorizationStatus
        if status == .notDetermined {
            await MainActor.run { self.lm.requestWhenInUseAuthorization() }
            // 等系统弹窗被处理（用户点完回来，状态会变）
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        // 「使用期间」拿到后，再补申请「始终」——后台唤醒/保活依赖它
        let after = lm.authorizationStatus
        if after == .authorizedWhenInUse {
            await MainActor.run { self.lm.requestAlwaysAuthorization() }
            try? await Task.sleep(nanoseconds: 800_000_000)
        }
    }

    // MARK: - 状态

    private func refreshStatusesAsync() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let notifGranted: Bool
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: notifGranted = true
        default: notifGranted = false
        }

        let locStatus = lm.authorizationStatus
        let locGranted = (locStatus == .authorizedAlways || locStatus == .authorizedWhenInUse)
        let alwaysGranted = (locStatus == .authorizedAlways)
        let bgRefresh = UIApplication.shared.backgroundRefreshStatus
        let liveOK = ActivityAuthorizationInfo().areActivitiesEnabled

        await MainActor.run {
            self.lastNotifGranted = notifGranted
            self.items = [
                Item(id: "notification",
                     title: "通知权限",
                     detail: notifGranted ? "已授权（验证码可锁屏弹窗）" : "未授权：后台验证码收不到提醒",
                     granted: notifGranted,
                     canRequest: !notifGranted),
                Item(id: "location",
                     title: "定位权限",
                     detail: Self.locationText(locStatus),
                     granted: locGranted,
                     canRequest: !locGranted),
                Item(id: "locationAlways",
                     title: "后台定位（始终允许）",
                     detail: alwaysGranted ? "已允许" : "仅使用期间：锁屏后台唤醒会弱一些",
                     granted: alwaysGranted,
                     canRequest: !alwaysGranted),
                Item(id: "bgrefresh",
                     title: "后台 App 刷新",
                     detail: bgRefresh == .available ? "已开启" : "已关闭：系统后台补报会停",
                     granted: bgRefresh == .available,
                     canRequest: false),
                Item(id: "liveactivity",
                     title: "实时活动（灵动岛）",
                     detail: liveOK ? "可用" : "系统设置里关掉了实时活动",
                     granted: liveOK,
                     canRequest: false)
            ]
        }
    }

    static func locationText(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "未请求"
        case .restricted: return "受系统限制"
        case .denied: return "已拒绝"
        case .authorizedWhenInUse: return "仅使用期间"
        case .authorizedAlways: return "始终允许"
        @unknown default: return "未知"
        }
    }

    /// 跳到本 App 的系统设置页（通知/定位/实时活动都在这里）
    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

/// 只用来接住定位授权变化的代理（PermissionAudit 本身不继承 NSObject）
private final class PermissionLocationDelegate: NSObject, CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        print("[Permission] 定位授权变更: \(manager.authorizationStatus.rawValue)")
    }
}
