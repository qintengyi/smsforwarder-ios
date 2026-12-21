import SwiftUI
import Observation

// MARK: - 设置 ViewModel

@Observable
final class SettingsViewModel {
    var serverURL: String
    var isTesting: Bool = false
    var showAlert: Bool = false
    var alertTitle: String = ""
    var alertMessage: String = ""
    var showLogoutConfirm: Bool = false

    private let store = SettingsStore.shared
    private let api = SmsForwarderAPI.shared
    var appState: AppStateManager?

    init() {
        let settings = store.settings
        self.serverURL = settings.serverURL
    }

    func save() {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = store.settings
        settings.serverURL = trimmed
        store.save(settings)
        alertTitle = "已保存"
        alertMessage = "面板地址已保存。"
        showAlert = true
    }

    func testConnection() async {
        isTesting = true
        defer { isTesting = false }
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = store.settings
        settings.serverURL = trimmed
        store.save(settings)
        do {
            let devices = try await api.fetchDevices()
            alertTitle = "连接成功"
            alertMessage = "面板已响应，当前共有 \(devices.count) 台设备。"
            showAlert = true
        } catch {
            alertTitle = "连接失败"
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    func logout() {
        appState?.logout()
    }
}

// MARK: - 设置视图

struct SettingsView: View {
    @Environment(AppStateManager.self) private var appState
    @State private var vm = SettingsViewModel()
    @State private var monitoringEnabled: Bool = false
    @State private var islandEnabled: Bool = false
    @State private var islandStandby: Bool = true

    var body: some View {
        Form {
            Section {
                TextField("https://smsf.xiaoyyua.top", text: $vm.serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("面板地址")
            } footer: {
                Text("填入 SmsForwarder 控制面板的完整地址。")
            }

            Section {
                Button {
                    vm.save()
                } label: {
                    Label("保存设置", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }

                Button {
                    Task { await vm.testConnection() }
                } label: {
                    HStack {
                        if vm.isTesting {
                            ProgressView()
                                .padding(.trailing, 4)
                        }
                        Label(vm.isTesting ? "测试中..." : "测试连接", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(vm.isTesting)
            }

            Section {
                if let username = SettingsStore.shared.settings.username {
                    HStack {
                        Image(systemName: "person.circle.fill")
                            .foregroundStyle(.blue)
                        Text(username)
                            .font(.body)
                        Spacer()
                        Text("已登录")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                Button(role: .destructive) {
                    vm.showLogoutConfirm = true
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                        .frame(maxWidth: .infinity)
                }
            } header: {
                Text("账号")
            }

            Section {
                let audit = PermissionAudit.shared
                ForEach(audit.items) { item in
                    HStack(alignment: .top) {
                        Image(systemName: item.granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(item.granted ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                if audit.items.isEmpty {
                    Text("尚未体检")
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await audit.run() }
                } label: {
                    HStack {
                        if audit.isRunning { ProgressView().padding(.trailing, 4) }
                        Label(audit.isRunning ? "检查中…" : "重新体检并申请缺失权限", systemImage: "checklist")
                    }
                }
                .disabled(audit.isRunning)
                Button {
                    audit.openSystemSettings()
                } label: {
                    Label("打开系统设置补齐权限", systemImage: "gear")
                }
            } header: {
                Text("权限体检")
            } footer: {
                Text("冷启动时会自动检查通知、定位（含后台定位）、后台刷新、实时活动这几项，缺什么当场向你申请。系统拒绝过后不会再弹窗，只能在这里点「打开系统设置」手动打开。")
            }

            Section {
                let auth = AuthSession.shared
                HStack {
                    Text("登录自愈")
                    Spacer()
                    Text(auth.isHealing ? "续期中…" : "待命")
                        .foregroundStyle(auth.isHealing ? .orange : .secondary)
                }
                HStack {
                    Text("累计自愈")
                    Spacer()
                    Text("\(auth.healCount) 次").foregroundStyle(.secondary)
                }
                if let at = auth.lastHealAt {
                    HStack {
                        Text("最近自愈")
                        Spacer()
                        Text(Self.timeText(at)).foregroundStyle(.secondary)
                    }
                }
                HStack(alignment: .top) {
                    Text("结果")
                    Spacer()
                    Text(auth.lastResult)
                        .font(.caption)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("静默续期凭据")
                    Spacer()
                    Text(SettingsStore.shared.settings.refreshToken == nil ? "无（失效后会回到登录页重新验证）" : "已有 refresh_token")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("登录状态")
            } footer: {
                Text("面板登录过期时不再等页面报错：先用 refresh_token 静默换新 token，换不到才回登录页，并自动用上次账号拉起 QQ 验证。")
            }

            Section {
                Toggle(isOn: $islandEnabled) {
                    Label("灵动岛额外显示（可选）", systemImage: "platter.filled.top.iphone")
                }
                .onChange(of: islandEnabled) { _, value in
                    LiveActivityManager.shared.setIslandEnabled(value)
                }

                if islandEnabled {
                    Toggle(isOn: $islandStandby) {
                        Label("常驻待命（保证能进岛）", systemImage: "shield.lefthalf.filled")
                    }
                    .onChange(of: islandStandby) { _, value in
                        LiveActivityManager.shared.setStandbyEnabled(value)
                    }
                }

                NavigationLink {
                    CodeRulesView()
                } label: {
                    Label("订阅规则", systemImage: "list.bullet.rectangle")
                }

                Toggle(isOn: $monitoringEnabled) {
                    Label("后台监听验证码", systemImage: "wave.3.right")
                }
                .onChange(of: monitoringEnabled) { _, value in
                    UserDefaults.standard.set(value, forKey: "io.smsforwarder.monitoringEnabled")
                    MonitoringCoordinator.shared.apply()
                }
            } header: {
                Text("验证码通知")
            } footer: {
                Text("默认只用系统通知：收到匹配规则的验证码就弹一条「验证码 - 项目名」，前台后台都会弹，点通知直接进 App。\n只有在想额外上灵动岛时才打开上面的开关（必须配合「常驻待命」，否则后台新建的活动进不了岛）。后台监听需要登录面板并保持定位/画中画保活。")
            }

            Section {
                let ws = WebSocketClient.shared
                let poller = BackgroundPoller.shared
                let ka = KeepAliveManager.shared
                let la = LiveActivityManager.shared
                let mc = MonitoringCoordinator.shared
                let rs = RuleStore.shared

                InfoRow(title: "监听开关", value: mc.enabled ? "已开启" : "未开启",
                        color: mc.enabled ? .green : .secondary)
                InfoRow(title: "订阅规则", value: rs.rules.isEmpty ? "无（需添加）" : "\(rs.rules.count) 条",
                        color: rs.rules.isEmpty ? .red : .secondary)
                if !rs.rules.isEmpty {
                    InfoRow(title: "订阅设备",
                            value: rs.subscribedDeviceIds.isEmpty ? "无" : rs.subscribedDeviceIds.map { String($0) }.joined(separator: ","),
                            mono: true)
                }
                InfoRow(title: "定位保活", value: ka.isKeepingAlive ? "运行中" : "未运行",
                        color: ka.isKeepingAlive ? .green : .red)
                if ka.isKeepingAlive {
                    InfoRow(title: "保活启动于", value: ka.startedAt)
                    InfoRow(title: "定位授权", value: ka.authStatus)
                    if !ka.lastWakeTime.isEmpty {
                        InfoRow(title: "最近唤醒", value: ka.lastWakeTime)
                    }
                    InfoRow(title: "唤醒次数", value: "\(ka.wakeCount)")
                }
                if !ka.lastError.isEmpty {
                    InfoRow(title: "保活错误", value: ka.lastError, color: .red, mono: true)
                }
                InfoRow(title: "WS 连接",
                        value: ws.isConnected ? "已连接" : (ws.isConnecting ? "连接中…" : "未连接"),
                        color: ws.isConnected ? .green : (ws.isConnecting ? .orange : .red))
                Button {
                    ws.restart()
                } label: {
                    Label("立即重连 WebSocket", systemImage: "arrow.triangle.2.circlepath")
                }
                InfoRow(title: "WS 失败次数", value: "\(ws.failCount)")
                if let at = ws.lastConnectedAt {
                    InfoRow(title: "WS 最近连上", value: Self.timeText(at))
                }
                InfoRow(title: "后台轮询", value: poller.isPolling ? "运行中" : "已停止",
                        color: poller.isPolling ? .green : .secondary)
                if poller.isPolling {
                    InfoRow(title: "轮询次数", value: "\(poller.pollCount)")
                    if !poller.lastPollTime.isEmpty {
                        InfoRow(title: "上次轮询", value: poller.lastPollTime)
                    }
                }
                InfoRow(title: "WS 连接次数", value: "\(ws.connectCount)")
                InfoRow(title: "灵动岛可用",
                        value: la.activitiesEnabled ? "是" : "否（系统设置中未开启）",
                        color: la.activitiesEnabled ? .green : .secondary)
                InfoRow(title: "活动状态",
                        value: la.activeCount == 0 ? "无活动" : "\(la.activeCount) 个 · \(la.showingStandby ? "待命" : "验证码")",
                        color: la.activeCount == 0 ? .secondary : .green)
                Button {
                    LiveActivityManager.shared.openSystemNotificationSettings()
                } label: {
                    HStack {
                        Text("通知权限")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(la.notificationAuthorized ? "已授权" : "未授权 · 点此开启")
                            .foregroundStyle(la.notificationAuthorized ? .green : .red)
                    }
                }
                if !la.lastUpdatePath.isEmpty {
                    InfoRow(title: "更新路径", value: la.lastUpdatePath, mono: true)
                }
                if la.pendingCount > 0 {
                    InfoRow(title: "待显示", value: "\(la.pendingCount) 条排队", color: .orange)
                }
                if let err = ws.lastError, !err.isEmpty {
                    InfoRow(title: "WS 错误", value: err, color: .red, mono: true)
                }
                if !ws.lastReceivedSMSContent.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最后收到短信").font(.caption).foregroundStyle(.secondary)
                        Text("[\(ws.lastReceivedSMSTime)] \(ws.lastReceivedSMSContent)")
                            .font(.caption2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !la.lastDebugLog.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近日志").font(.caption).foregroundStyle(.secondary)
                        Text(la.lastDebugLog)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Button {
                    la.testActivity()
                } label: {
                    Label("发一条测试通知", systemImage: "bell.badge")
                        .frame(maxWidth: .infinity)
                }

                if islandEnabled {
                    Button {
                        la.resetAndRearm()
                    } label: {
                        Label("重置灵动岛并重新待命", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                }
            } header: {
                Text("运行状态")
            } footer: {
                Text("前台 WebSocket + HTTP 轮询双保险，后台仅 HTTP 轮询。定位保活使用基站定位（极低功耗）。长条错误信息会整行折行显示，不再挤在右边。")
            }

            Section {
                Text("iOS App 通过控制面板的 JSON API 获取数据。面板管理多台 SmsForwarder 设备，登录后可在仪表盘切换设备。所有数据请求通过面板代理转发到设备。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("说明")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(.systemGroupedBackground))
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.bar, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
            .scrollDismissesKeyboard(.interactively)
        .alert(vm.alertTitle, isPresented: $vm.showAlert, actions: {
            Button("好") {}
        }, message: {
            Text(vm.alertMessage)
        })
        .alert("退出登录", isPresented: $vm.showLogoutConfirm, actions: {
            Button("取消", role: .cancel) {}
            Button("退出", role: .destructive) {
                vm.logout()
            }
        }, message: {
            Text("退出后将返回登录页面，需要重新输入用户名和密码。")
        })
        .onAppear {
            vm.appState = appState
            monitoringEnabled = UserDefaults.standard.object(forKey: "io.smsforwarder.monitoringEnabled") as? Bool ?? false
            islandEnabled = LiveActivityManager.shared.islandEnabled
            islandStandby = LiveActivityManager.shared.standbyEnabled
        }
    }
}

#Preview {
    NavigationStack {
        SettingsView()
            .environment(AppStateManager())
    }
}

private extension SettingsView {
    static func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: date)
    }
}
