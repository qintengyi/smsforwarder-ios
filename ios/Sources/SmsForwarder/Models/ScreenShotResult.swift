import Foundation


/// `/screen/capture` 返回的一帧画面。
///
/// 模块 1.4.8 起返回压缩过的 JPEG（默认 720 宽、质量 75），老版本模块返回 PNG；
/// 两种都是 base64 data URL，这里统一处理。
struct ScreenShotResult: Decodable {
    let width: Int?
    let height: Int?
    let srcWidth: Int?
    let srcHeight: Int?
    let bytes: Int?
    let ts: Int64?
    let format: String?
    let costMS: Int64?
    let image: String?

    enum CodingKeys: String, CodingKey {
        case width, height, bytes, ts, format, image
        case srcWidth = "src_width"
        case srcHeight = "src_height"
        case costMS = "cost_ms"
    }

    init(width: Int?, height: Int?, srcWidth: Int?, srcHeight: Int?, bytes: Int?,
         ts: Int64?, format: String?, costMS: Int64?, image: String?) {
        self.width = width
        self.height = height
        self.srcWidth = srcWidth
        self.srcHeight = srcHeight
        self.bytes = bytes
        self.ts = ts
        self.format = format
        self.costMS = costMS
        self.image = image
    }

    /// 从裸 base64 / data URL 生成结果（设备只回一个字符串时用）
    init(imagePayload: String) {
        self.init(width: nil, height: nil, srcWidth: nil, srcHeight: nil, bytes: nil,
                  ts: nil, format: nil, costMS: nil, image: imagePayload)
    }

    /// 去掉 `data:image/...;base64,` 前缀后的纯 base64
    var base64: String? {
        guard let image else { return nil }
        if let comma = image.firstIndex(of: ",") {
            return String(image[image.index(after: comma)...])
        }
        return image
    }

    /// 解出图片数据（JPEG / PNG 都能被 UIImage 识别），供展示 / 存相册
    var imageData: Data? {
        guard let base64 else { return nil }
        return Data(base64Encoded: base64)
    }

    /// 兼容旧命名
    var pngData: Data? { imageData }
}
