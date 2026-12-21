import SwiftUI
import Observation
import UIKit

// MARK: - 短信 ViewModel

@Observable
final class SMSViewModel {
    enum Mode: Int, CaseIterable, Identifiable {
        case send = 0
        case query = 1
        var id: Int { rawValue }
        var title: String { self == .send ? "发送" : "查询" }
    }

    // 当前模式
    var mode: Mode = .send

    /// 当前选中的是 iPhone：短信来自「快捷指令」上报，只能查询、不能发送
    var isIPhone: Bool {
        DeviceStore.shared.current?.isIOS == true
    }

    // 发送表单
    var sendSimSlot: Int = 1
    var sendPhoneNumbers: String = ""
    var sendContent: String = ""

    // 查询表单
    var queryType: Int = 1   // 1=接收, 2=发送
    var queryKeyword: String = ""
    var queryPageNum: Int = 1
    var queryPageSize: Int = 20
    /// 进入页面时自动查一次
    var didAutoQuery: Bool = false

    // iPhone 发短信（服务端队列 + 快捷指令执行）
    var outboxTo: String = ""
    var outboxContent: String = ""
    var isEnqueuing: Bool = false
    var outbox: [IOSOutboxItem] = []
    var isLoadingOutbox: Bool = false

    /// 真正负责发送的 iOS 设备（nil = 本机）。可以在同账号下任选一台，
    /// 比如用主力机提交、让放家里的备用机去发。
    var sendTargetDeviceId: Int? = (UserDefaults.standard.object(forKey: "iosSendTargetDeviceId") as? Int) {
        didSet {
            if let v = sendTargetDeviceId {
                UserDefaults.standard.set(v, forKey: "iosSendTargetDeviceId")
            } else {
                UserDefaults.standard.removeObject(forKey: "iosSendTargetDeviceId")
            }
        }
    }

    /// 账号下所有 iOS 设备（含本机）
    var iosDevices: [Device] {
        DeviceStore.shared.devices.filter { $0.isIOS }
    }

    var targetDeviceName: String {
        guard let id = sendTargetDeviceId else { return "本机" }
        return iosDevices.first { $0.id == id }?.name ?? "设备 #\(id)"
    }

    // 结果
    var records: [SmsRecord] = []
    var isLoading: Bool = false
    var isSending: Bool = false
    var errorMessage: String?
    var showError: Bool = false
    var successMessage: String?
    var showSuccess: Bool = false

    private let api = SmsForwarderAPI.shared

    var sendDisabled: Bool {
        sendPhoneNumbers.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        sendContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        isSending
    }

