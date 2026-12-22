import Foundation
import Combine

/// 客户端版本检查
///
/// 面板 `/api/ios/latest` 由发布脚本登记（push 后自动跑），App 只负责比对版本号，
/// 免得每次改完都要自己去翻构建产物、找最新 IPA。
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct Latest {
        let version: String
        let build: Int
        let notes: String
        let url: String
        let hasUpdate: Bool
    }

    @Published var checking = false
    @Published var latest: Latest?
    @Published var message: String?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
    }

    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    var currentVersionText: String { "\(currentVersion)(\(currentBuild))" }

    /// 启动时静默查一次（失败不打扰），点按钮时 force=true 会给出提示
    func check(force: Bool = false) async {
        guard !checking else { return }
        if !force, latest != nil { return }
        checking = true
        defer { checking = false }
        do {
            let body = try await SmsForwarderAPI.shared.fetchIOSLatest()
            guard let data = body["data"] as? [String: Any] else {
                if force { message = "面板还没有登记过 iOS 包" }
                return
            }
            let ver = (data["version"] as? String) ?? ""
            let build = (data["build"] as? NSNumber)?.intValue ?? 0
            let newer = build > currentBuild || (build == currentBuild && ver.compare(currentVersion, options: .numeric) == .orderedDescending)
            latest = Latest(
                version: ver, build: build,
                notes: (data["notes"] as? String) ?? "",
                url: (data["url"] as? String) ?? "",
                hasUpdate: newer
            )
            if force {
                message = newer ? "有新版本，可到面板安装页下载：\(latest?.url ?? "")" : "已经是最新版本"
            }
        } catch {
            if force { message = "检查失败：\(error.localizedDescription)" }
        }
    }
}
