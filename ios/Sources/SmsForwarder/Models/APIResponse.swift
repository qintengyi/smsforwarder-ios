import Foundation

// MARK: - 通用响应

/// 后端统一响应结构
/// - code: 200 表示成功
/// - msg: 提示信息
/// - data: 业务数据（泛型）
struct APIResponse<T: Decodable>: Decodable {
    let code: Int
    let msg: String?
    let data: T?

    var isSuccess: Bool { code == 200 }
}

// MARK: - 设备配置

/// config/query 返回的设备配置信息
/// 字段采用可选声明，后端可能不返回全部字段
struct DeviceConfig: Codable {
    var deviceModel: String? = nil
    var androidVersion: String? = nil
    var appVersion: String? = nil
    var sim1State: String? = nil
    var sim2State: String? = nil
    var heartbeatInterval: Int? = nil
    var batteryLevel: Int? = nil
    var batteryStatus: String? = nil
    var locationAddress: String? = nil
    var locationTime: Int64? = nil
    var latitude: Double? = nil
    var longitude: Double? = nil
    var forwardRules: [String]? = nil
    var webhookUrl: String? = nil
    var pushToken: String? = nil
    var serverIp: String? = nil
    var serverPort: Int? = nil
    var uptime: Int64? = nil
    var createTime: Int64? = nil

    enum CodingKeys: String, CodingKey {
        case deviceModel = "device_model"
        case androidVersion = "android_version"
        case appVersion = "app_version"
        case sim1State = "sim1_state"
        case sim2State = "sim2_state"
        case heartbeatInterval = "heartbeat_interval"
        case batteryLevel = "battery_level"
        case batteryStatus = "battery_status"
        case locationAddress = "location_address"
        case locationTime = "location_time"
        case latitude
        case longitude
        case forwardRules = "forward_rules"
        case webhookUrl = "webhook_url"
        case pushToken = "push_token"
        case serverIp = "server_ip"
        case serverPort = "server_port"
        case uptime
        case createTime = "create_time"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceModel = try? c.decodeIfPresent(String.self, forKey: .deviceModel)
        androidVersion = try? c.decodeIfPresent(String.self, forKey: .androidVersion)
        appVersion = try? c.decodeIfPresent(String.self, forKey: .appVersion)
        sim1State = try? c.decodeIfPresent(String.self, forKey: .sim1State)
        sim2State = try? c.decodeIfPresent(String.self, forKey: .sim2State)
        heartbeatInterval = c.decodeFlexibleInt(forKey: .heartbeatInterval)
        batteryLevel = c.decodeFlexibleInt(forKey: .batteryLevel)
        batteryStatus = try? c.decodeIfPresent(String.self, forKey: .batteryStatus)
        locationAddress = try? c.decodeIfPresent(String.self, forKey: .locationAddress)
        locationTime = c.decodeFlexibleInt64(forKey: .locationTime)
        latitude = c.decodeFlexibleDouble(forKey: .latitude)
        longitude = c.decodeFlexibleDouble(forKey: .longitude)
        // forwardRules 可能是字符串数组，也可能是其他类型，用 try? 安全解码
        forwardRules = try? c.decodeIfPresent([String].self, forKey: .forwardRules)
        webhookUrl = try? c.decodeIfPresent(String.self, forKey: .webhookUrl)
        pushToken = try? c.decodeIfPresent(String.self, forKey: .pushToken)
        serverIp = try? c.decodeIfPresent(String.self, forKey: .serverIp)
        serverPort = c.decodeFlexibleInt(forKey: .serverPort)
        uptime = c.decodeFlexibleInt64(forKey: .uptime)
        createTime = c.decodeFlexibleInt64(forKey: .createTime)
    }
}

// MARK: - 短信记录

/// sms/query 返回的单条短信记录
struct SmsRecord: Codable, Identifiable {
    let name: String?
    let number: String?
    let content: String?
    /// 毫秒时间戳，兼容数字或字符串
    let date: Int64?
    /// 0=SIM1, 1=SIM2
    let sim_id: Int?
    /// 数据来源；iPhone 快捷指令上报的短信为 "ios-shortcut"
    let source: String?

