import Foundation


/// `/screen/capture` 返回的一帧画面（PNG，base64 data URL）
struct ScreenShotResult: Decodable {
    let width: Int?
    let height: Int?
    let bytes: Int?
    let ts: Int64?
    let format: String?
    let image: String?

    /// 去掉 `data:image/png;base64,` 前缀后的纯 base64
    var base64: String? {
        guard let image else { return nil }
        if let comma = image.firstIndex(of: ",") {
            return String(image[image.index(after: comma)...])
        }
        return image
    }

    /// 解出图片数据，供 Image 展示 / 保存到相册
    var pngData: Data? {
        guard let base64 else { return nil }
        return Data(base64Encoded: base64)
    }
}
