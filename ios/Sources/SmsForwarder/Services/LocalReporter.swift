import Foundation
import Observation
import UIKit
import CoreLocation
import Network
import BackgroundTasks

// MARK: - 本机上报配置

/// iPhone 端上报配置（独立 UserDefaults key，避免污染已有登录数据）
struct LocalReportSettings: Codable, Equatable {
    /// 是否开启本机状态上报
    var enabled: Bool
    /// 上报地址（面板 iOS 上报接口）
    var reportURL: String
    /// 设备令牌（面板「iOS 设备」里生成，X-Device-Token）
    var deviceToken: String
    /// 前台上报间隔（秒）
    var interval: Int

    static let `default` = LocalReportSettings(
        enabled: false,
        reportURL: "https://api.xiaoyyua.top/api/ios/report",
        deviceToken: "",
        interval: 300
    )

    var isValid: Bool {
        enabled && !deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !reportURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 上报配置持久化
final class LocalReportStore {
    static let shared = LocalReportStore()
    private let key = "io.smsforwarder.localReport"

    var settings: LocalReportSettings {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let decoded = try? JSONDecoder().decode(LocalReportSettings.self, from: data) else {
                return .default
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }
}

// MARK: - 上报快照

/// 一次上报的完整快照（同时用于 UI 展示）
struct LocalSnapshot {
    var battery: Int = -1
    var charging: Bool = false
    var batteryState: String = "unknown"
    var latitude: Double?
    var longitude: Double?
    var accuracy: Double = 0
    var address: String = ""
    var network: String = "unknown"
    var appVersion: String = ""
    var osVersion: String = ""
    var model: String = ""
    var lowPowerMode: Bool = false
    var capturedAt: Date = Date()

    var payload: [String: Any] {
        var dict: [String: Any] = [
            "battery": battery,
            "charging": charging,
            "battery_state": batteryState,
            "network": network,
            "app_version": appVersion,
            "os_version": osVersion,
            "model": model,
            "extra": [
                "low_power_mode": lowPowerMode,
                "source": "ios-app",
                "captured_at": Int(capturedAt.timeIntervalSince1970 * 1000)
            ]
        ]
        if let lat = latitude, let lng = longitude {
            dict["latitude"] = lat
            dict["longitude"] = lng
            dict["accuracy"] = accuracy
            dict["address"] = address
        }
        return dict
    }
}

// MARK: - 本机上报器

/// iPhone 自身状态上报：电量 / 充电 / 网络 / 定位 / 型号
///
/// 设计要点：
/// - iPhone 不能被面板反向调用，只能由 App 主动 POST 到面板 `/api/ios/report`
/// - 鉴权用设备令牌（X-Device-Token），与面板登录 token 无关，退出登录也能上报
/// - 前台按间隔上报；后台靠 significantLocationChanges 唤醒 + BGAppRefreshTask 补报
@Observable
final class LocalReporter {
    static let shared = LocalReporter()

    /// 当前配置
    var settings: LocalReportSettings = LocalReportStore.shared.settings
    /// 是否正在按间隔上报
    var isRunning: Bool = false
    /// 最近一次上报时间
    var lastReportAt: Date?
    /// 最近一次上报结果描述
    var lastResult: String = "尚未上报"
    /// 最近一次错误
    var lastError: String = ""
    /// 是否正在上报
    var uploading: Bool = false
    /// 最近一次采集的快照（供 UI 展示）
    var snapshot: LocalSnapshot?
    /// 定位授权状态描述
    var locationAuth: String = "未请求"
    /// 上报次数
    var reportCount: Int = 0
    /// 设备令牌失效（上报 401），需要重新自动注册
    var tokenInvalid: Bool = false

    @ObservationIgnored private let store = LocalReportStore.shared
    @ObservationIgnored private let lm = CLLocationManager()
    @ObservationIgnored private let locDelegate = ReportLocationDelegate()
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let monitorQueue = DispatchQueue(label: "io.smsforwarder.report.netmon")
    @ObservationIgnored private var networkType: String = "unknown"
    @ObservationIgnored private var lastLocation: CLLocation?
    @ObservationIgnored private var lastAddress: String = ""
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var netMonitorStarted = false

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        locDelegate.onAuthChange = { [weak self] status in
            guard let self else { return }
            DispatchQueue.main.async { self.locationAuth = Self.describe(status) }
        }
    }

    // MARK: - 生命周期

    /// 读取最新配置并启动/停止
    func apply() {
        settings = store.settings
        if settings.isValid {
            start()
        } else {
            stop()
            if settings.enabled && settings.deviceToken.isEmpty {
                lastResult = "已开启，但缺少设备令牌"
            }
        }
    }

    /// 保存配置并立即生效
    func save(_ newSettings: LocalReportSettings) {
        store.settings = newSettings
        settings = newSettings
        apply()
        if newSettings.isValid {
            Task { await reportNow(reason: "保存配置后立即上报") }
        }
    }

    func start() {
        guard settings.isValid else { return }
        if loopTask != nil { return }

        startNetworkMonitor()
        requestLocationIfNeeded()

        let interval = max(30, settings.interval)
        isRunning = true
        print("[Report] start: url=\(settings.reportURL) interval=\(interval)s")
        loopTask = Task { [weak self] in
            await self?.reportNow(reason: "启动")
            while !Task.isCancelled {
                let seconds = UInt64(max(30, self?.settings.interval ?? 300))
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if Task.isCancelled { break }
                await self?.reportNow(reason: "定时")
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
        print("[Report] stopped")
    }

    // MARK: - 上报

    /// 采集并上报一次
    func reportNow(reason: String = "手动") async {
        guard settings.isValid else {
            await MainActor.run {
                self.lastResult = "未开启或缺少设备令牌"
            }
            return
        }
        await MainActor.run { self.uploading = true }
        let snap = await collectSnapshot()
        await MainActor.run { self.snapshot = snap }

        do {
            try await post(snap)
            await MainActor.run {
                self.uploading = false
                self.lastReportAt = Date()
                self.reportCount += 1
                self.lastError = ""
                self.lastResult = "上报成功（\(reason)）"
            }
            print("[Report] ok reason=\(reason) battery=\(snap.battery) net=\(snap.network)")
        } catch {
            await MainActor.run {
                self.uploading = false
                self.lastError = error.localizedDescription
                self.lastResult = "上报失败：\(error.localizedDescription)"
            }
            print("[Report] failed reason=\(reason) err=\(error.localizedDescription)")
            if tokenInvalid {
                tokenInvalid = false
                // 令牌失效：自动重新走一遍注册/匹配，拿到新令牌后自动恢复上报
                Task { [weak self] in
                    guard let self, self.settings.enabled else { return }
                    _ = await DeviceRegistrar.shared.ensureRegistered(forceNewToken: true)
                    self.apply()
                }
            }
        }
    }

    private func post(_ snap: LocalSnapshot) async throws {
        guard let url = URL(string: settings.reportURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ReportError.badURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(settings.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines),
                     forHTTPHeaderField: "X-Device-Token")
        req.httpBody = try JSONSerialization.data(withJSONObject: snap.payload, options: [])

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw ReportError.badResponse }
        if http.statusCode == 401 {
            // 设备令牌失效（面板删过设备/换过令牌）：清掉本地令牌，交给自动注册重新匹配
            var s = store.settings
            s.deviceToken = ""
            store.settings = s
            await MainActor.run { self.tokenInvalid = true }
            throw ReportError.server(401, "设备令牌失效，正在重新注册")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ReportError.http(http.statusCode, String(data: data.prefix(200), encoding: .utf8) ?? "")
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            throw ReportError.server(code, obj["msg"] as? String ?? "")
        }
    }

    // MARK: - 采集

    private func collectSnapshot() async -> LocalSnapshot {
        var snap = LocalSnapshot()
        snap.capturedAt = Date()

        let device = UIDevice.current
        let level = device.batteryLevel
        snap.battery = level < 0 ? -1 : Int((level * 100).rounded())
        switch device.batteryState {
        case .charging:
            snap.charging = true
            snap.batteryState = level >= 0.99 ? "full" : "charging"
        case .full:
            snap.charging = true
            snap.batteryState = "full"
        case .unplugged:
            snap.charging = false
            snap.batteryState = "unplugged"
        default:
            snap.charging = false
            snap.batteryState = "unknown"
        }

        snap.network = networkType
        snap.osVersion = device.systemVersion
        snap.model = Self.hardwareIdentifier()
        snap.appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
        snap.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

        if let loc = await currentLocation() {
            snap.latitude = loc.coordinate.latitude
            snap.longitude = loc.coordinate.longitude
            snap.accuracy = max(0, loc.horizontalAccuracy)
            snap.address = await reverseGeocode(loc) ?? lastAddress
            lastAddress = snap.address
        } else {
            snap.address = lastAddress
        }
        return snap
    }

    // MARK: - 定位

    private func requestLocationIfNeeded() {
        let status = lm.authorizationStatus
        locationAuth = Self.describe(status)
        switch status {
        case .notDetermined:
            lm.requestWhenInUseAuthorization()
        default:
            break
        }
    }

    private func currentLocation() async -> CLLocation? {
        // 5 分钟内的缓存位置直接复用，省电
        if let last = lastLocation, Date().timeIntervalSince(last.timestamp) < 300 {
            return last
        }
        let status = lm.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            locationAuth = Self.describe(status)
            return lastLocation
        }
        let loc = await withCheckedContinuation { (cont: CheckedContinuation<CLLocation?, Never>) in
            let box = ResumeBox(cont)
            DispatchQueue.main.async {
                self.locDelegate.onLocation = { location in
                    box.resume(location)
                }
                self.lm.delegate = self.locDelegate
                self.lm.desiredAccuracy = kCLLocationAccuracyHundredMeters
                self.lm.requestLocation()
            }
            // 4 秒兜底，避免后台唤醒时长时间挂起
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                box.resume(self.lm.location)
            }
        }
        if let loc { lastLocation = loc }
        return loc ?? lastLocation
    }

    private func reverseGeocode(_ loc: CLLocation) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let box = ResumeBox(cont)
            CLGeocoder().reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "zh_CN")) { placemarks, _ in
                guard let p = placemarks?.first else { box.resume(nil); return }
                let parts = [p.administrativeArea, p.locality, p.subLocality, p.name]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                var unique: [String] = []
                for part in parts where !unique.contains(part) { unique.append(part) }
                box.resume(unique.isEmpty ? nil : unique.joined(separator: ""))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { box.resume(nil) }
        }
    }

    // MARK: - 网络

    private func startNetworkMonitor() {
        guard !netMonitorStarted else { return }
        netMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let type: String
            if path.status != .satisfied {
                type = "offline"
            } else if path.usesInterfaceType(.wifi) {
                type = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                type = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                type = "ethernet"
            } else {
                type = "other"
            }
            DispatchQueue.main.async { self.networkType = type }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    // MARK: - 工具

    static func hardwareIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let machine = withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        return machine.isEmpty ? UIDevice.current.model : machine
    }

    private static func describe(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "未请求"
        case .restricted: return "受限"
        case .denied: return "已拒绝"
        case .authorizedAlways: return "始终允许"
        case .authorizedWhenInUse: return "使用期间"
        @unknown default: return "未知"
        }
    }
}

