import SwiftUI
import Observation

// MARK: - 仪表盘 ViewModel

@Observable
final class DashboardViewModel {
    var isOnline: Bool = false
    var isChecking: Bool = false
    var config: DeviceConfig = DeviceConfig()
    var battery: BatteryInfo?
    var location: LocationInfo?
    var lastUpdated: Date?
    var errorMessage: String?
    var showError: Bool = false

    private let api = SmsForwarderAPI.shared

    func checkDeviceStatus() async {
        isChecking = true
        defer { isChecking = false }

        async let healthTask = try? api.checkProxyHealth()
        async let configTask = try? api.queryConfig()
        async let batteryTask = try? api.queryBattery()

        let healthResult = await healthTask
        let configResult = await configTask
        let batteryResult = await batteryTask

        isOnline = healthResult ?? false
        if let cfg = configResult { config = cfg }
        if let bat = batteryResult { battery = bat }
        if healthResult != nil || batteryResult != nil { lastUpdated = Date() }

        await fetchLocation()

        if healthResult == nil && configResult == nil && batteryResult == nil {
            errorMessage = "无法连接设备，请检查网络或设备是否在线。"
            showError = true
        }
    }

    func fetchBattery() async {
        do { battery = try await api.queryBattery() } catch { battery = nil }
    }

    func fetchLocation() async {
        do { location = try await api.queryLocation() } catch { location = nil }
    }
}

// MARK: - 仪表盘视图

struct DashboardView: View {
    @Environment(AppStateManager.self) private var appState
    @State private var vm = DashboardViewModel()
    @State private var showCapture = false
    @State private var showRemote = false
    @Binding var selectedTab: Int

