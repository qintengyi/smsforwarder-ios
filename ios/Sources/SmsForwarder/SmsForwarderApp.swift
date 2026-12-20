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
        store.clearLogin()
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
        // 后台刷新任务必须在启动完成前注册
        ReportBackgroundScheduler.register()
        // 首次启动补一条「本机 iPhone」验证码规则，保证快捷指令短信能直接上岛
        RuleStore.shared.ensureDefaultLocalRule()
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
                        MonitoringCoordinator.shared.setup()
                        LocalReporter.shared.apply()
                        PiPKeepAlive.shared.autoStartIfNeeded()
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
                        // 未登录也要跑本机上报（设备令牌鉴权，与面板登录无关）
                        LocalReporter.shared.apply()
                        PiPKeepAlive.shared.autoStartIfNeeded()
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
                LocalReporter.shared.apply()
                PiPKeepAlive.shared.autoStartIfNeeded()
            default:
                break
            }
        }
    }
}
