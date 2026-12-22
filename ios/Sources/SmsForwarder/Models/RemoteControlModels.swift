import Foundation

/// `/app/foreground` 返回的当前前台应用（模块 1.4.9+）。
///
/// `label` 是桌面图标下的显示名，需要模块内置 helper 走 PackageManager 取；
/// helper 不可用时只有包名，此时 `labelSource == "package"`。
struct ForegroundAppInfo: Decodable {
    let package: String?
    let activity: String?
    let label: String?
    let labelSource: String?
    let costMS: Int64?
    let ts: Int64?

    enum CodingKeys: String, CodingKey {
        case package, activity, label, ts
        case labelSource = "label_source"
        case costMS = "cost_ms"
    }

    /// 展示用名字：优先应用名，其次包名
    var displayName: String {
        if let label, !label.isEmpty { return label }
        if let package, !package.isEmpty { return package }
        return "未知应用"
    }

    var hasLabel: Bool {
        guard let label else { return false }
        return !label.isEmpty
    }
}

/// `/input/tap`、`/input/swipe`、`/input/key` 的返回：设备侧实际注入的参数与耗时。
struct InputActionResult: Decodable {
    let kind: String?
    let x: Int?
    let y: Int?
    let toX: Int?
    let toY: Int?
    let key: String?
    let durationMS: Int?
    let costMS: Int64?

    enum CodingKeys: String, CodingKey {
        case kind, x, y, key
        case toX = "to_x"
        case toY = "to_y"
        case durationMS = "duration_ms"
        case costMS = "cost_ms"
    }
}

/// 面板 `/devices/:id/unlock` 返回的解锁设置状态（密码本体永远不下发）。
struct UnlockStatus: Decodable {
    let hasPin: Bool
    let pinLen: Int?
    let mode: String?
    let supported: Bool?
    /// 新增：授权门是「与」的关系，可能两道都要过。
    /// 服务端直接给布尔值，客户端不用再解析字符串（老服务端没有这两个字段时退回解析 mode）。
    let requireFace: Bool?
    let requireQQ: Bool?

    enum CodingKeys: String, CodingKey {
        case hasPin = "has_pin"
        case pinLen = "pin_len"
        case mode, supported
        case requireFace = "require_face"
        case requireQQ = "require_qq"
    }

    var needFace: Bool { requireFace ?? (mode ?? "").contains("faceid") }
    var needQQ: Bool { requireQQ ?? (mode ?? "").contains("qq") }
}

/// `/unlock` 执行结果：设备侧注入完成后复查的锁屏状态。
struct UnlockResult: Decodable {
    let unlocked: Bool?
    let locked: Bool?
    let screenOn: Bool?
    let pinLen: Int?
    let costMS: Int64?

    enum CodingKeys: String, CodingKey {
        case unlocked, locked
        case screenOn = "screen_on"
        case pinLen = "pin_len"
        case costMS = "cost_ms"
    }
}