    // MARK: 上报时的设备上下文（快捷指令带了才有的，其它设备为 nil）
    /// 电量百分比 0-100
    let battery: Int?
    let charging: Bool?
    let latitude: Double?
    let longitude: Double?
    /// 中文地址（快捷指令「获取位置」的名称）
    let address: String?
    /// cellular / wifi / offline
    let network: String?
    let carrier: String?
    let wifi_ssid: String?
    let cell_bars: Int?
    let model: String?
    let os_version: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        number = try? c.decodeIfPresent(String.self, forKey: .number)
        content = try? c.decodeIfPresent(String.self, forKey: .content)
        date = c.decodeFlexibleInt64(forKey: .date)
        sim_id = c.decodeFlexibleInt(forKey: .sim_id)
        source = try? c.decodeIfPresent(String.self, forKey: .source)

        battery = c.decodeFlexibleInt(forKey: .battery)
        charging = try? c.decodeIfPresent(Bool.self, forKey: .charging)
        latitude = c.decodeFlexibleDouble(forKey: .latitude)
        longitude = c.decodeFlexibleDouble(forKey: .longitude)
        address = try? c.decodeIfPresent(String.self, forKey: .address)
        network = try? c.decodeIfPresent(String.self, forKey: .network)
        carrier = try? c.decodeIfPresent(String.self, forKey: .carrier)
        wifi_ssid = try? c.decodeIfPresent(String.self, forKey: .wifi_ssid)
        cell_bars = c.decodeFlexibleInt(forKey: .cell_bars)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        os_version = try? c.decodeIfPresent(String.self, forKey: .os_version)
    }

    /// 是否有可展示的位置信息
    var hasLocation: Bool {
        (address?.isEmpty == false) || (latitude != nil && longitude != nil)
    }

    /// 位置一行文案：优先中文地址，没有就退化成经纬度
    var locationText: String? {
        if let addr = address?.trimmingCharacters(in: .whitespacesAndNewlines), !addr.isEmpty {
            // 快捷指令的「位置名称」是多行文本（地名 / 国家 / 省 / 市 / 街道），压成一行更好看
            let parts = addr
                .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "中国" }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        if let lat = latitude, let lng = longitude {
            return String(format: "%.5f, %.5f", lat, lng)
        }
        return nil
    }

    /// 网络一句话：wifi / 蜂窝 + 运营商
    var networkText: String? {
        var parts: [String] = []
        switch (network ?? "").lowercased() {
        case "wifi", "wi-fi": parts.append("Wi-Fi")
        case "cellular", "cell": parts.append("蜂窝网络")
        case "offline", "none": parts.append("离线")
        default: break
        }
        if let carrier, !carrier.isEmpty { parts.append(carrier) }
        if let ssid = wifi_ssid, !ssid.isEmpty { parts.append(ssid) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var id: String {
        "\(number ?? "")_\(date ?? 0)_\(content?.prefix(16) ?? "")"
    }

    /// 是否 iPhone「快捷指令」上报的短信（没有卡槽信息，发件人即号码）
    var isShortcutSMS: Bool { source == "ios-shortcut" }
}

// MARK: - 通话记录

/// call/query 返回的单条通话记录
struct CallRecord: Codable, Identifiable {
    let name: String?
    let number: String?
    /// 毫秒时间戳，兼容数字或字符串
    let dateLong: Int64?
    /// 时长（秒）
    let duration: Int?
    /// 1=呼入 2=呼出 3=未接
    let type: Int?
    /// 0=SIM1, 1=SIM2
    let sim_id: Int?

    enum CodingKeys: String, CodingKey {
        case name, number, dateLong, duration, type, sim_id
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        number = try? c.decodeIfPresent(String.self, forKey: .number)
        dateLong = c.decodeFlexibleInt64(forKey: .dateLong)
        duration = c.decodeFlexibleInt(forKey: .duration)
        type = c.decodeFlexibleInt(forKey: .type)
        sim_id = c.decodeFlexibleInt(forKey: .sim_id)
    }

    var id: String {
        "\(number ?? "")_\(dateLong ?? 0)_\(duration ?? 0)"
    }
}

// MARK: - 联系人

/// contact/query 返回的单个联系人
struct Contact: Codable, Identifiable {
    let name: String?
    let phone_number: String?

    var id: String {
        "\(phone_number ?? "")_\(name ?? "")"
    }
}
