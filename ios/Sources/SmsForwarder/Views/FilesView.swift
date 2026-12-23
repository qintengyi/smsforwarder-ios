import SwiftUI
import PhotosUI
import UIKit

// MARK: - 设备接口统一调用

/// 面板 `/api/device/:id/proxy/*` 的薄封装：统一判断 code，失败抛错。
enum DeviceCall {
    static func data(path: String,
                     body: [String: Any] = [:],
                     timeout: TimeInterval = 40) async throws -> Any? {
        let res = try await SmsForwarderAPI.shared.proxyRaw(path: path, body: body, timeout: timeout)
        let code = (res["code"] as? NSNumber)?.intValue ?? 200
        let msg = (res["msg"] as? String) ?? ""
        if code != 200 {
            throw NSError(domain: "device", code: code, userInfo: [
                NSLocalizedDescriptionKey: msg.isEmpty ? "设备返回错误 \(code)" : msg
            ])
        }
        return res["data"]
    }
}

// MARK: - 文件条目

struct DeviceFileEntry: Identifiable, Hashable {
    let name: String
    let path: String
    let isDir: Bool
    let size: Int64
    let sizeText: String
    let mtime: Int64

    var id: String { path }

    var icon: String {
        if isDir { return "folder.fill" }
        let lower = name.lowercased()
        if lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
            || lower.hasSuffix(".webp") || lower.hasSuffix(".gif") { return "photo.fill" }
        if lower.hasSuffix(".apk") { return "shippingbox.fill" }
        if lower.hasSuffix(".log") || lower.hasSuffix(".txt") || lower.hasSuffix(".json") { return "doc.text.fill" }
        return "doc.fill"
    }

    static func parse(_ raw: [String: Any]) -> DeviceFileEntry? {
        guard let name = raw["name"] as? String, let path = raw["path"] as? String else { return nil }
        return DeviceFileEntry(
            name: name,
            path: path,
            isDir: (raw["dir"] as? Bool) ?? false,
            size: ((raw["size"] as? NSNumber)?.int64Value) ?? 0,
            sizeText: (raw["size_h"] as? String) ?? "",
            mtime: ((raw["mtime"] as? NSNumber)?.int64Value) ?? 0
        )
    }
}

// MARK: - 文件管理

/// 远端（安卓被控机）文件浏览 / 上传 / 下载。
/// 走的接口：`/file/list`、`/file/upload`、`/file/download`。
struct FilesView: View {
    @Environment(AppStateManager.self) private var appState

    @State private var path: String = "/sdcard/DCIM/SMSF"
    @State private var parent: String = ""
    @State private var entries: [DeviceFileEntry] = []
    @State private var pathField: String = "/sdcard/DCIM/SMSF"

    @State private var busy = false
    @State private var errorText: String?
    @State private var statusText: String?

    @State private var pickerItem: PhotosPickerItem?
    @State private var shareURL: URL?

    private let quickPaths = ["/sdcard", "/sdcard/DCIM/SMSF", "/sdcard/Download", "/data/local/tmp"]