// MARK: - 辅助类型

private enum ReportError: LocalizedError {
    case badURL
    case badResponse
    case http(Int, String)
    case server(Int, String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "上报地址无效"
        case .badResponse: return "响应异常"
        case .http(let code, let body): return "HTTP \(code) \(body.prefix(80))"
        case .server(let code, let msg): return "服务端 code=\(code) \(msg)"
        }
    }
}

/// 保证 continuation 只 resume 一次（超时兜底与回调竞争时安全）
private final class ResumeBox<T> {
    private var cont: CheckedContinuation<T, Never>?
    private let lock = NSLock()

    init(_ cont: CheckedContinuation<T, Never>) {
        self.cont = cont
    }

    func resume(_ value: T) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

/// 独立定位代理（避免 LocalReporter 继承 NSObject）
private final class ReportLocationDelegate: NSObject, CLLocationManagerDelegate {
    var onLocation: ((CLLocation?) -> Void)?
    var onAuthChange: ((CLAuthorizationStatus) -> Void)?

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        onLocation?(locations.last)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        onLocation?(manager.location)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        onAuthChange?(manager.authorizationStatus)
    }
}

// MARK: - 后台刷新

/// 后台补报：注册 BGAppRefreshTask，系统空闲时唤醒补一次上报
enum ReportBackgroundScheduler {
    static let taskIdentifier = "io.smsforwarder.report.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            schedule()
            let work = Task {
                await LocalReporter.shared.reportNow(reason: "后台刷新")
                refresh.setTaskCompleted(success: true)
            }
            refresh.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        guard LocalReporter.shared.settings.isValid else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