    func sendSMS() async {
        isSending = true
        defer { isSending = false }
        do {
            let msg = try await api.sendSMS(
                simSlot: sendSimSlot,
                phoneNumbers: sendPhoneNumbers,
                msgContent: sendContent
            )
            successMessage = msg
            showSuccess = true
            sendContent = ""
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    func querySMS(silentIfEmpty: Bool = false) async {
        isLoading = true
        defer { isLoading = false }
        do {
            records = try await api.querySMS(
                type: isIPhone ? 1 : queryType,
                pageNum: isIPhone ? 1 : queryPageNum,
                pageSize: isIPhone ? 50 : queryPageSize,
                keyword: queryKeyword
            )
            if records.isEmpty && !silentIfEmpty {
                errorMessage = isIPhone
                    ? "还没有快捷指令上报的短信"
                    : "未查询到短信记录"
                showError = true
            }
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    // MARK: - iPhone 发短信（入队）

    var canEnqueue: Bool {
        !outboxTo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !outboxContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !isEnqueuing
    }

    func enqueue() async {
        isEnqueuing = true
        defer { isEnqueuing = false }
        do {
            let item = try await api.enqueueIOSMS(
                to: outboxTo.trimmingCharacters(in: .whitespacesAndNewlines),
                content: outboxContent,
                targetDeviceId: sendTargetDeviceId
            )
            successMessage = "已提交到「\(targetDeviceName)」的发送队列（#\(item.id)）。那台设备的快捷指令下次运行时会把这条短信发出去。"
            showSuccess = true
            outboxContent = ""
            await refreshOutbox()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    func refreshOutbox() async {
        guard isIPhone else { return }
        isLoadingOutbox = true
        defer { isLoadingOutbox = false }
        outbox = (try? await api.fetchIOSOutbox(limit: 20, targetDeviceId: sendTargetDeviceId)) ?? []
    }
}

// MARK: - 短信视图

struct SMSView: View {
    @State private var vm = SMSViewModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if vm.isIPhone {
                    // iPhone 只能查看快捷指令上报的短信，没有发送能力，不显示模式切换
                    iPhoneQueryView
                } else {
                    Picker("", selection: $vm.mode) {
                        ForEach(SMSViewModel.Mode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    if vm.mode == .send {
                        sendForm
                    } else {
                        queryForm
                    }
                }
            }
            .navigationTitle("短信")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.bar, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            // 输入时下滑即可收起键盘：不再被键盘顶住看不清发送按钮
            .scrollDismissesKeyboard(.interactively)
            .task(id: DeviceStore.shared.currentDeviceId) {
                // iPhone：进入页面自动拉一次最近短信 + 发送队列
                guard vm.isIPhone else { return }
                if !vm.didAutoQuery {
                    vm.didAutoQuery = true
                    await vm.querySMS(silentIfEmpty: true)
                }
                await vm.refreshOutbox()
            }
            .alert("提示", isPresented: $vm.showSuccess, actions: {
                Button("好") {}
            }, message: {
                Text(vm.successMessage ?? "操作成功")
            })
            .alert("出错", isPresented: $vm.showError, actions: {
                Button("好") {}
            }, message: {
                Text(vm.errorMessage ?? "")
            })
        }
    }

    // MARK: - iPhone（快捷指令上报的短信）

    private var iPhoneQueryView: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("由「快捷指令」自动上报")
                                .font(.subheadline)
                            Text("收到匹配关键字的短信后，会立即显示在这里并同步到灵动岛")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Picker("由哪台设备发送", selection: $vm.sendTargetDeviceId) {
                        Text("本机").tag(Int?.none)
                        ForEach(vm.iosDevices) { d in
                            Text("\(d.name)  #\(d.id)").tag(Int?.some(d.id))
                        }
                    }
                    TextField("收件人号码", text: $vm.outboxTo)
                        .keyboardType(.phonePad)
                        .autocorrectionDisabled()
                    TextEditor(text: $vm.outboxContent)
                        .frame(minHeight: 80)
                        .overlay(alignment: .topLeading) {
                            if vm.outboxContent.isEmpty {
                                Text("短信内容")
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 4)
                                    .allowsHitTesting(false)
                            }
                        }
                    Button {
                        Task { await vm.enqueue() }
                    } label: {
                        HStack {
                            if vm.isEnqueuing { ProgressView().padding(.trailing, 4) }
                            Label(vm.isEnqueuing ? "提交中…" : "提交到发送队列", systemImage: "paperplane")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(!vm.canEnqueue)
                } header: {
                    Text("发送短信（经快捷指令发出）")
                } footer: {
                    Text("iPhone 不允许 App 直接发短信。提交后内容会挂到「\(vm.targetDeviceName)」名下的服务端队列，由那台设备的快捷指令取走后用「发送信息」动作发出。选别的设备＝用这台手机遥控那台手机发。")
                }
                Section("筛选") {
                    TextField("搜索短信内容或发件人", text: $vm.queryKeyword)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { Task { await vm.querySMS() } }
                    Button {
                        Task { await vm.querySMS() }
                    } label: {
                        HStack {
                            if vm.isLoading {
                                ProgressView()
                                    .padding(.trailing, 4)
                            }
                            Text(vm.isLoading ? "刷新中..." : "刷新")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(vm.isLoading)
                }
                if !vm.outbox.isEmpty {
                    Section("发送队列 · \(vm.targetDeviceName)") {
                        ForEach(vm.outbox) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.to ?? "-")
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(item.statusText)
                                        .font(.caption2)
                                        .foregroundStyle(Self.color(for: item))
                                }
                                Text(item.content ?? "")
                                    .font(.caption)
                                    .lineLimit(2)
                                    .foregroundStyle(.secondary)
                                if let err = item.error, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        Button {
                            Task { await vm.refreshOutbox() }
                        } label: {
                            HStack {
                                if vm.isLoadingOutbox { ProgressView().padding(.trailing, 4) }
                                Text("刷新队列")
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))

            if !vm.records.isEmpty {
                List {
                    ForEach(vm.records) { record in
                        NavigationLink {
                            SMSDetailView(record: record)
                        } label: {
                            smsRow(record)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    await vm.querySMS(silentIfEmpty: true)
                }
            } else if !vm.isLoading {
                ContentUnavailableViewCompat(
                    title: "还没有上报的短信",
                    icon: "tray",
                    description: "在「快捷指令」→ 自动化 → 信息 中设置关键字后，用另一台手机发一条包含「验证码」的短信试试"
                )
                .padding(.top, 20)
            }
        }
    }

    private static func color(for item: IOSOutboxItem) -> Color {
        switch item.statusColor {
        case "green": return .green
        case "red": return .red
        case "orange": return .orange
        default: return .secondary
        }
    }

    // MARK: - 发送表单

    private var sendForm: some View {
        Form {
            Section("SIM 卡") {
                Picker("卡槽", selection: $vm.sendSimSlot) {
                    Text("SIM1").tag(1)
                    Text("SIM2").tag(2)
                }
                .pickerStyle(.segmented)
            }
            Section("接收号码") {
                TextField("多号码用分号(;)分隔", text: $vm.sendPhoneNumbers, axis: .vertical)
                    .keyboardType(.phonePad)
                    .lineLimit(1...3)
            }
            Section("短信内容") {
                TextEditor(text: $vm.sendContent)
                    .frame(minHeight: 120)
            }
            Section {
                Button {
                    Task { await vm.sendSMS() }
                } label: {
                    HStack {
                        if vm.isSending {
                            ProgressView()
                                .padding(.trailing, 4)
                        }
                        Text(vm.isSending ? "发送中..." : "发送短信")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(vm.sendDisabled)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - 查询表单

    private var queryForm: some View {
        VStack(spacing: 0) {
            Form {
                Section("查询条件") {
                    Picker("类型", selection: $vm.queryType) {
                        Text("接收").tag(1)
                        Text("发送").tag(2)
                    }
                    TextField("关键字", text: $vm.queryKeyword)
                        .keyboardType(.default)
                }
                Section("分页") {
                    Stepper("页码：\(vm.queryPageNum)", value: $vm.queryPageNum, in: 1...999)
                    Stepper("每页：\(vm.queryPageSize)", value: $vm.queryPageSize, in: 1...200)
                }
                Section {
                    Button {
                        Task { await vm.querySMS() }
                    } label: {
                        HStack {
                            if vm.isLoading {
                                ProgressView()
                                    .padding(.trailing, 4)
                            }
                            Text(vm.isLoading ? "查询中..." : "查询")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(vm.isLoading)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))

            if !vm.records.isEmpty {
                List {
                    ForEach(vm.records) { record in
                        NavigationLink {
                            SMSDetailView(record: record)
                        } label: {
                            smsRow(record)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    await vm.querySMS()
                }
            } else if !vm.isLoading {
                ContentUnavailableViewCompat(
                    title: "暂无短信记录",
                    icon: "tray",
                    description: "配置查询条件后点击查询"
                )
                .padding(.top, 20)
            }
        }
    }

    private func smsRow(_ record: SmsRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(record.name?.isEmpty == false ? record.name! : "未知联系人")
                    .font(.headline)
                Spacer()
                if record.isShortcutSMS {
                    // iPhone 快捷指令上报：没有卡槽信息，用来源标签代替 SIM 标签
                    Label("快捷指令", systemImage: "sparkles")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                } else {
                    Text(SIMLabel.text(record.sim_id))
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.15))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                }
            }
            // 快捷指令短信的 name 与 number 相同，不重复显示号码行
            if record.number != record.name {
                HStack(spacing: 4) {
                    Image(systemName: "number")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(record.number ?? "-")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Text(record.content ?? "")
                .font(.subheadline)
                .lineLimit(3)

            // 上报设备上下文：位置 / 电量 / 网络
            if record.isShortcutSMS, let meta = metaChips(record), !meta.isEmpty {
                HStack(spacing: 6) {
                    ForEach(meta, id: \.self) { item in
                        Text(item)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill))
                            .foregroundStyle(.secondary)
                            .clipShape(Capsule())
                    }
                    Spacer(minLength: 0)
                }
            }

            HStack {
                Spacer()
                Text(DateUtil.format(timestamp: record.date))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    /// 生成短信卡片上的上下文标签（位置、电量、网络）
    private func metaChips(_ record: SmsRecord) -> [String]? {
        var chips: [String] = []
        if let battery = record.battery {
            chips.append(record.charging == true ? "⚡️\(battery)%" : "🔋\(battery)%")
        }
        if let net = record.networkText { chips.append(net) }
        if let loc = record.locationText {
            chips.append("📍 " + loc)
        }
        return chips
    }
}

// MARK: - 短信详情（长短信完整显示）

struct SMSDetailView: View {
    let record: SmsRecord
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(record.name ?? "未知联系人")
                        .font(.title3.weight(.semibold))
                    HStack(spacing: 6) {
                        Image(systemName: "number")
                            .font(.caption)
                        Text(record.number ?? "-")
                            .font(.subheadline)
                        Spacer()
                        if record.isShortcutSMS {
                            Label("快捷指令", systemImage: "sparkles")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.15))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        } else {
                            Text(SIMLabel.text(record.sim_id))
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.15))
                                .foregroundStyle(.blue)
                                .clipShape(Capsule())
                        }
                    }
                    .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.caption)
                        Text(DateUtil.format(timestamp: record.date))
                            .font(.caption)
                        Text("· \(record.content?.count ?? 0) 字")
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                }

                Divider()

                Text(record.content ?? "")
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if record.isShortcutSMS && hasContext {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("上报时的设备状态")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let battery = record.battery {
                            infoRow(icon: record.charging == true ? "bolt.fill" : "battery.75",
                                    text: record.charging == true ? "\(battery)%（充电中）" : "\(battery)%")
                        }
                        if let net = record.networkText {
                            infoRow(icon: "antenna.radiowaves.left.and.right", text: net)
                        }
                        if let loc = record.locationText {
                            infoRow(icon: "location.fill", text: loc)
                            if let lat = record.latitude, let lng = record.longitude {
                                HStack(spacing: 16) {
                                    Button {
                                        openMaps(lat: lat, lng: lng, name: record.address ?? "短信位置")
                                    } label: {
                                        Label("在地图中查看", systemImage: "map")
                                            .font(.footnote)
                                    }
                                    .buttonStyle(.bordered)
                                    Button {
                                        UIPasteboard.general.string = String(format: "%.6f,%.6f", lat, lng)
                                        copied = true
                                    } label: {
                                        Label("复制坐标", systemImage: "doc.on.doc")
                                            .font(.footnote)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("短信内容")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = record.content ?? ""
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
            }
        }
    }

    private var hasContext: Bool {
        record.battery != nil || record.networkText != nil || record.locationText != nil
    }

    private func infoRow(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(text)
                .font(.subheadline)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func openMaps(lat: Double, lng: Double, name: String) {
        let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "http://maps.apple.com/?ll=\(lat),\(lng)&q=\(q)") {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - ContentUnavailableView 兼容（iOS 17 可用原生）

@available(iOS 17.0, *)
struct ContentUnavailableViewCompat: View {
    let title: String
    let icon: String
    let description: String?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            if let desc = description {
                Text(desc)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(32)
    }
}

#Preview {
    SMSView()
}
