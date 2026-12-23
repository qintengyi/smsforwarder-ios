import SwiftUI
import PhotosUI
import UIKit

// MARK: - 文件与扫码

/// 远控场景下的「扫码」：不靠被控机的摄像头，直接把一张图喂给设备侧识别。
///
/// 三种用法：
/// 1. 只要内容：`/qr/decode`（传 base64 或设备上的 path）
/// 2. 存相册 + 识别：`/qr/scan`（顺便让被控机 App 自己的扫码页能选到这张图）
/// 3. 喂虚拟摄像头：`/file/upload` 写到 `/sdcard/Android/data/com.larus.nova/files/vcam.png`（LSPosed 模块 0.5，K40 专属）
struct ScanView: View {
    @Environment(AppStateManager.self) private var appState

    @State private var pickerItem: PhotosPickerItem?
    @State private var imageData: Data?
    @State private var preview: UIImage?

    @State private var busy = false
    @State private var errorText: String?
    @State private var statusText: String?
    @State private var resultText: String = ""
    @State private var qrCount: Int = 0

    @State private var pathInput: String = "/sdcard/DCIM/SMSF/login.png"
    @State private var linkInput: String = ""

    var body: some View {
        NavigationStack {
            List {
                pickSection
                actionSection
                resultSection
                pathSection
                linkSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AuroraBackground())
            .tint(Theme.accent)
            .navigationTitle("扫码")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task { await loadImage(item) }
            }
        }
    }

    // MARK: 选图

    private var pickSection: some View {
        Section {
            PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                Label(imageData == nil ? "从相册选一张图（二维码截图）" : "换一张图",
                      systemImage: "photo.on.rectangle.angled")
                    .font(.footnote.weight(.semibold))
            }
            .disabled(busy)

            if let preview {
                Image(uiImage: preview)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .frame(maxWidth: .infinity)
            }

            if let statusText {
                Label(statusText, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.success)
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
            }
        } header: {
            Text("图片")
        } footer: {
            Text("识别在手机端完成，图不会上传到第三方；最大边会压到 1600 再传，够识别又不撑爆请求体。")
        }
    }

    // MARK: 三个动作

    private var actionSection: some View {
        Section {
            Button {
                Task { await decodeSelected(alsoSaveToAlbum: false) }
            } label: {
                actionRow(icon: "qrcode.viewfinder", title: "只识别内容",
                          subtitle: "调 /qr/decode，不写手机存储")
            }
            .disabled(busy || imageData == nil)

            Button {
                Task { await decodeSelected(alsoSaveToAlbum: true) }
            } label: {
                actionRow(icon: "square.and.arrow.down.on.square", title: "存进相册并识别",
                          subtitle: "调 /qr/scan，被控机自己的扫码页也能选到")
            }
            .disabled(busy || imageData == nil)

            Button {
                Task { await feedVirtualCamera() }
            } label: {
                actionRow(icon: "camera.metering.center.weighted", title: "喂给虚拟摄像头",
                          subtitle: "写到豆包私有目录 vcam.png（LSPosed 0.5，K40 专属）")
            }
            .disabled(busy || imageData == nil)

            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在让手机处理…").font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("动作")
        }
    }

    private func actionRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(Theme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    // MARK: 结果

    private var resultSection: some View {
        Section {
            if resultText.isEmpty {
                Text("识别结果会显示在这里。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(resultText)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if qrCount > 1 {
                    Text("一共识别到 \(qrCount) 个码，上面是第一个的内容。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 16) {
                    Button {
                        UIPasteboard.general.string = resultText
                        statusText = "已复制识别内容"
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)

                    if resultText.lowercased().hasPrefix("http") {
                        Button {
                            linkInput = resultText
                            Task { await openOnDevice(resultText) }
                        } label: {
                            Label("在手机上打开", systemImage: "arrow.up.right.square")
                                .font(.footnote)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Text("识别结果")
        }
    }

    // MARK: 按路径识别

    private var pathSection: some View {
        Section {
            TextField("/sdcard/DCIM/SMSF/login.png", text: $pathInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.footnote, design: .monospaced))
            Button {
                Task { await decodePath() }
            } label: {
                Label("识别这个路径上的图", systemImage: "doc.viewfinder")
                    .font(.footnote.weight(.semibold))
            }
            .disabled(busy || pathInput.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("按路径识别")
        } footer: {
            Text("图已经在手机里（比如 MUSE 刚上传的）时走这条，省一次传输。")
        }
    }

    // MARK: 打开链接

    private var linkSection: some View {
        Section {
            TextField("https://…", text: $linkInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(.footnote, design: .monospaced))
            Button {
                Task { await openOnDevice(linkInput) }
            } label: {
                Label("在被控机上打开这个链接", systemImage: "arrow.up.right.square")
                    .font(.footnote.weight(.semibold))
            }
            .disabled(busy || linkInput.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("打开链接")
        } footer: {
            Text("只允许 http/https。可以做「解出登录链接 → 直接在被控机上打开」这一串。")
        }
    }

    // MARK: 动作实现

    private func loadImage(_ item: PhotosPickerItem) async {
        busy = true
        errorText = nil
        statusText = nil
        defer { busy = false }
        do {
            guard let raw = try await item.loadTransferable(type: Data.self) else {
                errorText = "读取照片失败"
                return
            }
            let jpeg = FilesView.compressedJPEG(raw)
            imageData = jpeg
            preview = UIImage(data: jpeg)
            resultText = ""
            qrCount = 0
            statusText = "已选图 \(jpeg.count / 1024) KB"
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func decodeSelected(alsoSaveToAlbum: Bool) async {
        guard let imageData else { return }
        busy = true
        errorText = nil
        statusText = nil
        defer { busy = false }
        do {
            let b64 = imageData.base64EncodedString()
            if alsoSaveToAlbum {
                let out = try await DeviceCall.data(path: "/qr/scan", body: [
                    "data": b64,
                    "dir": "/sdcard/DCIM/SMSF",
                    "name": "ios_qr_\(Int(Date().timeIntervalSince1970)).png"
                ], timeout: 120)
                apply(out, fallbackStatus: "已存相册并识别")
            } else {
                let out = try await DeviceCall.data(path: "/qr/decode", body: ["data": b64], timeout: 120)
                apply(out, fallbackStatus: "识别完成（未写入手机存储）")
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func decodePath() async {
        let p = pathInput.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty else { return }
        busy = true
        errorText = nil
        statusText = nil
        defer { busy = false }
        do {
            let out = try await DeviceCall.data(path: "/qr/decode", body: ["path": p], timeout: 120)
            apply(out, fallbackStatus: "识别完成")
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func feedVirtualCamera() async {
        guard let imageData else { return }
        busy = true
        errorText = nil
        statusText = nil
        defer { busy = false }
        do {
            let out = try await DeviceCall.data(path: "/file/upload", body: [
                "path": "/sdcard/Android/data/com.larus.nova/files",
                "name": "vcam.png",
                "data": imageData.base64EncodedString(),
                "make_dirs": true,
                "overwrite": true,
                "media_scan": false
            ], timeout: 120)
            let size = ((out as? [String: Any])?["size_h"] as? String) ?? "\(imageData.count) B"
            statusText = "已写入 /sdcard/Android/data/com.larus.nova/files/vcam.png（\(size)）。打开豆包扫码页即可，模块会持续喂这一帧。"
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func openOnDevice(_ url: String) async {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        busy = true
        errorText = nil
        statusText = nil
        defer { busy = false }
        do {
            _ = try await DeviceCall.data(path: "/url/open", body: ["url": u], timeout: 40)
            statusText = "已让被控机打开：\(u)"
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func apply(_ out: Any?, fallbackStatus: String) {
        guard let d = out as? [String: Any] else {
            statusText = fallbackStatus
            return
        }
        let qr = d["qr"] as? [String: Any]
        let text = (qr?["text"] as? String) ?? ""
        let count = ((qr?["count"] as? NSNumber)?.intValue) ?? 0
        qrCount = count
        resultText = text
        if text.isEmpty {
            let tries = (qr?["tries"] as? [Any])?.count ?? 0
            let fallback = tries > 0
                ? "没识别到二维码（试了 \(tries) 轮），换一张更清晰、无遮挡的图"
                : "没识别到二维码，换一张更清晰、无遮挡的图"
            errorText = (d["hint"] as? String) ?? fallback
        } else {
            var bits = [fallbackStatus]
            if let pass = qr?["pass"] as? String { bits.append("命中 \(pass)") }
            if let cost = (qr?["cost_ms"] as? NSNumber)?.intValue, cost > 0 { bits.append("\(cost) ms") }
            if let saved = d["saved"] as? Bool { bits.append(saved ? "已存相册" : "没存进相册") }
            statusText = bits.joined(separator: " · ")
        }
    }
}

#Preview {
    ScanView()
        .environment(AppStateManager())
}
