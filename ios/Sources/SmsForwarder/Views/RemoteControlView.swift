import SwiftUI
import UIKit
import LocalAuthentication

/// 远程控制：实时画面 + 点击 / 长按 / 滑动注入 + 当前前台应用
///
/// 依赖模块 1.4.9 的 /input/tap、/input/swipe、/input/key 与 /app/foreground。
/// 坐标一律走归一化（0~1），模块按屏幕真实分辨率换算，所以这里画面缩放多少都不影响落点。
struct RemoteControlView: View {
    @Environment(\.dismiss) private var dismiss

    private let api = SmsForwarderAPI.shared

    @State private var image: UIImage?
    @State private var shot: ScreenShotResult?
    @State private var errorText: String?
    @State private var loading = false
    @State private var live = false
    @State private var busy = false          // 有指令在飞时不叠发

    @State private var app: ForegroundAppInfo?
    @State private var appError: String?

    @State private var lastAction = "—"
    @State private var hint: String?
    @State private var logs: [ActionLog] = []

    // 远程解锁（密码存面板云端，模块 ≥ 1.5.2 注入键值）
    @State private var unlockStatus: UnlockStatus?
    @State private var unlockBusy = false
    @State private var unlockMsg: String?
    @State private var unlockErr: String?
    @State private var unlockTicket: Int?
    @State private var unlockCode = ""
    /// 本轮解锁是否已经过了 Face ID（组合模式下要带进 /unlock/run）
    @State private var faceVerified = false
    @State private var unlockLeft = 0

    // 手势过程态
    @State private var startPoint: CGPoint?
    @State private var currentPoint: CGPoint?
    @State private var pressStart: Date?
    @State private var moved = false
    @State private var showRipple = false
    @State private var rippleAt: CGPoint = .zero

