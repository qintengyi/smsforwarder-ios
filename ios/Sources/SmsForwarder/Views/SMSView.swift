import SwiftUI
import Observation
import UIKit

// MARK: - 短信 ViewModel

@Observable
final class SMSViewModel {
    /// 当前选中的是 iPhone：短信来自「快捷指令」上报，只能查看、不能由 App 直接发
    var isIPhone: Bool {
        DeviceStore.shared.current?.isIOS == true
    }

    // 发送表单
    var sendSimSlot: Int = 1
    var sendPhoneNumbers: String = ""
    var sendContent: String = ""

    // 查询条件（页面只暴露关键字，其它用默认值）
    var queryKeyword: String = ""
    /// 1 = 收件箱（对方发来的），2 = 发件箱（这台安卓机自己发出去的）
    var box: Int = 1
    /// 进入页面时自动查一次
    var didAutoQuery: Bool = false

    // iPhone 发短信（服务端队列 + 快捷指令执行）
    var outboxTo: String = ""
    var outboxContent: String = ""
    var isEnqueuing: Bool = false
    var outbox: [IOSOutboxItem] = []
    var isLoadingOutbox: Bool = false

    /// 真正负责发送的 iOS 设备（nil = 本机）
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

    // 列表与状态
    var records: [SmsRecord] = []
    var isLoading: Bool = false
    var isSending: Bool = false
    var errorMessage: String?
    var showError: Bool = false
    var successMessage: String?
    var showSuccess: Bool = false

    private let api = SmsForwarderAPI.shared

    // MARK: 组合校验

    var sendDisabled: Bool {
        sendPhoneNumbers.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        sendContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        isSending
    }

    var canEnqueue: Bool {
        !outboxTo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !outboxContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !isEnqueuing
    }

    /// 短信条数估算：中文按 66 字/条算（和模块切分口径一致）
    static func segmentCount(_ text: String) -> Int {
        let n = text.count
        if n == 0 { return 0 }
        return (n + 65) / 66
    }

    // MARK: 动作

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
                type: box,
                pageNum: 1,
                pageSize: isIPhone ? 50 : 30,
                keyword: queryKeyword
            )
            if records.isEmpty && !silentIfEmpty {
                errorMessage = isIPhone
                    ? "还没有快捷指令上报的短信"
                    : "没有匹配的短信记录"
                showError = true
            }
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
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
            successMessage = "已交给「\(targetDeviceName)」发送（队列 #\(item.id)），那台设备的快捷指令下次运行时会发出。"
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

// MARK: - 短信主界面

struct SMSView: View {
    @State private var vm = SMSViewModel()
    @State private var showComposer = false
    @State private var showOutbox = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()

