import SwiftUI
import UIKit

// MARK: - 本机监控上报

/// iPhone 自身状态上报：把本机电量 / 充电 / 网络 / 定位 / 型号推到面板
///
/// iPhone 无法被面板反向调用，所以这里走「主动上报」：面板 iOS 设备页展示最新快照。
struct LocalReportView: View {
    @State private var reporter = LocalReporter.shared
    @State private var pip = PiPKeepAlive.shared
    @State private var shortcuts = ShortcutSMS.shared
    @State private var registrar = DeviceRegistrar.shared
    @State private var enabled: Bool = false
    @State private var reportURL: String = LocalReportSettings.default.reportURL
    @State private var token: String = ""
    @State private var interval: Int = 300
    @State private var showSaved: Bool = false
    @State private var loaded = false

    private let intervals: [IntervalOption] = [
        IntervalOption(id: 60, label: "1 分钟"),
        IntervalOption(id: 300, label: "5 分钟"),
        IntervalOption(id: 900, label: "15 分钟"),
        IntervalOption(id: 1800, label: "30 分钟")
    ]

    var body: some View {
        Form {
            Section {
                Toggle("开启本机上报", isOn: $enabled)
            } header: {
                Text("本机监控")
            } footer: {
                Text("开启后，App 会定期把本机电量、充电状态、网络、定位和机型上报到面板，与安卓设备一起在「设备管理」里查看。")
            }

            Section {
                TextField("上报地址", text: $reportURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                HStack {
                    Text("设备令牌")
                    Spacer()
                    Text(token.isEmpty ? "未绑定" : "已绑定 \(token.prefix(8))…")
                        .font(.caption)
                        .foregroundStyle(token.isEmpty ? .red : .green)
                }

                Button {
                    Task {
                        let ok = await registrar.ensureRegistered()
                        token = LocalReportStore.shared.settings.deviceToken
                        reporter.apply()
                        if ok { Task { await reporter.reportNow(reason: "注册完成后首次上报") } }
                    }
                } label: {
                    HStack {
                        if registrar.isBusy {
                            ProgressView().padding(.trailing, 4)
                        }
                        Label(registrar.isBusy ? "注册中…" : "自动注册 / 匹配本机", systemImage: "iphone.badge.play")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(registrar.isBusy)

                if registrar.phase != .idle {
                    HStack(alignment: .top) {
                        Text("接入状态")
                        Spacer()
                        Text(registrar.phase.text)
                            .font(.caption)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(Self.color(of: registrar.phase))
                    }
                    if !registrar.message.isEmpty {
                        Text(registrar.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("设备接入（自动注册）")
            } footer: {
                Text("开启上报时会自动向面板注册本机：面板里已经批准过这台 iPhone 就直接复用原令牌；没有就提交一条申请，管理员在 QQ / 面板点「同意」后自动接上，和安卓模块是同一套流程。")
            }

            Section {
                HStack {
                    SecureField("手动填写设备令牌（可选）", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        if let s = UIPasteboard.general.string {
                            token = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .buttonStyle(.borderless)
                }
            } header: {
                Text("高级")
            } footer: {
                Text("一般不用管。如果自动注册不方便（比如管理员不在），也可以在面板「iOS 设备」里复制令牌粘到这里。")
            }

            Section("上报间隔") {
                Picker("间隔", selection: $interval) {
                    ForEach(intervals) { item in
                        Text(item.label).tag(item.id)
                    }
                }
            }

            Section {
                Button {
                    save()
                } label: {
                    Label("保存并生效", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }

                Button {
                    save()
                    Task { await reporter.reportNow(reason: "手动") }
                } label: {
                    HStack {
                        if reporter.uploading {
                            ProgressView().padding(.trailing, 4)
                        }
                        Label(reporter.uploading ? "上报中..." : "立即上报一次", systemImage: "arrow.up.circle")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(!canReport)
            }

            Section {
                Toggle("隐藏悬浮窗（推荐）", isOn: Binding(
                    get: { pip.hideWindow },
                    set: { pip.hideWindow = $0 }
                ))
                Toggle("画中画后台保活", isOn: Binding(
                    get: { pip.enabled },
                    set: { pip.enabled = $0 }
                ))
                statusRow("画中画状态", pip.isActive ? "运行中" : "未运行",
                          color: pip.isActive ? .green : .secondary)
                if !pip.statusText.isEmpty {
                    Text(pip.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("后台保活")
            } footer: {
                Text("开启后靠画中画 + 静音音频避免 App 被系统立刻挂起。默认把悬浮窗隐藏成 0.1pt（肉眼看不见），保活效果不变；关掉「隐藏悬浮窗」可以恢复可拖动的小状态卡。")
            }

            Section {
                Text(shortcuts.lastResult)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ForEach(shortcuts.history.prefix(3)) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.displaySender).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(Self.timeText(item.receivedAt)).font(.caption2).foregroundStyle(.secondary)
                        }
                        if let name = item.senderName, !name.isEmpty, name != item.sender {
                            Text(item.sender).font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(item.body).font(.caption).lineLimit(2)
                        Text(item.state).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("快捷指令短信（后台直报）")
            } footer: {
                Text("短信由系统「快捷指令」直接上报到面板，不经过 App、不跳转、锁屏也能运行：自动化选「信息」→ 条件「信息包含」关键字 → 用「查找信息」取最新一条 → 「获取 URL 内容」POST 到下面的接口。App 在后台轮询面板，拿到新短信后弹灵动岛并本地通知。")
            }

            Section("对接接口") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("请求地址（POST）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(apiURL)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = apiURL
                    } label: {
                        Label("复制地址", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("设备令牌（已包含在上面的地址里；只有在用请求头时才需要单独填）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(token.isEmpty ? "（还没有令牌，先点上面的「自动注册」）" : token)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = token
                    } label: {
                        Label("复制令牌", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(token.isEmpty)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("请求正文（JSON）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(Self.bodyTemplate)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = Self.bodyTemplate
                    } label: {
                        Label("复制正文模板", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    Text(Self.paramHelp)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("① 取待发短信（推荐：纯文本，不用回执）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(plainURL)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = plainURL
                    } label: {
                        Label("复制纯文本取件地址", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    Text("返回每行一条：id ⇥ 收件人 ⇥ 内容（制表符分隔）。取走即标记已发送，所以快捷指令里不用回执，也不会重复发。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("② 取待发短信（JSON 版，需要回执时用）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(outboxURL)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = outboxURL
                    } label: {
                        Label("复制 JSON 取件地址", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("③ JSON 版发送后回执（POST，把 <id> 换成取到的 id）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(resultURLTemplate)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = resultURLTemplate
                    } label: {
                        Label("复制回执地址", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                }
                Text("令牌已经写在链接里（?token=），快捷指令里不用再加请求头。注意：取件地址里的 token 决定「哪台设备去发」，装在哪台手机上的快捷指令，就用那台手机自己的链接。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("快捷指令取发件队列")
            } footer: {
                Text("把这一节接在你现有的「收到关键字短信 → 上报」快捷指令最后：上报完 → 取件 → 有内容就发送。这样 App 里提交的短信就会由这台 iPhone 真正发出去。")
            }

            Section("运行状态") {
                statusRow("上报任务", reporter.isRunning ? "运行中" : "未运行",
                          color: reporter.isRunning ? .green : .secondary)
                statusRow("最近上报", reporter.lastReportAt.map { Self.timeText($0) } ?? "暂无")
                statusRow("上报次数", "\(reporter.reportCount) 次")
                statusRow("定位权限", reporter.locationAuth)
                if !reporter.lastError.isEmpty {
                    statusRow("最近错误", reporter.lastError, color: .red)
                }
                if !reporter.lastResult.isEmpty {
                    Text(reporter.lastResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let snap = reporter.snapshot {
                Section("本机当前状态") {
                    statusRow("电量", snap.battery < 0 ? "未知" : "\(snap.battery)%")
                    statusRow("充电", snap.batteryState == "charging" ? "充电中"
                              : (snap.batteryState == "full" ? "已充满" : "未充电"))
                    statusRow("网络", snap.network)
                    statusRow("机型", "\(snap.model) · iOS \(snap.osVersion)")
                    if let lat = snap.latitude, let lng = snap.longitude {
                        statusRow("坐标", String(format: "%.5f, %.5f", lat, lng))
                    }
                    if !snap.address.isEmpty {
                        statusRow("地址", snap.address)
                    }
                    statusRow("低电量模式", snap.lowPowerMode ? "已开启" : "关闭")
                }
            }

            Section {
                Text("说明：iOS 不允许普通 App 永久后台常驻。开启上面的「画中画后台保活」后，App 靠画中画 + 静音音频维持后台运行，再叠加定位唤醒和系统后台刷新补报；间隔建议 5 分钟，设太短会被系统限流。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("本机监控上报")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
        .alert("已保存", isPresented: $showSaved) {
            Button("好", role: .cancel) {}
        } message: {
            Text(enabled ? "本机上报已开启，画中画保活已一起打开（可随时关闭）。" : "本机上报已关闭。")
        }
    }

    private var canReport: Bool {
        enabled && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        let s = LocalReportStore.shared.settings
        enabled = s.enabled
        reportURL = s.reportURL
        token = s.deviceToken
        interval = s.interval
        reporter.settings = s
        reporter.apply()
        // 上次提交的注册申请如果还没审批完，进来继续等结果
        registrar.resumePendingIfAny()
    }

    private func save() {
        let s = LocalReportSettings(
            enabled: enabled,
            reportURL: reportURL.trimmingCharacters(in: .whitespacesAndNewlines),
            deviceToken: token.trimmingCharacters(in: .whitespacesAndNewlines),
            interval: interval
        )
        // 开启上报时顺手把画中画保活拉起来，否则进后台几分钟就会被系统挂起、面板显示离线。
        // 用户仍可在上面的开关里随时关掉。
        if enabled && !pip.enabled {
            pip.enabled = true
        }
        reporter.save(s)
        ReportBackgroundScheduler.schedule()
        // 开启上报但还没有设备令牌：直接走自动注册 / 自动匹配
        if enabled && token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task {
                await registrar.ensureRegistered()
                token = LocalReportStore.shared.settings.deviceToken
                reporter.apply()
            }
        }
        showSaved = true
    }

    /// 注册状态配色
    private static func color(of phase: DeviceRegistrar.Phase) -> Color {
        switch phase {
        case .approved: return .green
        case .failed: return .red
        case .waitingApproval: return .orange
        default: return .secondary
        }
    }

    @ViewBuilder
    private func statusRow(_ title: String, _ value: String, color: Color = .primary) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(color)
                .multilineTextAlignment(.trailing)
        }
    }

    private static func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    /// 快捷指令「获取 URL 内容」要 POST 的地址：由上报地址推出（…/api/ios/report → …/api/ios/sms）
    /// 令牌直接拼在 query 里，快捷指令不需要配请求头（服务器同时兼容 X-Device-Token）
    private var apiURL: String {
        var base = ShortcutSMS.smsEndpoint(from: reportURL)?.absoluteString ?? "https://api.xiaoyyua.top/api/ios/sms"
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty, !base.contains("token=") {
            base += (base.contains("?") ? "&" : "?") + "token=" + t
        }
        return base
    }

    /// 快捷指令取发件队列（GET）：令牌直接拼在 query 里，快捷指令不用配请求头
    private var outboxURL: String {
        let base = SmsForwarderAPI.deviceAPIBase(from: reportURL) + "/sms/outbox?limit=5"
        let token = self.token.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? base : base + "&token=" + token
    }

    /// 纯文本取件（推荐）：每行 `id \t 收件人 \t 内容`，取走即算已发送，不用回执、不会重复发
    private var plainURL: String {
        let base = SmsForwarderAPI.deviceAPIBase(from: reportURL) + "/sms/outbox/plain?limit=5"
        let token = self.token.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? base : base + "&token=" + token
    }

    /// 快捷指令回执（POST），把 <id> 换成取到的 id
    private var resultURLTemplate: String {
        let base = SmsForwarderAPI.deviceAPIBase(from: reportURL) + "/sms/outbox/<id>/result"
        let token = self.token.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? base : base + "?token=" + token
    }

    /// 请求正文模板：用「字典」动作按这个结构填入快捷指令变量
    static let bodyTemplate =
        "{\"sender\": \"<发件号码>\", \"sender_name\": \"<发件人名称>\", \"body\": \"<短信正文>\", \"received_at\": <收到时间戳>}"

    static let paramHelp = """
    sender：发件号码（可选）；sender_name：发件人名称，如通讯录里的名字（可选）
    body：短信正文（必填，无需 URL 编码）；received_at：收到时间，秒级时间戳（可选，不填按当前时间）
    请求方法 POST，请求头只留 Content-Type: application/json —— 令牌已经在地址的 ?token= 里了。
    App 在后台轮询到新短信后弹验证码灵动岛；也可以在快捷指令里再加一个「显示通知」直接在锁屏显示验证码。
    """
}

#Preview {
    NavigationStack { LocalReportView() }
}

private struct IntervalOption: Identifiable {
    let id: Int
    let label: String
}


