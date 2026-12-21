import ActivityKit
import Foundation
import Observation
import UserNotifications
import UIKit

// MARK: - 灵动岛管理器

/// 验证码通知管理器
///
/// 关键约束（踩过的坑）：
/// - 后台调 `Activity.request` 会被系统拒绝，或者只落到锁屏/通知中心、不进灵动岛；
/// - 所以这里用「常驻待命活动」：App 在前台时先挂一个极简的守护胶囊，
///   来验证码时改成验证码内容（`update`），后台更新是允许的，灵动岛必然弹出来；
/// - 同时最多只保留一个活动，多余的一律结束，避免灵动岛被旧活动占住。
///
/// 双通道通知：
/// 1. Live Activity（灵动岛）— 待命活动上 update
/// 2. 本地通知 — 后台可靠后备，即使灵动岛被关也能看到验证码
@Observable
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    var lastDebugLog: String = ""
    var activitiesEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }
    var lastUpdatePath: String = ""
    var pendingCount: Int = 0
    /// 通知权限是否已授权
    var notificationAuthorized: Bool = false
    /// 当前活跃活动数（诊断用）
    var activeCount: Int = 0
    /// 当前活动是待命态还是验证码态
    var showingStandby: Bool = true

    private var lastProcessedContent: String = ""
    private var lastProcessedTime: Date = .distantPast
    private var resetTimer: Timer?
    private var pendingSMS: PendingCode?
    /// 后台补上岛的重试定时器
    private var pendingRetryTimer: Timer?
    private var retryLeft: Int = 0
    /// 最近一次验证码时间，用于回到前台判断是否该退回待命
    private var lastCodeAt: Date = .distantPast
    private var lastCodeMinutes: Int = 5
    private var isRequesting = false
    private var heartbeat: Timer?

    struct PendingCode {
        let rule: CodeRule
        let projectName: String
        let code: String
        let sender: String
        let deviceName: String
        let timestamp: Date
    }

    // MARK: - 通知权限

    /// 请求本地通知权限（启用监听时调用）
    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async {
                self.notificationAuthorized = granted
                print("[LiveActivity] notification permission: \(granted ? "granted" : "denied")")
            }
        }
    }

    /// 只读取当前授权状态（用户可能在系统设置里改过）
    func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let ok = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                if self.notificationAuthorized != ok {
                    print("[LiveActivity] notification status -> \(ok ? "authorized" : "denied")")
                }
                self.notificationAuthorized = ok
            }
        }
    }

    /// 跳到系统的「通知」设置页，让用户把被拒的权限打开
    func openSystemNotificationSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - 开关

    /// 灵动岛总开关（默认开启），与「安卓短信转发监听」解耦
    var islandEnabled: Bool {
        UserDefaults.standard.object(forKey: "io.smsforwarder.codeIslandEnabled") as? Bool ?? true
    }

    /// 常驻待命（默认开启）：没有验证码时也在岛上挂一个守护胶囊。
    /// 关掉它，后台来的验证码就只能靠系统通知，灵动岛弹不出来。
    var standbyEnabled: Bool {
        UserDefaults.standard.object(forKey: "io.smsforwarder.islandStandby") as? Bool ?? true
    }

    func setIslandEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "io.smsforwarder.codeIslandEnabled")
        if !on { endAll() } else { ensureStandby(force: true) }
    }

    func setStandbyEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "io.smsforwarder.islandStandby")
        if on {
            ensureStandby(force: true)
        } else if !showingCode {
            endAll()
        }
    }

    private var showingCode: Bool {
        lastCodeAt.timeIntervalSinceNow > -TimeInterval(lastCodeMinutes * 60)
    }

    // MARK: - 短信处理

    func handleSMS(deviceId: Int, deviceName: String, sms: WSSmsRecord) {
        let content = sms.content ?? ""
        guard !content.isEmpty else {
            lastDebugLog = "[\(timeStr())] 收到空短信，跳过"
            return
        }

        let now = Date()
        if content == lastProcessedContent && now.timeIntervalSince(lastProcessedTime) < 5 {
            return
        }
        lastProcessedContent = content
        lastProcessedTime = now

        let rules = RuleStore.shared.matchingRules(deviceId: deviceId, content: content)
        guard let rule = rules.first else {
            lastDebugLog = "[\(timeStr())] 设备\(deviceId)无匹配规则\n短信: \(String(content.prefix(60)))"
            return
        }
        guard let code = CodeExtractor.code(from: content) else {
            lastDebugLog = "[\(timeStr())] 未提取到验证码\n短信: \(String(content.prefix(60)))"
            return
        }

        let projectName = CodeExtractor.projectName(from: content, fallback: sms.name)
        let sender = (sms.name?.isEmpty == false ? sms.name : sms.number) ?? "未知发送方"

        updateWithCode(rule: rule, projectName: projectName, code: code, sender: sender, deviceName: deviceName)
    }

    /// 本机（iPhone）短信：来自「快捷指令 → smsforwarder://sms」或后台轮询
    /// 不依赖安卓监听开关，也不依赖面板上报是否成功
    func handleShortcutSMS(sender: String, body: String, receivedAt: Date) {
        guard islandEnabled else {
            lastDebugLog = "[\(timeStr())] 灵动岛开关已关闭，跳过"
            return
        }
        let content = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }

        let now = Date()
        if content == lastProcessedContent && now.timeIntervalSince(lastProcessedTime) < 5 { return }
        lastProcessedContent = content
        lastProcessedTime = now

        guard let rule = RuleStore.shared.matchingLocalRules(content: content).first else {
            lastDebugLog = "[\(timeStr())] 本机短信无匹配规则\n短信: \(String(content.prefix(60)))"
            return
        }
        guard let code = CodeExtractor.code(from: content) else {
            lastDebugLog = "[\(timeStr())] 本机短信未提取到验证码\n短信: \(String(content.prefix(60)))"
            return
        }
        let projectName = CodeExtractor.projectName(from: content, fallback: sender)
        updateWithCode(rule: rule, projectName: projectName, code: code,
                       sender: sender, deviceName: "本机 iPhone", receivedAt: receivedAt)
    }

    func testActivity() {
        let testRule = CodeRule(deviceId: 0, deviceName: "测试设备", keyword: "", enabled: true, autoEndMinutes: 2)
        // 测试一律当作前台事件走完整流程
        updateWithCode(rule: testRule, projectName: "测试项目", code: "123456", sender: "测试发送方",
                       deviceName: "测试设备", forceForeground: true)
    }

    // MARK: - 核心逻辑

    private func updateWithCode(rule: CodeRule, projectName: String, code: String, sender: String,
                                deviceName: String, receivedAt: Date = Date(), forceForeground: Bool = false) {
        guard islandEnabled else { return }
        let isActive = UIApplication.shared.applicationState == .active || forceForeground
        lastDebugLog = "[\(timeStr())] 收到验证码: \(projectName) \(code) (前台:\(isActive))"

        let minutes = max(1, rule.autoEndMinutes)
        lastCodeAt = receivedAt
        lastCodeMinutes = minutes

        let state = CodeActivityAttributes.ContentState(
            projectName: projectName, code: code, sender: sender,
            deviceName: deviceName, receivedTime: receivedAt, standby: false
        )
        // stigma：staleDate 稍长于自动结束时间，避免卡片提前变灰
        let content = ActivityContent(
            state: state,
            staleDate: Date().addingTimeInterval(TimeInterval(minutes * 60 + 120)),
            relevanceScore: Date().timeIntervalSince1970
        )

        let active = Activity<CodeActivityAttributes>.activities.filter { $0.activityState == .active }
        if let activity = active.first {
            lastUpdatePath = "update(活动数:\(active.count))"
            print("[LiveActivity] updating existing activity id=\(activity.id)")
            Task { await activity.update(content) }
            // 多余的旧活动结束，免得灵动岛被占住
            for extra in active.dropFirst() {
                Task { await extra.end(dismissalPolicy: .immediate) }
            }
            refreshCounters()
            scheduleRevert(minutes: minutes)
        } else if isActive {
            createActivity(content: content, ruleId: rule.id, path: "request(前台成功)")
            scheduleRevert(minutes: minutes)
        } else {
            // 后台没有活跃活动：request 会被拒/不上岛，先记下来，回前台再补
            lastUpdatePath = "后台无活动→等前台补"
            pendingSMS = PendingCode(rule: rule, projectName: projectName, code: code,
                                     sender: sender, deviceName: deviceName, timestamp: receivedAt)
            pendingCount = 1
            print("[LiveActivity] background without activity, queued for foreground")
        }

        // 通道 2：本地通知（后台时发送，前台时跳过避免打扰）
        if !isActive {
            sendLocalNotification(projectName: projectName, code: code, sender: sender, deviceName: deviceName)
            lastDebugLog = "[\(timeStr())] 验证码: \(projectName) \(code) (后台通知已发送)"
        }
    }

    private func createActivity(content: ActivityContent<CodeActivityAttributes.ContentState>,
                                ruleId: String, path: String) {
        DispatchQueue.main.async {
            do {
                let attributes = CodeActivityAttributes(ruleId: ruleId)
                let activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
                self.lastUpdatePath = path
                print("[LiveActivity] created activity id=\(activity.id)")
            } catch {
                self.lastUpdatePath = "request失败:\(error.localizedDescription)"
                print("[LiveActivity] request failed: \(error.localizedDescription)")
            }
            self.refreshCounters()
        }
    }

    // MARK: - 心跳

    /// 前台每 10 分钟检查一次活动是否还在（系统 8 小时后会强制结束活动）
    func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard UIApplication.shared.applicationState == .active else { return }
            self.ensureStandby()
        }
    }

    // MARK: - 常驻待命

    /// 保证岛上有一个活动：前台调用；没有活动就建一个待命活动
    func ensureStandby(force: Bool = false) {
        guard islandEnabled else { return }
        guard UIApplication.shared.applicationState == .active else { return }

        let active = Activity<CodeActivityAttributes>.activities.filter { $0.activityState == .active }
        refreshCounters()

        if let first = active.first {
            // 有多余活动就清掉，只留一个
            for extra in active.dropFirst() {
                Task { await extra.end(dismissalPolicy: .immediate) }
            }
            if !force {
                // 已有活动：如果展示的是过期验证码，退回待命
                if showingCode == false, lastCodeAt != .distantPast {
                    Task { await revertToStandby() }
                }
                return
            }
        }

        guard standbyEnabled else { return }
        guard !isRequesting else { return }
        isRequesting = true
        Task { @MainActor in
            defer { self.isRequesting = false }
            // 先结束所有残留活动（结束是异步的，给它一点时间落地）
            for a in Activity<CodeActivityAttributes>.activities where a.activityState == .active {
                await a.end(dismissalPolicy: .immediate)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            let state = CodeActivityAttributes.ContentState.standby(deviceName: self.deviceDisplayName)
            let content = ActivityContent(
                state: state,
                staleDate: Date().addingTimeInterval(7 * 3600),
                relevanceScore: 1
            )
            self.createActivity(content: content, ruleId: "standby", path: "待命活动已挂上")
            self.lastDebugLog = "[\(self.timeStr())] 灵动岛待命活动已就绪"
            self.refreshCounters()
        }
    }

    private var deviceDisplayName: String {
        let name = UIDevice.current.name
        return name.isEmpty ? "本机 iPhone" : name
    }

    private func refreshCounters() {
        let acts = Activity<CodeActivityAttributes>.activities
        activeCount = acts.filter { $0.activityState == .active }.count
        showingStandby = !showingCode
    }

    /// 发送本地通知（后台可靠显示验证码）
    private func sendLocalNotification(projectName: String, code: String, sender: String, deviceName: String) {
        let center = UNUserNotificationCenter.current()

        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                print("[LiveActivity] notification not authorized, skipping")
                return
            }

            let notif = UNMutableNotificationContent()
            notif.title = "验证码 - \(projectName)"
            notif.body = code
            notif.subtitle = "\(sender) · \(deviceName)"
            notif.sound = .default
            notif.categoryIdentifier = "CODE_NOTIFICATION"
            notif.interruptionLevel = .timeSensitive  // 突破专注模式

            let request = UNNotificationRequest(
                identifier: "smsf_code_\(Date().timeIntervalSince1970)",
                content: notif,
                trigger: nil  // 立即发送
            )

            center.add(request) { error in
                if let error = error {
                    print("[LiveActivity] notification send error: \(error.localizedDescription)")
                } else {
                    print("[LiveActivity] notification sent: \(projectName) \(code)")
                }
            }
        }
    }

    /// 后台活动还没建起来时的定时补上岛（仅当 App 仍活着）
    private func schedulePendingRetry() {
        pendingRetryTimer?.invalidate()
        retryLeft = 6
        pendingRetryTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            guard self.pendingSMS != nil else {
                timer.invalidate()
                self.pendingRetryTimer = nil
                return
            }
            self.retryLeft -= 1
            if self.retryLeft <= 0 {
                timer.invalidate()
                self.pendingRetryTimer = nil
                self.lastDebugLog = "[\(self.timeStr())] 灵动岛多次重试失败，等回到前台再补显示"
                return
            }
            self.retryPendingInBackground()
        }
    }

    private func retryPendingInBackground() {
        guard let pending = pendingSMS else { return }
        let state = CodeActivityAttributes.ContentState(
            projectName: pending.projectName, code: pending.code, sender: pending.sender,
            deviceName: pending.deviceName, receivedTime: pending.timestamp, standby: false
        )
        let minutes = max(1, pending.rule.autoEndMinutes)
        let content = ActivityContent(state: state,
                                      staleDate: Date().addingTimeInterval(TimeInterval(minutes * 60 + 120)),
                                      relevanceScore: Date().timeIntervalSince1970)
        // 有活动就更新，没有再尝试新建
        if let activity = Activity<CodeActivityAttributes>.activities.first(where: { $0.activityState == .active }) {
            Task { await activity.update(content) }
            pendingSMS = nil
            pendingCount = 0
            lastUpdatePath = "pending→update"
            return
        }
        do {
            _ = try Activity.request(attributes: CodeActivityAttributes(ruleId: pending.rule.id), content: content, pushType: nil)
            pendingSMS = nil
            pendingCount = 0
            lastUpdatePath = "pending→重试成功"
            lastDebugLog = "[\(timeStr())] 灵动岛重试成功: \(pending.projectName) \(pending.code)"
            pendingRetryTimer?.invalidate()
            pendingRetryTimer = nil
            scheduleRevert(minutes: minutes)
        } catch {
            lastUpdatePath = "pending→重试失败"
        }
    }

    /// 回到前台时处理暂存的验证码（后台没有活动可更新时）
    func processPending() {
        pendingRetryTimer?.invalidate()
        pendingRetryTimer = nil
        refreshCounters()

        guard let pending = pendingSMS else {
            ensureStandby()
            return
        }
        pendingSMS = nil
        pendingCount = 0

        let minutes = max(1, pending.rule.autoEndMinutes)
        let content = ActivityContent(
            state: CodeActivityAttributes.ContentState(
                projectName: pending.projectName, code: pending.code, sender: pending.sender,
                deviceName: pending.deviceName, receivedTime: pending.timestamp, standby: false
            ),
            staleDate: Date().addingTimeInterval(TimeInterval(minutes * 60 + 120)),
            relevanceScore: Date().timeIntervalSince1970
        )

        Task { @MainActor in
            // 先结束旧活动并等它落地，再建新的（否则新旧活动抢灵动岛）
            for a in Activity<CodeActivityAttributes>.activities where a.activityState == .active {
                await a.end(dismissalPolicy: .immediate)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            self.createActivity(content: content, ruleId: pending.rule.id, path: "pending→前台补显示")
            self.lastDebugLog = "[\(self.timeStr())] 补显示: \(pending.projectName) \(pending.code)"
            self.scheduleRevert(minutes: minutes)
        }
    }

    /// 回到前台统一调用：有 pending 先补显示，否则维护待命活动
    func onForeground() {
        if pendingSMS != nil {
            processPending()
        } else if showingCode {
            refreshCounters()
        } else {
            ensureStandby()
        }
    }

    // MARK: - 超时退回待命

    /// N 分钟后把验证码换成待命态（不开待命则直接结束）
    private func scheduleRevert(minutes: Int) {
        resetTimer?.invalidate()
        resetTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
            Task { await self?.revertToStandby() }
        }
    }

    private func revertToStandby() async {
        guard let activity = Activity<CodeActivityAttributes>.activities.first(where: { $0.activityState == .active }) else {
            return
        }
        if standbyEnabled {
            let content = ActivityContent(
                state: CodeActivityAttributes.ContentState.standby(deviceName: deviceDisplayName),
                staleDate: Date().addingTimeInterval(7 * 3600),
                relevanceScore: 1
            )
            await activity.update(content)
            lastDebugLog = "[\(timeStr())] 验证码已过期，灵动岛退回待命"
        } else {
            await activity.end(dismissalPolicy: .default)
            lastDebugLog = "[\(timeStr())] 验证码活动已结束"
        }
        refreshCounters()
    }

    // MARK: - 清理

    func endAll() {
        resetTimer?.invalidate()
        resetTimer = nil
        pendingRetryTimer?.invalidate()
        pendingRetryTimer = nil
        pendingSMS = nil
        pendingCount = 0
        for activity in Activity<CodeActivityAttributes>.activities {
            Task { await activity.end(dismissalPolicy: .immediate) }
        }
        refreshCounters()
    }

    func cleanupStale() {
        pendingSMS = nil
        pendingCount = 0
        pendingRetryTimer?.invalidate()
        pendingRetryTimer = nil
        for activity in Activity<CodeActivityAttributes>.activities {
            Task { await activity.end(dismissalPolicy: .immediate) }
        }
        refreshCounters()
    }

    /// 彻底重置：结束所有活动后重新挂一个待命活动
    func resetAndRearm() {
        cleanupStale()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self.ensureStandby(force: true)
        }
    }

    private func timeStr() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