                ScrollView {
                    LazyVStack(spacing: 10) {
                        searchBar
                        if !vm.isIPhone { boxPicker }
                        if vm.isLoading && vm.records.isEmpty {
                            loadingCard
                        } else if vm.records.isEmpty {
                            emptyCard
                        } else {
                            ForEach(vm.records) { record in
                                NavigationLink {
                                    SMSDetailView(record: record)
                                } label: {
                                    SMSCard(record: record)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if vm.isIPhone {
                            outboxSection
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 96)
                }
                .refreshable { await reload() }
                .scrollDismissesKeyboard(.immediately)
            }
            .onChange(of: vm.box) { _, _ in
                Task { await reload() }
            }
            .navigationTitle("短信")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(vm.isLoading)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showComposer = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomBar
            }
            .sheet(isPresented: $showComposer) {
                SMSComposerSheet(vm: vm)
            }
            .sheet(isPresented: $showOutbox) {
                NavigationStack {
                    ScrollView {
                        outboxSection.padding(16)
                    }
                    .background(.ultraThinMaterial)
                    .navigationTitle("发送队列")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { showOutbox = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .task(id: DeviceStore.shared.currentDeviceId) {
                if !vm.didAutoQuery {
                    vm.didAutoQuery = true
                    await vm.querySMS(silentIfEmpty: true)
                }
                if vm.isIPhone {
                    await vm.refreshOutbox()
                }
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

    @MainActor
    private func reload() async {
        await vm.querySMS(silentIfEmpty: true)
        if vm.isIPhone { await vm.refreshOutbox() }
    }

    // MARK: 搜索栏

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField(vm.isIPhone ? "搜索上报的短信" : "搜索内容或号码", text: $vm.queryKeyword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit { Task { await reload() } }
                if !vm.queryKeyword.isEmpty {
                    Button {
                        vm.queryKeyword = ""
                        Task { await reload() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))

            if vm.isLoading {
                ProgressView().frame(width: 22)
            }
        }
        .padding(.bottom, 2)
    }

    // MARK: 收件箱 / 发件箱

    /// 默认落在收件箱；很多「看不到历史短信」其实是看的是发件箱或反之
    private var boxPicker: some View {
        HStack(spacing: 4) {
            boxButton(title: "收件箱", icon: "tray.and.arrow.down.fill", value: 1)
            boxButton(title: "已发送", icon: "paperplane.fill", value: 2)
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.6))
    }

    private func boxButton(title: String, icon: String, value: Int) -> some View {
        let selected = vm.box == value
        return Button {
            guard vm.box != value else { return }
            vm.box = value
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                Text(title).font(.footnote.weight(selected ? .semibold : .regular))
            }
            .foregroundStyle(selected ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background {
                if selected {
                    Capsule(style: .continuous).fill(Theme.accentGradient)
                } else {
                    Color.clear
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var loadingCard: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("正在拉取短信…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private var emptyCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "envelope.open")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text(vm.isIPhone ? "还没有上报的短信" : (vm.box == 2 ? "还没有已发送记录" : "没有短信记录"))
                .font(.subheadline.weight(.medium))
            Text(vm.isIPhone
                 ? "在「快捷指令 → 自动化 → 信息」里配好关键字，收到短信就会同步到这里"
                 : (vm.box == 2
                    ? "这台安卓机通过系统短信或本 App 发出去的记录会显示在这里"
                    : "换个关键字再搜一次，或下拉刷新"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 36)
        .glassSurface(radius: 18)
        .padding(.top, 12)
    }

    // MARK: 底部主按钮

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.25)
            HStack(spacing: 10) {
                Button {
                    showComposer = true
                } label: {
                    Label(vm.isIPhone ? "提交到发送队列" : "写短信",
                          systemImage: vm.isIPhone ? "paperplane.fill" : "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Theme.accentGradient, in: Capsule())
                        .shadow(color: Theme.indigo.opacity(0.32), radius: 12, x: 0, y: 6)
                }
                .buttonStyle(.plain)

                if vm.isIPhone {
                    Button {
                        showOutbox = true
                    } label: {
                        Image(systemName: "tray.full")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 46, height: 46)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: iPhone 发送队列

    private var outboxSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("发送队列 · \(vm.targetDeviceName)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await vm.refreshOutbox() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.top, 14)

            if vm.outbox.isEmpty {
                Text("队列是空的。提交的短信会先挂在这里，等那台设备的快捷指令来取。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .glassSurface(radius: 14)
            } else {
                ForEach(vm.outbox) { item in
                    OutboxRow(item: item)
                }
            }
        }
    }
}

// MARK: - 短信卡片

private struct SMSCard: View {
    let record: SmsRecord

    private var displayName: String {
        if let n = record.name, !n.isEmpty, n != record.number { return n }
        return record.number ?? "未知号码"
    }

    private var initial: String {
        let s = displayName.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "✉︎" : String(s.prefix(1))
    }

    private var avatarTint: Color {
        let palette: [Color] = [.blue, .teal, .indigo, .purple, .orange]
        let hash = abs((record.number ?? displayName).hashValue) % palette.count
        return palette[hash]
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(avatarTint.opacity(0.16))
                Text(initial)
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(avatarTint)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if record.isShortcutSMS {
                        TagChip(text: "快捷指令", color: .green, icon: "sparkles")
                    } else {
                        TagChip(text: SIMLabel.text(record.sim_id), color: .blue)
                    }
                    Spacer(minLength: 4)
                    Text(Self.shortTime(record.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }

                if let number = record.number, number != record.name {
                    Text(number)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(record.content ?? "")
                    .font(.footnote)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                let chips = Self.metaChips(record)
                if !chips.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(chips, id: \.self) { c in
                            TagChip(text: c, color: .gray)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(radius: 18)
    }

    private static func metaChips(_ r: SmsRecord) -> [String] {
        var out: [String] = []
        if let b = r.battery { out.append(r.charging == true ? "⚡︎\(b)%" : "🔋\(b)%") }
        if let n = r.networkText { out.append(n) }
        if let a = r.address, !a.isEmpty { out.append("📍\(a)") }
        return out
    }

    /// 今天只显示时间，其它日期显示月-日 时:分
    private static func shortTime(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "" }
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "MM-dd HH:mm"
        return f.string(from: d)
    }
}

// MARK: - 小标签

private struct TagChip: View {
    let text: String
    var color: Color = .gray
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon).font(.system(size: 8, weight: .bold))
            }
            Text(text).font(.system(size: 10, weight: .semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }
}

// MARK: - 写短信（底部弹层）

private struct SMSComposerSheet: View {
    @Bindable var vm: SMSViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var contentFocused: Bool

    private var isIPhone: Bool { vm.isIPhone }

    private var bodyText: Binding<String> {
        isIPhone ? $vm.outboxContent : $vm.sendContent
    }

    private var recipientText: Binding<String> {
        isIPhone ? $vm.outboxTo : $vm.sendPhoneNumbers
    }

    private var submitDisabled: Bool {
        isIPhone ? !vm.canEnqueue : vm.sendDisabled
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if isIPhone { targetCard } else { simCard }
                    recipientCard
                    contentCard
                }
                .padding(16)
            }
            .background(AuroraBackground())
            .navigationTitle(isIPhone ? "提交到发送队列" : "写短信")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task {
                        if isIPhone { await vm.enqueue() } else { await vm.sendSMS() }
                        dismiss()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if vm.isSending || vm.isEnqueuing {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "paperplane.fill")
                        }
                        Text(isIPhone ? "提交到「\(vm.targetDeviceName)」" : "发送")
                            .font(.headline)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Theme.accentGradient, in: Capsule())
                    .shadow(color: Theme.indigo.opacity(0.32), radius: 14, x: 0, y: 7)
                }
                .buttonStyle(.plain)
                .disabled(submitDisabled)
                .opacity(submitDisabled ? 0.45 : 1)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var simCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("用哪张卡发")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach([1, 2], id: \.self) { slot in
                    Button {
                        vm.sendSimSlot = slot
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: slot == 1 ? "simcard" : "simcard.2")
                            Text("SIM\(slot)")
                        }
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(
                            vm.sendSimSlot == slot
                            ? AnyShapeStyle(Theme.indigo.opacity(0.18))
                            : AnyShapeStyle(Color.primary.opacity(0.05)),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .foregroundStyle(vm.sendSimSlot == slot ? Theme.accent : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .glassSurface(radius: 18)
    }

    private var targetCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("由哪台设备发")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Picker("由哪台设备发", selection: $vm.sendTargetDeviceId) {
                Text("本机").tag(Int?.none)
                ForEach(vm.iosDevices) { d in
                    Text("\(d.name)  #\(d.id)").tag(Int?.some(d.id))
                }
            }
            .pickerStyle(.menu)
            Text("iPhone 不能由 App 直接发短信，提交后由那台设备的「快捷指令」取走发出。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(radius: 18)
    }

    private var recipientCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("收件人")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle")
                    .foregroundStyle(.secondary)
                TextField(isIPhone ? "手机号" : "手机号，多个用分号隔开", text: recipientText)
                    .keyboardType(.phonePad)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(14)
        .glassSurface(radius: 18)
    }

    private var contentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("内容")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                let text = bodyText.wrappedValue
                Text("\(text.count) 字 · 约 \(SMSViewModel.segmentCount(text)) 条")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ZStack(alignment: .topLeading) {
                if bodyText.wrappedValue.isEmpty {
                    Text("输入短信内容…")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: bodyText)
                    .focused($contentFocused)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 140)
            }
            .padding(8)
            .background(Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(14)
        .glassSurface(radius: 18)
    }
}

// MARK: - 队列行

private struct OutboxRow: View {
    let item: IOSOutboxItem

    private var tint: Color {
        switch item.statusColor {
        case "green": return .green
        case "red": return .red
        case "orange": return .orange
        default: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(item.to ?? "-")
                    .font(.subheadline.weight(.semibold))
                TagChip(text: item.statusText, color: tint)
                Spacer()
                Text("#\(item.id)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Text(item.content ?? "")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if let err = item.error, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(radius: 16)
    }
}

// MARK: - 短信详情

struct SMSDetailView: View {
    let record: SmsRecord
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                headerCard
                contentBubble
                if record.isShortcutSMS && hasContext {
                    contextCard
                }
            }
            .padding(16)
        }
        .background(AuroraBackground())
        .navigationTitle("短信详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = record.content ?? ""
                    withAnimation { copied = true }
                    Task {
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        withAnimation { copied = false }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc")
                }
            }
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(record.name?.isEmpty == false ? record.name! : (record.number ?? "未知号码"))
                    .font(.title3.weight(.semibold))
                if record.isShortcutSMS {
                    TagChip(text: "快捷指令", color: .green, icon: "sparkles")
                } else {
                    TagChip(text: SIMLabel.text(record.sim_id), color: .blue)
                }
                Spacer()
            }
            if let number = record.number, number != record.name {
                Label(number, systemImage: "number")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Label("\(DateUtil.format(timestamp: record.date)) · \(record.content?.count ?? 0) 字",
                  systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(radius: 18)
    }

    private var contentBubble: some View {
        Text(record.content ?? "")
            .font(.body)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Theme.accentWash)
                    }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.indigo.opacity(0.30), lineWidth: 0.8)
            }
    }

    private var contextCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("上报时的设备状态")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if let battery = record.battery {
                Label(record.charging == true ? "电量 \(battery)%（充电中）" : "电量 \(battery)%",
                      systemImage: record.charging == true ? "bolt.fill" : "battery.75")
                    .font(.footnote)
            }
            if let net = record.networkText {
                Label(net, systemImage: "antenna.radiowaves.left.and.right").font(.footnote)
            }
            if let loc = record.locationText {
                Label(loc, systemImage: "location.fill")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let lat = record.latitude, let lng = record.longitude {
                HStack(spacing: 10) {
                    Button {
                        openMaps(lat: lat, lng: lng, name: record.address ?? "短信位置")
                    } label: {
                        Label("地图查看", systemImage: "map").font(.footnote)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        UIPasteboard.general.string = String(format: "%.6f,%.6f", lat, lng)
                    } label: {
                        Label("复制坐标", systemImage: "doc.on.doc").font(.footnote)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(radius: 18)
    }

    private var hasContext: Bool {
        record.battery != nil || record.networkText != nil || record.locationText != nil
    }

    private func openMaps(lat: Double, lng: Double, name: String) {
        let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "\(lat),\(lng)"
        if let url = URL(string: "http://maps.apple.com/?ll=\(lat),\(lng)&q=\(q)") {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - 兼容旧引用（其他视图可能还在用）

struct ContentUnavailableViewCompat: View {
    let title: String
    let icon: String
    let description: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.subheadline.weight(.medium))
            Text(description)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }
}
