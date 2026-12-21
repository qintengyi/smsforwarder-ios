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
                    SecureField("设备令牌", text: $token)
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
                Text("接口与凭据")
            } footer: {
                Text("令牌在面板「iOS 设备」页复制（每台 iPhone 一个）。地址默认走 https://api.xiaoyyua.top/ios/report。")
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
                Text("快捷指令短信")
            } footer: {
                Text("短信不在 App 里直接读，改由系统「快捷指令」命中关键字后调起本 App。自动化选「信息」→ 条件「信息包含」关键字 → 用「查找信息」取最新一条 → 动作「打开 URL」。")
            }

            Section("对接接口") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("URL 模板")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(Self.urlTemplate)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = Self.urlTemplate
                    } label: {
                        Label("复制模板", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("参数说明")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(Self.paramHelp)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
        showSaved = true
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

    /// 快捷指令「打开 URL」要填的模板（尖括号处替换为快捷指令变量）
    static let urlTemplate =
        "smsforwarder://sms?text=<短信正文>&sender=<发件号码>&name=<发件人名称>&time=<收到时间>"

    static let paramHelp = """
    text／body／content：短信正文（必填，需先「URL 编码」；正文很长时可改用 b64=<Base64 编码后的正文>）
    sender／from／phone：发件号码（可选）
    name／sender_name：发件人显示名，如通讯录里的名字（可选）
    time／date／ts：收到时间，支持时间戳或 yyyy-MM-dd HH:mm:ss（可选，缺省为当前时间）
    收到后 App 会立即显示验证码灵动岛，并把短信上报到面板；未填号码和名称时显示「未知号码」。
    """
}

#Preview {
    NavigationStack { LocalReportView() }
}

private struct IntervalOption: Identifiable {
    let id: Int
    let label: String
}
