import SwiftUI
import UIKit

/// 屏幕截图：抓一帧安卓设备当前画面（模块 /screen/capture）。
///
/// 息屏时 daemon 会先唤醒再抓一帧，所以第一次点可能多等一两秒。
/// 面板侧走通用代理，iOS 不需要知道设备的 IP。
struct ScreenCaptureView: View {
    @Environment(\.dismiss) private var dismiss

    private let api = SmsForwarderAPI.shared

    @State private var image: UIImage?
    @State private var loading = false
    @State private var errorText: String?
    @State private var meta = ""
    @State private var savedToast = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if loading {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在抓取画面…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 320)
                    } else if let errorText {
                        VStack(spacing: 14) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 34))
                                .foregroundStyle(.orange)
                            Text(errorText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                Task { await capture() }
                            } label: {
                                Label("再试一次", systemImage: "arrow.clockwise")
                                    .font(.footnote.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .frame(maxWidth: .infinity, minHeight: 280)
                        .padding(.horizontal, 24)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "rectangle.dashed.badge.record")
                                .font(.system(size: 40))
                                .foregroundStyle(.tertiary)
                            Text("点下面的按钮抓一帧当前屏幕")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 280)
                    }

                    HStack(spacing: 12) {
                        Button {
                            Task { await capture() }
                        } label: {
                            Label(loading ? "抓取中…" : (image == nil ? "抓取画面" : "重新抓取"),
                                  systemImage: "camera.viewfinder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(loading)

                        if image != nil {
                            Button {
                                saveToAlbum()
                            } label: {
                                Label("存到相册", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("屏幕截图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if savedToast {
                    Text("已保存到相册")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .task {
                if image == nil && !loading { await capture() }
            }
        }
    }

    private func capture() async {
        loading = true
        errorText = nil
        defer { loading = false }
        do {
            let shot = try await api.captureScreen()
            guard let data = shot.imageData, let img = UIImage(data: data) else {
                errorText = "画面数据解析失败：设备回传的不是有效图片"
                return
            }
            image = img
            let w = shot.width ?? Int(img.size.width)
            let h = shot.height ?? Int(img.size.height)
            let kb = max(1, (shot.bytes ?? data.count) / 1024)
            var bits = ["\(w)×\(h)"]
            if let sw = shot.srcWidth, let sh = shot.srcHeight, sw != w || sh != h {
                bits.append("原图 \(sw)×\(sh)")
            }
            bits.append("\(kb) KB")
            if let cost = shot.costMS { bits.append("设备耗时 \(cost) ms") }
            bits.append(shot.ts.map { DateUtil.format(timestamp: $0) } ?? "")
            meta = bits.filter { !$0.isEmpty }.joined(separator: " · ")
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func saveToAlbum() {
        guard let image else { return }
        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        withAnimation(.easeOut(duration: 0.18)) { savedToast = true }
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            withAnimation(.easeIn(duration: 0.2)) { savedToast = false }
        }
    }
}

#Preview {
    ScreenCaptureView()
}
