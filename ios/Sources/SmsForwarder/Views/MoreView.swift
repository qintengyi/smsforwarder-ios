import SwiftUI

// MARK: - 更多视图

struct MoreView: View {
    @Environment(AppStateManager.self) private var appState
    /// 必须显式观察，否则 check() 改了 checking/message 界面不会重绘（点了像没反应）
    @ObservedObject private var updater = UpdateChecker.shared

    var body: some View {
        NavigationStack {
            List {
                // 当前设备信息
                Section("当前设备") {
                    if let device = appState.deviceStore.current {
                        HStack {
                            Image(systemName: "iphone.gen3")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                    .font(.body)
                                if let remark = device.remark, !remark.isEmpty {
                                    Text(remark)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text("ID: \(device.id)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("未选择设备")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task {
                            try? await appState.deviceStore.fetch()
                        }
                    } label: {
                        Label("刷新设备列表", systemImage: "arrow.clockwise")
                    }
                }

                Section("设备功能") {
                    NavigationLink {
                        SMSView()
                    } label: {
                        MoreRow(icon: "message.fill", title: "短信", subtitle: "查看与发送安卓端短信，长短信可看全文", color: .teal)
                    }

                    NavigationLink {
                        BatteryView()
                    } label: {
                        MoreRow(icon: "battery.100", title: "电量", subtitle: "查看电池状态与健康信息", color: .green)
                    }

                    NavigationLink {
                        LocationView()
                    } label: {
                        MoreRow(icon: "location.fill", title: "定位", subtitle: "查看设备位置与地图", color: .blue)
                    }

                    NavigationLink {
                        LocalReportView()
                    } label: {
                        MoreRow(icon: "iphone.radiowaves.left.and.right",
                                title: "本机监控上报",
                                subtitle: "把本机电量/定位/网络推到面板",
                                color: .purple)
                    }
                }

                Section("配置") {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        MoreRow(icon: "gearshape.fill", title: "设置", subtitle: "面板地址与账号", color: .gray)
                    }
                }

                Section("关于") {
                    HStack {
                        Text("当前版本")
                        Spacer()
                        Text(updater.currentVersionText)
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await updater.check(force: true) }
                    } label: {
                        HStack {
                            Label("检查新版本", systemImage: "arrow.down.circle")
                            Spacer()
                            if updater.checking {
                                ProgressView()
                            } else if let latest = updater.latest, latest.hasUpdate {
                                Text("有新版本 \(latest.version)")
                                    .font(.caption).foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    if let note = updater.message {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    if let latest = updater.latest, latest.hasUpdate, let url = URL(string: latest.url) {
                        Link("去下载 \(latest.version)", destination: url)
                            .font(.caption)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AuroraBackground())
            .tint(Theme.accent)
            .navigationTitle("更多")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
    }
}

private struct MoreRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(color.opacity(0.16))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(color)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

#Preview {
    MoreView()
        .environment(AppStateManager())
}