    private let swipeMin: CGFloat = 12
    private let holdMS: Double = 450

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f
    }()

    struct ActionLog: Identifiable {
        let id = UUID()
        let time: Date
        let text: String
        let ok: Bool
        let costMS: Int64
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()

                ScrollView {
                    VStack(spacing: 14) {
                        appCard
                        stageCard
                        unlockCard
                        gestureBar
                        logCard
                    }
                    .padding(Theme.pagePadding)
                }
            }
            .navigationTitle("远程控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { live = false; dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        live.toggle()
                    } label: {
                        Image(systemName: live ? "pause.circle.fill" : "play.circle.fill")
                    }
                }
            }
            .task { await refreshAll(forceApp: true) }
            .task(id: live) { await liveLoop() }
        }
    }

    // MARK: - 前台应用

    /// 应用名首字母（做头像用），没有名字时给个问号
    private var avatarLetter: String {
        guard let name = app?.displayName, let first = name.first else { return "?" }
        return String(first).uppercased()
    }

    private var appCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(avatarLetter)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Theme.accentGradient, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(app?.displayName ?? "未取到前台应用")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(app?.package ?? appError ?? "—")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if live {
                    Text("实时")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(Theme.accent)
                }
            }

            if let act = app?.activity, !act.isEmpty {
                Text(act)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if let app, !app.hasLabel, app.package != nil {
                Text("只拿到包名：模块 helper 没返回应用名（模块需 1.4.9+）")
                    .font(.caption2)
                    .foregroundStyle(Theme.warning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 18, padding: 14)
    }

    // MARK: - 画面

    private var stageCard: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let rect = fitRect(in: geo.size)
                ZStack {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if loading {
                        loadingView
                    } else if let errorText {
                        errorView(errorText)
                    } else {
                        placeholderView
                    }

                    if showRipple {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                            .frame(width: 30, height: 30)
                            .position(rippleAt)
                            .transition(.scale.combined(with: .opacity))
                    }

                    if let s = startPoint, let c = currentPoint, moved {
                        Path { p in
                            p.move(to: s)
                            p.addLine(to: c)
                        }
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
                .contentShape(Rectangle())
                .gesture(gesture(in: rect))
            }
            .frame(height: 430)

            if let shot {
                Text(metaText(shot))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .lineLimit(1)
            }

            Text("上次操作：\(lastAction)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .glassCard(radius: 20, padding: 12)
    }

    private var loadingView: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().stroke(Theme.indigo.opacity(0.15), lineWidth: 4).frame(width: 42, height: 42)
                Circle().trim(from: 0, to: 0.28)
                    .stroke(Theme.accentGradient, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .frame(width: 42, height: 42)
                    .rotationEffect(.degrees(loading ? 360 : 0))
                    .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: loading)
            }
            Text("正在抓取画面…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26))
                .foregroundStyle(Theme.warning)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Button {
                Task { await refreshAll(forceApp: true) }
            } label: {
                Label("再试一次", systemImage: "arrow.clockwise")
            }
            .buttonStyle(AuroraButtonStyle(fullWidth: false))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var placeholderView: some View {
        VStack(spacing: 10) {
            Image(systemName: "hand.tap")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("点右下角「刷新」抓一帧")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 远程解锁

    private var unlockCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            AuroraSectionHeader(title: "远程解锁",
                                subtitle: unlockStatus?.hasPin == true ? "密码已存在面板云端" : "先在网页端设置密码")

            if unlockStatus?.hasPin == true {
                HStack(spacing: 8) {
                    Label("\(unlockStatus?.pinLen ?? 0) 位数字密码", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(unlockModeLabel)
                        .font(.caption2)
                        .foregroundStyle(Theme.accent)
                }

                Button {
                    Task { await beginUnlock() }
                } label: {
                    Label(unlockBusy ? "解锁中…" : "解锁并亮屏",
                          systemImage: needFace ? "faceid" : "lock.open.fill")
                }
                .buttonStyle(AuroraButtonStyle(fullWidth: true))
                .disabled(unlockBusy)
                .opacity(unlockBusy ? 0.6 : 1)

                if needQQ {
                    if unlockTicket != nil {
                        HStack(spacing: 8) {
                            TextField("6 位授权码", text: $unlockCode)
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                                .font(.body.monospaced())
                            Button("验证解锁") {
                                Task { await submitUnlockCode() }
                            }
                            .buttonStyle(AuroraButtonStyle(fullWidth: false))
                            .disabled(unlockBusy || unlockCode.count != 6)

                            Text("\(unlockLeft)s")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(needFace
                             ? "先验证面容，通过后把 6 位授权码私聊发到你的 QQ，两道都过才执行。"
                             : "点解锁后会把 6 位授权码私聊发到你的 QQ。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if needFace && !needQQ {
                    Text("这台设备用 Face ID 授权：点解锁会先验证面容，通过后才发指令。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let unlockErr {
                    Text(unlockErr).font(.caption2).foregroundStyle(Theme.warning)
                }
                if let unlockMsg {
                    Text(unlockMsg).font(.caption2).foregroundStyle(Theme.accent)
                }
            } else {
                Text("锁屏界面是安全窗口，截图全是黑的，所以解锁不靠点坐标。去网页端「远程控制 → 远程解锁」把数字密码存到云端，这里就能一键注入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .glassCard(radius: 18, padding: 12)
        .task { await loadUnlockStatus() }
    }

    private var unlockMode: String { unlockStatus?.mode ?? "off" }

    /// 两道门可以同时要：Face ID（iOS 本地）+ QQ 授权码（面板校验）
    private var needFace: Bool { unlockStatus?.needFace ?? false }
    private var needQQ: Bool { unlockStatus?.needQQ ?? false }

    private var unlockModeLabel: String {
        if needFace && needQQ { return "Face ID + QQ 授权码" }
        if needFace { return "Face ID 授权" }
        if needQQ { return "QQ 授权码" }
        return "直接解锁"
    }

    /// 锁屏界面截图全黑，所以流程是：唤醒 → 上滑 → 注入 PIN 键值 → 回车。
    /// 这里只负责把「授权」这几关按顺序过掉，真正的键值注入在面板和设备侧完成。
    ///
    /// 组合模式（faceid+qq）的顺序是刻意的：先过面容，再去要授权码。
    /// 这样别人拿到你的手机、但不知道 QQ 那边会收到申请，也走不到最后一步。
    private func beginUnlock() async {
        guard !unlockBusy else { return }
        unlockErr = nil
        unlockMsg = nil
        faceVerified = false

        if needFace {
            let ok = await authenticateWithFaceID()
            guard ok else {
                unlockErr = "Face ID 未通过，已取消解锁"
                return
            }
            faceVerified = true
        }

        if needQQ {
            if let ticket = unlockTicket {
                // 已经有票（上次申请过），直接带着码走
                await performUnlock(ticketId: ticket, code: unlockCode, faceId: faceVerified)
                return
            }
            unlockBusy = true
            do {
                let t = try await SmsForwarderAPI.shared.requestUnlockTicket()
                unlockTicket = t.ticketId
                unlockMsg = needFace
                    ? "面容已通过。授权码已私聊发到 QQ，\(t.expiresIn) 秒内有效"
                    : "授权码已私聊发到 QQ，\(t.expiresIn) 秒内有效"
                startUnlockCountdown(t.expiresIn)
            } catch {
                unlockErr = error.localizedDescription
            }
            unlockBusy = false
            return
        }

        await performUnlock(faceId: faceVerified)
    }

    private func submitUnlockCode() async {
        guard !unlockBusy, let ticket = unlockTicket else { return }
        await performUnlock(ticketId: ticket, code: unlockCode, faceId: faceVerified)
    }

    private func performUnlock(ticketId: Int? = nil, code: String? = nil, faceId: Bool) async {
        unlockBusy = true
        unlockErr = nil
        unlockMsg = nil
        let t0 = Date()
        do {
            let r = try await SmsForwarderAPI.shared.runUnlock(
                ticketId: ticketId ?? unlockTicket,
                code: code ?? (unlockCode.isEmpty ? nil : unlockCode),
                faceId: faceId
            )
            let ms = Int64(Date().timeIntervalSince(t0) * 1000)
            if r.unlocked == true {
                unlockMsg = "已解锁（\(r.costMS ?? ms)ms）"
                push(log: "远程解锁成功", ok: true, cost: r.costMS ?? ms)
                unlockTicket = nil
                unlockCode = ""
                faceVerified = false
                await refreshAll(forceApp: false)
            } else {
                unlockErr = "密码发出去了但锁屏还锁着，检查密码是否正确"
                push(log: "远程解锁未生效", ok: false, cost: r.costMS ?? ms)
            }
        } catch {
            unlockErr = error.localizedDescription
            push(log: "解锁失败", ok: false, cost: Int64(Date().timeIntervalSince(t0) * 1000))
        }
        unlockBusy = false
    }

    private func loadUnlockStatus() async {
        do {
            unlockStatus = try await SmsForwarderAPI.shared.fetchUnlockStatus()
        } catch {
            unlockStatus = nil
        }
    }

    private func startUnlockCountdown(_ seconds: Int) {
        unlockLeft = seconds
        Task {
            while unlockLeft > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                unlockLeft -= 1
            }
            unlockTicket = nil
        }
    }

    /// 本地 Face ID / Touch ID 校验：不通过就一个字节都不发。
    @MainActor
    private func authenticateWithFaceID() async -> Bool {
        let ctx = LAContext()
        ctx.localizedCancelTitle = "取消解锁"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            // 没有面容/指纹的机器退回设备密码，仍然比直接放行强
            return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication,
                                                  localizedReason: "验证身份后解锁被控机")) ?? false
        }
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                              localizedReason: "验证身份后解锁被控机")) ?? false
    }

    // MARK: - 手势条

    private var gestureBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                keyButton("返回", "chevron.backward", "back")
                keyButton("Home", "house", "home")
                keyButton("最近", "square.on.square", "recents")
            }

            HStack(spacing: 10) {
                Button {
                    Task { await refreshAll(forceApp: true) }
                } label: {
                    Label(loading ? "抓取中…" : "刷新画面", systemImage: "arrow.clockwise")
                }
                .buttonStyle(AuroraButtonStyle(fullWidth: true))
                .disabled(loading)
                .opacity(loading ? 0.6 : 1)

                Button {
                    live.toggle()
                } label: {
                    Label(live ? "暂停" : "实时", systemImage: live ? "pause.fill" : "play.fill")
                }
                .buttonStyle(AuroraButtonStyle(fullWidth: false))
            }

            if let hint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(Theme.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .glassCard(radius: 18, padding: 12)
    }

    private func keyButton(_ title: String, _ icon: String, _ key: String) -> some View {
        Button {
            Task { await sendKey(key, title: title) }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
            )
            .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 记录

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            AuroraSectionHeader(title: "操作记录", subtitle: "最近 \(min(logs.count, 20)) 条")
            if logs.isEmpty {
                Text("还没有操作。直接在画面上点一下试试。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(logs.prefix(20)) { l in
                    HStack(spacing: 8) {
                        Text(Self.clock.string(from: l.time))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                        Text(l.text)
                            .font(.caption)
                            .foregroundStyle(l.ok ? Color.primary : Theme.danger)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(l.costMS)ms")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 18, padding: 14)
    }

    // MARK: - 手势

    private func gesture(in rect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if startPoint == nil {
                    let p = clampPoint(value.startLocation, in: rect)
                    startPoint = p
                    currentPoint = p
                    pressStart = Date()
                    moved = false
                    rippleAt = p
                    withAnimation(.easeOut(duration: 0.18)) { showRipple = true }
                }
                let p = clampPoint(value.location, in: rect)
                currentPoint = p
                let dx = p.x - (startPoint?.x ?? p.x)
                let dy = p.y - (startPoint?.y ?? p.y)
                if hypot(dx, dy) > swipeMin { moved = true }
            }
            .onEnded { _ in
                defer {
                    startPoint = nil
                    currentPoint = nil
                    withAnimation(.easeOut(duration: 0.2)) { showRipple = false }
                }
                guard let s = startPoint, let e = currentPoint, rect.width > 0, rect.height > 0 else { return }
                let nx1 = (s.x - rect.minX) / rect.width
                let ny1 = (s.y - rect.minY) / rect.height
                let nx2 = (e.x - rect.minX) / rect.width
                let ny2 = (e.y - rect.minY) / rect.height
                let held = Date().timeIntervalSince(pressStart ?? Date()) * 1000
                let dist = hypot(e.x - s.x, e.y - s.y)

                if moved && dist > swipeMin {
                    Task { await sendSwipe(nx1, ny1, nx2, ny2, durationMS: Int(min(1200, max(120, held)))) }
                } else if held >= holdMS {
                    Task { await sendTap(nx1, ny1, durationMS: Int(min(1500, held))) }
                } else {
                    Task { await sendTap(nx1, ny1, durationMS: 0) }
                }
            }
    }

    // MARK: - 请求

    private func liveLoop() async {
        guard live else { return }
        while live && !Task.isCancelled {
            await refreshAll(forceApp: true)
            try? await Task.sleep(nanoseconds: 1_300_000_000)
        }
    }

    private func refreshAll(forceApp: Bool) async {
        await capture()
        if forceApp || app == nil { await loadForeground() }
    }

    private func capture() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await api.captureScreen()
            guard let data = result.imageData, let img = UIImage(data: data) else {
                errorText = "画面数据解析失败：设备回传的不是有效图片"
                return
            }
            image = img
            shot = result
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func loadForeground() async {
        do {
            app = try await api.foregroundApp()
            appError = nil
        } catch {
            // 老模块没有这个接口：画面照用，只是不显示应用名
            app = nil
            appError = error.localizedDescription
        }
    }

    private func sendTap(_ nx: Double, _ ny: Double, durationMS: Int) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let t0 = Date()
        do {
            let r = try await api.inputTap(nx: nx, ny: ny, durationMS: durationMS)
            let cost = r.costMS ?? Int64(Date().timeIntervalSince(t0) * 1000)
            lastAction = "\(durationMS > 0 ? "长按" : "点击") \(pct(nx)), \(pct(ny))"
            hint = nil
            push(log: lastAction, ok: true, cost: cost)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch {
            let msg = error.localizedDescription
            lastAction = "失败：\(msg)"
            hint = msg
            push(log: "点击失败", ok: false, cost: Int64(Date().timeIntervalSince(t0) * 1000))
        }
        if live { await capture() }
    }

    private func sendSwipe(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, durationMS: Int) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let t0 = Date()
        do {
            let r = try await api.inputSwipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMS: durationMS)
            let cost = r.costMS ?? Int64(Date().timeIntervalSince(t0) * 1000)
            lastAction = "滑动 \(pct(x1)),\(pct(y1)) → \(pct(x2)),\(pct(y2))"
            hint = nil
            push(log: lastAction, ok: true, cost: cost)
        } catch {
            let msg = error.localizedDescription
            lastAction = "失败：\(msg)"
            hint = msg
            push(log: "滑动失败", ok: false, cost: Int64(Date().timeIntervalSince(t0) * 1000))
        }
        if live { await capture() }
    }

    private func sendKey(_ key: String, title: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let t0 = Date()
        do {
            let r = try await api.inputKey(key)
            let cost = r.costMS ?? Int64(Date().timeIntervalSince(t0) * 1000)
            lastAction = "按键 \(title)"
            hint = nil
            push(log: lastAction, ok: true, cost: cost)
        } catch {
            let msg = error.localizedDescription
            lastAction = "失败：\(msg)"
            hint = msg
            push(log: "按键失败", ok: false, cost: Int64(Date().timeIntervalSince(t0) * 1000))
        }
        if live { await capture() }
    }

    // MARK: - 工具

    private func push(log: String, ok: Bool, cost: Int64) {
        logs.insert(ActionLog(time: Date(), text: log, ok: ok, costMS: cost), at: 0)
        if logs.count > 40 { logs.removeLast(logs.count - 40) }
    }

    private func pct(_ v: Double) -> String {
        String(format: "%.0f%%", v * 100)
    }

    private func metaText(_ s: ScreenShotResult) -> String {
        var bits: [String] = []
        if let w = s.width, let h = s.height { bits.append("\(w)×\(h)") }
        if let kb = s.bytes { bits.append("\(max(1, kb / 1024)) KB") }
        if let c = s.costMS { bits.append("设备 \(c)ms") }
        if let t = s.ts { bits.append(DateUtil.format(timestamp: t)) }
        return bits.joined(separator: " · ")
    }

    /// aspect-fit 之后图片在容器里的真实矩形——手势必须按它换算，
    /// 否则 letterbox 的空白区会被算进坐标，点击就偏了。
    private func fitRect(in size: CGSize) -> CGRect {
        guard let img = image else { return CGRect(origin: .zero, size: size) }
        let iw = img.size.width
        let ih = img.size.height
        guard iw > 0, ih > 0, size.width > 0, size.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let scale = min(size.width / iw, size.height / ih)
        let w = iw * scale
        let h = ih * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func clampPoint(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, rect.minX), rect.maxX),
                y: min(max(p.y, rect.minY), rect.maxY))
    }
}

#Preview {
    RemoteControlView()
}
