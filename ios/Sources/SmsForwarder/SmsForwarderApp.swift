import SwiftUI
import Observation

/// 全局应用状态管理
@Observable
final class AppStateManager {
    var isLoggedIn: Bool
    var deviceStore: DeviceStore

    private let store = SettingsStore.shared

    init() {
        let ds = DeviceStore.shared
        ds.restoreFromStorage()
        self.deviceStore = ds
        self.isLoggedIn = store.settings.isLoggedIn

        // 登录态自愈接线：续期成功留在主界面，续期失败回登录页并自动重新验证
        AuthSession.shared.onLoggedOut = { [weak self] in
            self?.isLoggedIn = false
            self?.deviceStore.clear()
        }
        AuthSession.shared.onRestored = { [weak self] in
            guard let self else { return }
            Task { await self.onLoginSuccess() }
        }
    }

    func refreshAuthState() {
        isLoggedIn = store.settings.isLoggedIn
    }

    /// 登录成功后初始化设备列表
    func onLoginSuccess() async {
        refreshAuthState()
        deviceStore.restoreFromStorage()
        try? await deviceStore.fetch()
    }

    func logout() {
        AuthSession.shared.userLogout()
        deviceStore.clear()
        isLoggedIn = false
    }
}

/// SmsForwarder iOS 应用入口
@main
struct SmsForwarderApp: App {
    @State private var appState = AppStateManager()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 统一原生控件外观（Tab/导航/输入区），消除切换时的黑块与硬边
        AppAppearance.apply()
        // 后台刷新任务必须在启动完成前注册
        ReportBackgroundScheduler.register()
        // 首次启动补一条「本机 iPhone」验证码规则，保证快捷指令短信能直接上岛
        RuleStore.shared.ensureDefaultLocalRule()
        // 2.9 起以系统通知为主：一次性关掉老版本遗留的灵动岛开关，并清掉残留活动
        if !UserDefaults.standard.bool(forKey: "io.smsforwarder.islandMigrated29") {
            UserDefaults.standard.set(false, forKey: "io.smsforwarder.codeIslandEnabled")
            UserDefaults.standard.set(true, forKey: "io.smsforwarder.islandMigrated29")
            LiveActivityManager.shared.endAll()
        }
    }

    var body: some Scene {
        WindowGroup {
            if appState.isLoggedIn {
                ContentView()
                    .environment(appState)
                    .onOpenURL { url in
                        // 快捷指令命中短信关键字后调起 App：smsforwarder://sms?text=...
                        ShortcutSMS.shared.handle(url)
                    }
                    .task {
                        // 冷启动一次性权限体检（缺什么当场申请，只跑一次）
                        PermissionAudit.shared.auditOnLaunch()
                        MonitoringCoordinator.shared.setup()
                        LocalReporter.shared.apply()
                        PiPKeepAlive.shared.autoStartIfNeeded()
                        // 挂上常驻待命活动：后台来验证码只需 update，灵动岛必弹
                        LiveActivityManager.shared.onForeground()
                        LiveActivityManager.shared.startHeartbeat()
                    }
            } else {
                LoginView()
                    .environment(appState)
                    .onOpenURL { url in
                        ShortcutSMS.shared.handle(url)
                    }
                    .onAppear {
                        appState.refreshAuthState()
                    }
                    .task {
                        PermissionAudit.shared.auditOnLaunch()
                        // 未登录也要跑本机上报（设备令牌鉴权，与面板登录无关）
                        LocalReporter.shared.apply()
                        PiPKeepAlive.shared.autoStartIfNeeded()
                        LiveActivityManager.shared.onForeground()
                    }
            }
        }
        .onChange(of: appState.isLoggedIn) { _, loggedIn in
            if loggedIn {
                MonitoringCoordinator.shared.setup()
            } else {
                MonitoringCoordinator.shared.onLogout()
            }
            LocalReporter.shared.apply()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                MonitoringCoordinator.shared.onBackground()
                ReportBackgroundScheduler.schedule()
                // 进后台时确保画中画已拉起（若开关打开）
                if PiPKeepAlive.shared.enabled && !PiPKeepAlive.shared.isActive {
                    PiPKeepAlive.shared.start()
                }
            case .active:
                MonitoringCoordinator.shared.onForeground()
                LiveActivityManager.shared.startHeartbeat()
                LocalReporter.shared.apply()
                PiPKeepAlive.shared.autoStartIfNeeded()
                // 回到前台顺手复查权限（用户可能刚在系统设置里改过）
                PermissionAudit.shared.refreshStatuses()
            default:
                break
            }
        }
    }
}