    private var currentName: String {
        appState.deviceStore.current?.name ?? "未选择设备"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if appState.deviceStore.hasDevices {
                    VStack(spacing: 16) {
                        deviceChips
                        heroCard
                        HStack(spacing: 12) {
                            locationCard
                            updateCard
                        }
                        quickActions
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 6)
                    .padding(.bottom, 36)
                } else {
                    noDeviceView
                }
            }
            .background(AuroraBackground())
            .scrollIndicators(.hidden)
            .navigationTitle("仪表盘")
            .navigationBarTitleDisplayMode(.large)
            .refreshable {
                if appState.deviceStore.hasDevices {
                    await vm.checkDeviceStatus()
                } else {
                    try? await appState.deviceStore.fetch()
                }
            }
            .alert("无法连接设备", isPresented: $vm.showError) {
                Button("好", role: .cancel) {}
            } message: {
                Text(vm.errorMessage ?? "")
            }
            .onAppear {
                if appState.deviceStore.hasDevices && !vm.isChecking {
                    Task { await vm.checkDeviceStatus() }
                }
            }
        }
    }

    // MARK: - 设备切换

    private var deviceChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(appState.deviceStore.devices) { device in
                    let selected = (appState.deviceStore.currentDeviceId ?? appState.deviceStore.devices.first?.id) == device.id
                    Button {
                        appState.deviceStore.setCurrent(device.id)
                        vm.isOnline = false
                        Task { await vm.checkDeviceStatus() }
                    } label: {
                        Text(device.name)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background {
                                if selected {
                                    Capsule(style: .continuous).fill(Theme.accentGradient)
                                } else {
                                    Capsule(style: .continuous).fill(.ultraThinMaterial)
                                }
                            }
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.white.opacity(selected ? 0.28 : 0.18), lineWidth: 0.6)
                            )
                            .shadow(color: selected ? Theme.indigo.opacity(0.30) : .clear,
                                    radius: 10, x: 0, y: 5)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollClipDisabled()
    }

    // MARK: - 主状态卡

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentName)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(secondaryLine)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                statusPill
            }

            HStack(spacing: 20) {
                batteryRing
                VStack(alignment: .leading, spacing: 6) {
                    Text(BatteryStatusLabel.text(vm.battery?.status))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(BatteryStatusLabel.color(vm.battery?.status))
                    Text(powerLine)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if vm.isChecking {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("同步中").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // 玻璃底 + 左上角极光晕染：一眼是这个 App 的卡片
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                        .fill(Theme.accentWash)
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
        }
        .shadow(color: Theme.indigo.opacity(0.18), radius: 18, x: 0, y: 10)
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(vm.isOnline ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 7, height: 7)
            Text(vm.isOnline ? "在线" : "离线")
                .font(.caption.weight(.medium))
                .foregroundStyle(vm.isOnline ? Color.green : Color.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill((vm.isOnline ? Color.green : Color.secondary).opacity(0.12))
        )
    }

    private var batteryRing: some View {
        let level = vm.battery?.level ?? 0
        let tint = BatteryLevelColor.color(vm.battery?.level)
        return ZStack {
            Circle()
                .stroke(tint.opacity(0.15), lineWidth: 9)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, Double(level) / 100)))
                .stroke(tint, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: -2) {
                Text("\(level)")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(tint)
                Text("%")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 86, height: 86)
    }

    private var secondaryLine: String {
        var parts: [String] = []
        if let model = vm.config.deviceModel, !model.isEmpty { parts.append(model) }
        if let ver = vm.config.androidVersion, !ver.isEmpty { parts.append("Android \(ver)") }
        if parts.isEmpty { parts.append(vm.isOnline ? "SmsForwarder 已连接" : "等待设备重新连接") }
        return parts.joined(separator: " · ")
    }

    private var powerLine: String {
        if let plugged = vm.battery?.plugged, !plugged.isEmpty, plugged.lowercased() != "null" {
            return "电源：\(pluggedDisplay(plugged))"
        }
        return "未接入电源"
    }

    // MARK: - 定位 / 更新

    private var locationCard: some View {
        Button { selectedTab = 2 } label: {
            miniCard(
                icon: "location.fill",
                tint: .blue,
                title: "定位",
                value: vm.location?.address ?? "暂无定位",
                caption: accuracyText
            )
        }
        .buttonStyle(.plain)
    }

    private var updateCard: some View {
        Button { selectedTab = 2 } label: {
            miniCard(
                icon: "arrow.triangle.2.circlepath",
                tint: .teal,
                title: "最近同步",
                value: lastUpdateText,
                caption: DateUtil.format(timestamp: vm.location?.time)
            )
        }
        .buttonStyle(.plain)
    }

    private func miniCard(icon: String, tint: Color, title: String, value: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, height: 22)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .glassCard(radius: Theme.radiusTile, padding: 14)
    }

    private var accuracyText: String {
        if let acc = vm.location?.accuracy, acc > 0 {
            return String(format: "精度 ±%.0f 米", acc)
        }
        return vm.location == nil ? "下拉刷新重试" : "精度未知"
    }

    private var lastUpdateText: String {
        guard let at = vm.lastUpdated else { return "尚未同步" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: at)
    }

    // MARK: - 快捷功能

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            AuroraSectionHeader(title: "快捷功能", subtitle: "点一下直接跳转")

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                Button { selectedTab = 2 } label: {
                    actionTile(icon: "message.fill", tint: .teal, title: "短信")
                }
                .buttonStyle(.plain)

                Button { selectedTab = 2 } label: {
                    actionTile(icon: "waveform.path.ecg", tint: .green, title: "本机监控")
                }
                .buttonStyle(.plain)

                Button { selectedTab = 2 } label: {
                    actionTile(icon: "location.fill", tint: .blue, title: "定位")
                }
                .buttonStyle(.plain)

                Button { selectedTab = 2 } label: {
                    actionTile(icon: "ellipsis.circle.fill", tint: .gray, title: "更多工具")
                }
                .buttonStyle(.plain)

                Button { showCapture = true } label: {
                    actionTile(icon: "camera.viewfinder", tint: .indigo, title: "屏幕截图")
                }
                .buttonStyle(.plain)

                Button { showRemote = true } label: {
                    actionTile(icon: "hand.tap.fill", tint: .purple, title: "远程控制")
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(isPresented: $showCapture) {
            ScreenCaptureView()
        }
        .sheet(isPresented: $showRemote) {
            RemoteControlView()
        }
    }

    private func actionTile(icon: String, tint: Color, title: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(
                    LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.08)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .glassCard(radius: Theme.radiusTile, padding: 12)
    }

    // MARK: - 空状态

    private var noDeviceView: some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone.slash")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text("暂无设备")
                .font(.title3.weight(.semibold))
            Text("先在 Web 面板添加 SmsForwarder 设备，再回到这里下拉刷新。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button {
                Task { try? await appState.deviceStore.fetch() }
            } label: {
                Label("刷新设备列表", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 4)
        }
        .padding(.top, 96)
        .frame(maxWidth: .infinity)
    }

    private func pluggedDisplay(_ plugged: String) -> String {
        switch plugged.lowercased() {
        case "ac": return "交流电源"
        case "usb": return "USB"
        case "wireless": return "无线充电"
        default: return plugged
        }
    }
}

// MARK: - 预览

#Preview {
    DashboardView(selectedTab: .constant(0))
        .environment(AppStateManager())
}
