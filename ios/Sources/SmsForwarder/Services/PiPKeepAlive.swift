import AVFoundation
import AVKit
import SwiftUI
import UIKit
import ObjectiveC
import Observation

/// 后台保活：画中画（PiP）+ 静音音频
///
/// 思路参考 GlobalRefresh-PiP：
/// - 用 `AVPictureInPictureVideoCallViewController` 挂在画中画上，小窗里显示电量/状态，
///   只要画中画在播放，App 就不会被系统立刻挂起；
/// - 同时用 `.playback` 音频会话循环播放一段静音音频兜底，锁屏后也能续命；
/// - 关闭开关会同时停掉画中画和音频，不再占后台。
///
/// 代价：屏幕上会有一个很小的悬浮窗（可拖到角落）。
@Observable
final class PiPKeepAlive: NSObject {
    static let shared = PiPKeepAlive()

    private let enabledKey = "io.smsforwarder.pip.enabled"
    /// 悬浮窗是否隐藏（默认隐藏：0.1pt，几乎不可见但保活仍生效）
    let hideWindowKey = "io.smsforwarder.pip.hidewindow"

    /// 隐藏悬浮窗开关（改完会重启画中画生效）
    var hideWindow: Bool {
        get {
            if let v = UserDefaults.standard.object(forKey: hideWindowKey) as? Bool { return v }
            return true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: hideWindowKey)
            guard enabled else { return }
            teardownOnly()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.setupPiP()
            }
        }
    }

    /// 开关（持久化）
    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            if newValue { start() } else { stop() }
        }
    }

    /// 画中画是否已起来
    var isActive: Bool = false
    /// 最近一次错误/状态
    var statusText: String = "未开启"
    /// 启动时间
    var startedAt: String = ""

    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var contentController: AVPictureInPictureVideoCallViewController?
    @ObservationIgnored private var sourceView: UIView?
    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var hostController: UIHostingController<AnyView>?
    @ObservationIgnored private var restartWork: DispatchWorkItem?
    @ObservationIgnored private var hideTimer: Timer?

    // MARK: - 隐藏 PiP 控件（参考 GlobalRefresh-PiP 的做法）

    /// GlobalRefresh-PiP 用私有接口把 PiP 的关闭/还原控件样式改成 5（隐藏），
    /// 再配合 0.1pt 高度，小窗就变成一条看不见的细线。这里做同样的事，
    /// 但全部用运行时探测 + 容错，方法不存在就安静跳过，绝不崩。
    private static let hiddenControlsStyle = 5

    private static func callIntSetter(_ object: NSObject, selectorName: String, value: Int) -> Bool {
        let sel = NSSelectorFromString(selectorName)
        guard object.responds(to: sel), let cls = object_getClass(object),
              let method = class_getInstanceMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, Int) -> Void
        let imp = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        imp(object, sel, value)
        return true
    }

    private static func callProxyControlsSetter(_ object: NSObject, value: Int) -> Bool {
        let sel = NSSelectorFromString("setControlsStyle:animated:withCompletionHandler:")
        guard let cls = object_getClass(object),
              let method = class_getInstanceMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, Int, ObjCBool, AnyObject?) -> Void
        let imp = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        imp(object, sel, value, false, nil)
        return true
    }

    /// 对控制器本身和它的内部代理各提交一次「隐藏控件」
    private func hidePiPControls() {
        guard let pip = pipController else { return }
        _ = Self.callIntSetter(pip, selectorName: "setControlsStyle:", value: Self.hiddenControlsStyle)
        if let adapter = pip.value(forKey: "platformAdapter") as? NSObject {
            if let proxy = adapter.value(forKey: "pegasusProxy") as? NSObject {
                _ = Self.callProxyControlsSetter(proxy, value: Self.hiddenControlsStyle)
            }
            _ = Self.callIntSetter(adapter, selectorName: "setControlsStyle:", value: Self.hiddenControlsStyle)
        }
    }

    // MARK: - 开关

    func autoStartIfNeeded() {
        guard enabled else { return }
        start()
    }

    func start() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            statusText = "此设备不支持画中画"
            return
        }
        configureAudio()
        startAudioLoop()
        startHideTimer()
        DispatchQueue.main.async { [weak self] in
            self?.setupPiP()
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        startedAt = f.string(from: Date())
        statusText = "正在启动画中画…"
    }

    func stop() {
        restartWork?.cancel()
        restartWork = nil
        hideTimer?.invalidate()
        hideTimer = nil
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil
        hostController?.view.removeFromSuperview()
        hostController = nil
        contentController = nil
        sourceView?.removeFromSuperview()
        sourceView = nil
        audioPlayer?.stop()
        audioPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        isActive = false
        statusText = "已关闭"
    }

    // MARK: - 画中画

    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    private func setupPiP() {
        guard pipController == nil, let window = keyWindow() else {
            statusText = "拿不到窗口，稍后重试"
            return
        }

        // 1pt 源视图：系统要求画中画有一个"来源视图"在屏幕上
        let src = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        src.backgroundColor = .clear
        src.isUserInteractionEnabled = false
        window.addSubview(src)
        sourceView = src

        // 画中画内容：隐藏时用 300×0.1 的极扁窗口（参考 GlobalRefresh-PiP），
        // 再叠加隐藏控件样式，肉眼几乎看不到但仍保持会话；
        // 需要看状态时可在设置里关掉「隐藏悬浮窗」恢复 260×160 小卡片。
        let content = AVPictureInPictureVideoCallViewController()
        let hideWindow = UserDefaults.standard.object(forKey: self.hideWindowKey) as? Bool ?? true
        content.preferredContentSize = hideWindow
            ? CGSize(width: 300, height: 0.1)
            : CGSize(width: 260, height: 160)
        content.view.backgroundColor = .black
        content.view.isOpaque = true

        let host = UIHostingController(rootView: AnyView(PiPStatusCard()))
        host.view.frame = CGRect(origin: .zero, size: content.preferredContentSize)
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.backgroundColor = .clear
        content.addChild(host)
        content.view.addSubview(host.view)
        host.didMove(toParent: content)
        hostController = host
        contentController = content

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: src,
            contentViewController: content
        )
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = pip

        // 必须等一帧，否则 startPictureInPicture 常被告知"不可用"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let pip = self.pipController else { return }
            if pip.isPictureInPictureActive {
                self.isActive = true
                self.statusText = "画中画运行中"
                return
            }
            guard pip.isPictureInPicturePossible else {
                self.statusText = "画中画暂不可用，切到后台后自动重试"
                self.scheduleRestart()
                return
            }
            pip.startPictureInPicture()
        }
    }

    /// 系统在切换前后台、改变尺寸时可能把控件画回来，定时补一次「隐藏控件」
    private func startHideTimer() {
        hideTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let self, self.pipController?.isPictureInPictureActive == true else { return }
            self.hidePiPControls()
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    private func scheduleRestart() {        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled else { return }
            if let pip = self.pipController, pip.isPictureInPictureActive { return }
            self.teardownOnly()
            self.setupPiP()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func teardownOnly() {
        pipController?.delegate = nil
        pipController = nil
        hostController?.view.removeFromSuperview()
        hostController = nil
        contentController = nil
        sourceView?.removeFromSuperview()
        sourceView = nil
    }

    // MARK: - 音频

    private func configureAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            statusText = "音频会话失败：\(error.localizedDescription)"
        }
    }

    /// 生成一段静音 WAV（8kHz/16bit/单声道，5 秒）并循环播放，保证后台有音频活动
    private func silentWavData(seconds: Double = 5) -> Data {
        let sampleRate = 8000
        let channels = 1
        let bits = 16
        let frames = Int(Double(sampleRate) * seconds)
        let byteRate = sampleRate * channels * bits / 8
        let blockAlign = channels * bits / 8
        let dataSize = frames * blockAlign

        var d = Data()
        func appendU32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }

        d.append(contentsOf: Array("RIFF".utf8))
        appendU32(UInt32(36 + dataSize))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        appendU32(16)
        appendU16(1)                      // PCM
        appendU16(UInt16(channels))
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(byteRate))
        appendU16(UInt16(blockAlign))
        appendU16(UInt16(bits))
        d.append(contentsOf: Array("data".utf8))
        appendU32(UInt32(dataSize))
        d.append(Data(repeating: 0, count: dataSize))
        return d
    }

    private func startAudioLoop() {
        guard audioPlayer == nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("smsf_silence.wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? silentWavData().write(to: url)
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            audioPlayer = player
        } catch {
            statusText = "静音音频启动失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PiPKeepAlive: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        statusText = "画中画运行中"
        print("[PiP] started")
        // 启动后立即隐藏控件，再补两次（系统会在首帧/尺寸变化后重画控件）
        hidePiPControls()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.hidePiPControls() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in self?.hidePiPControls() }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = false
        statusText = "画中画已停止"
        print("[PiP] stopped")
        // 用户手动关掉小窗后，如果开关还开着就补一次
        if enabled { scheduleRestart() }
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isActive = false
        statusText = "画中画启动失败：\(error.localizedDescription)"
        print("[PiP] failed: \(error)")
        if enabled { scheduleRestart() }
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - 小窗内容

/// 画中画里显示的小卡片：电量 + 定位 + 最近上报时间
struct PiPStatusCard: View {
    @State private var batteryText: String = "--"
    @State private var locationText: String = "定位中…"
    @State private var updatedText: String = ""

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.11, blue: 0.22),
                                    Color(red: 0.02, green: 0.05, blue: 0.12)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(Color.green).frame(width: 8, height: 8)
                    Text("SmsForwarder").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    Spacer()
                    Text(updatedText).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                }
                HStack(spacing: 14) {
                    Label(batteryText, systemImage: "battery.75")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                    Text(locationText)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                }
            }
            .padding(12)
        }
        .task { await refresh() }
    }

    private func refresh() async {
        while !Task.isCancelled {
            let reporter = LocalReporter.shared
            let snap = reporter.snapshot
            batteryText = (snap?.battery ?? -1) >= 0 ? "\(snap!.battery)%" : "--"
            if let addr = snap?.address, !addr.isEmpty {
                locationText = addr
            } else if snap?.latitude != nil {
                locationText = "已定位"
            } else {
                locationText = "定位中…"
            }
            if let at = reporter.lastReportAt {
                let f = DateFormatter(); f.dateFormat = "HH:mm"
                updatedText = f.string(from: at)
            }
            try? await Task.sleep(nanoseconds: 20 * 1_000_000_000)
        }
    }
}
