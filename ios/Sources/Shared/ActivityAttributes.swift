import ActivityKit
import Foundation

// MARK: - 灵动岛 / Live Activity 共享属性

/// 验证码灵动岛的活动属性
/// App 与 Widget Extension 共享此类型（各自编译一份），无需 App Group
struct CodeActivityAttributes: ActivityAttributes {
    /// 动态内容（可随时间更新）
    public struct ContentState: Codable, Hashable {
        /// 项目名，如「抖音」（从短信内容【】中提取）
        var projectName: String
        /// 验证码，如「2617」
        var code: String
        /// 发送方号码或名称
        var sender: String
        /// 设备名
        var deviceName: String
        /// 收到时间
        var receivedTime: Date
        /// 待命态：没有验证码，只在岛上挂一个极简的守护胶囊。
        /// 后台收到验证码时只 update 不用 request，所以灵动岛一定能弹出来。
        var standby: Bool

        init(projectName: String, code: String, sender: String, deviceName: String,
             receivedTime: Date, standby: Bool = false) {
            self.projectName = projectName
            self.code = code
            self.sender = sender
            self.deviceName = deviceName
            self.receivedTime = receivedTime
            self.standby = standby
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
            code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
            sender = try c.decodeIfPresent(String.self, forKey: .sender) ?? ""
            deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
            receivedTime = try c.decodeIfPresent(Date.self, forKey: .receivedTime) ?? Date()
            standby = try c.decodeIfPresent(Bool.self, forKey: .standby) ?? false
        }

        /// 待命态内容
        static func standby(deviceName: String) -> ContentState {
            ContentState(projectName: "短信守护", code: "", sender: "", deviceName: deviceName,
                         receivedTime: Date(), standby: true)
        }
    }

    /// 规则 ID，用于标识本次活动由哪条订阅规则触发（待命态为 "standby"）
    var ruleId: String
}