    var body: some View {
        NavigationStack {
            List {
                headerSection
                if let errorText {
                    Section {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                    }
                }
                if let statusText {
                    Section {
                        Label(statusText, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.success)
                    }
                }
                if let shareURL {
                    Section("下载完成") {
                        ShareLink(item: shareURL) {
                            Label("分享 / 存到「文件」", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                entriesSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AuroraBackground())
            .tint(Theme.accent)
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await load(path) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(busy)
                }
            }
            .task { await load(path) }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task { await upload(item) }
            }
        }
    }

    // MARK: 顶部：路径 + 快捷入口 + 上传

    private var headerSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(Theme.accent)
                TextField("设备路径，如 /sdcard/DCIM", text: $pathField)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.footnote, design: .monospaced))
                    .onSubmit { Task { await load(pathField) } }
                Button("打开") { Task { await load(pathField) } }
                    .buttonStyle(.borderless)
                    .font(.footnote.weight(.semibold))
                    .disabled(busy)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(quickPaths, id: \.self) { p in
                        Button {
                            pathField = p
                            Task { await load(p) }
                        } label: {
                            Text(p)
                                .font(.system(.caption2, design: .monospaced))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Theme.accent.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }

            PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                Label("上传图片到当前目录", systemImage: "square.and.arrow.up.on.square")
                    .font(.footnote.weight(.semibold))
            }
            .disabled(busy)
        } header: {
            Text("位置")
        } footer: {
            Text("上传的图片会落在这个目录里，并自动进相册（方便被控机的 App 自己选到）。")
        }
    }

    // MARK: 列表

    private var entriesSection: some View {
        Section {
            if busy && entries.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取目录…").font(.caption).foregroundStyle(.secondary)
                }
            } else if entries.isEmpty {
                Text("这个目录是空的，或者路径不对。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(entries) { entry in
                    Button {
                        if entry.isDir {
                            pathField = entry.path
                            Task { await load(entry.path) }
                        } else {
                            Task { await download(entry) }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.icon)
                                .foregroundStyle(entry.isDir ? Theme.accent : .secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if !entry.isDir {
                                    Text(entry.sizeText.isEmpty ? "\(entry.size) B" : entry.sizeText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if entry.isDir {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            } else {
                                Image(systemName: "arrow.down.circle")
                                    .font(.callout)
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if !entry.isDir {
                            Button {
                                Task { await download(entry) }
                            } label: {
                                Label("下载", systemImage: "arrow.down")
                            }
                            .tint(Theme.accent)
                        }
                    }
                }
            }

            if !parent.isEmpty {
                Button {
                    pathField = parent
                    Task { await load(parent) }
                } label: {
                    Label("返回上级 \(parent)", systemImage: "arrow.up.left")
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
        } header: {
            Text(path)
                .font(.system(.caption2, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: 动作

    private func load(_ target: String) async {
        let p = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            let out = try await DeviceCall.data(path: "/file/list", body: ["path": p], timeout: 30)
            guard let d = out as? [String: Any] else {
                errorText = "目录返回为空"
                return
            }
            path = (d["path"] as? String) ?? p
            pathField = path
            parent = (d["parent"] as? String) ?? ""
            let rawEntries = (d["entries"] as? [[String: Any]]) ?? []
            entries = rawEntries.compactMap { DeviceFileEntry.parse($0) }
                .sorted { a, b in
                    if a.isDir != b.isDir { return a.isDir }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
        } catch {
            entries = []
            errorText = error.localizedDescription
        }
    }

    private func upload(_ item: PhotosPickerItem) async {
        busy = true
        errorText = nil
        statusText = nil
        shareURL = nil
        defer {
            busy = false
            pickerItem = nil
        }
        do {
            guard let raw = try await item.loadTransferable(type: Data.self) else {
                errorText = "读取照片失败"
                return
            }
            let jpeg = Self.compressedJPEG(raw)
            let name = "ios_\(Int(Date().timeIntervalSince1970)).jpg"
            let out = try await DeviceCall.data(path: "/file/upload", body: [
                "path": path,
                "name": name,
                "data": jpeg.base64EncodedString(),
                "make_dirs": true,
                "overwrite": true,
                "media_scan": true
            ], timeout: 120)
            guard let d = out as? [String: Any] else {
                errorText = "上传返回为空"
                return
            }
            let saved = (d["path"] as? String) ?? name
            let sizeH = (d["size_h"] as? String) ?? "\(jpeg.count) B"
            statusText = "已上传 \(sizeH)：\(saved)"
            await load(path)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func download(_ entry: DeviceFileEntry) async {
        busy = true
        errorText = nil
        statusText = nil
        shareURL = nil
        defer { busy = false }
        do {
            let out = try await DeviceCall.data(path: "/file/download", body: ["path": entry.path], timeout: 120)
            guard let d = out as? [String: Any],
                  let b64 = d["base64"] as? String,
                  let raw = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
                errorText = "下载失败：设备没返回内容（文件可能太大）"
                return
            }
            if let img = UIImage(data: raw) {
                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                statusText = "已保存到相册：\(entry.name)（\(raw.count / 1024) KB）"
            } else {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
                try raw.write(to: url)
                shareURL = url
                statusText = "已下载 \(raw.count / 1024) KB，可分享或存到「文件」"
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// 压到最长边 1600、JPEG 0.82，既清楚又不至于把 12MB 的请求体撑爆。
    static func compressedJPEG(_ raw: Data) -> Data {
        guard let img = UIImage(data: raw) else { return raw }
        let maxSide: CGFloat = 1600
        let w = img.size.width
        let h = img.size.height
        let scale = min(1, maxSide / max(w, h))
        if scale >= 1, let jpeg = img.jpegData(compressionQuality: 0.82) { return jpeg }
        let target = CGSize(width: w * scale, height: h * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: target)) }
        return resized.jpegData(compressionQuality: 0.82) ?? raw
    }
}

#Preview {
    FilesView()
        .environment(AppStateManager())
}
