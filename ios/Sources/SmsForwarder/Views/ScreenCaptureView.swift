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
            ZStack {
                AuroraBackground()

                ScrollView {
                    VStack(spacing: 14) {
                        stage
                            .frame(maxWidth: .infinity)
                            .glassCard(radius: 20, padding: 10)

                        if image != nil, !meta.isEmpty {
                            Text(meta)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 4)
                        }

                        actionRow
                            .padding(.top, 2)
                    }
                    .padding(Theme.pagePadding)
                }
            }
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
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.6))
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .task {
                if image == nil && !loading { await capture() }
            }
        }
    }

    // MARK: 画面区

    @ViewBuilder
    private var stage: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                )
        } else if loading {
            VStack(spacing: 12) {
                // 抓帧动效：极光圆弧旋转，比裸 ProgressView 更像「正在取景」
                ZStack {
                    Circle()
                        .stroke(Theme.indigo.opacity(0.15), lineWidth: 4)
                        .frame(width: 46, height: 46)
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(Theme.accentGradient, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: 46, height: 46)
                        .rotationEffect(.degrees(loading ? 360 : 0))
                        .animation(.linear(duration: 1.0).repeatForever(autoreverses: false), value: loading)
                }
                Text("正在抓取画面…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("息屏时设备要先唤醒，可能多等一两秒")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else if let errorText {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Theme.warning)
                    .frame(width: 56, height: 56)
                    .background(Theme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await capture() }
                } label: {
                    Label("再试一次", systemImage: "arrow.clockwise")
                }
                .buttonStyle(AuroraButtonStyle(fullWidth: false))
            }
            .frame(maxWidth: .infinity, minHeight: 300)
            .padding(.horizontal, 20)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(.tertiary)
                Text("点下面的按钮抓一帧当前屏幕")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 280)
        }
    }

    // MARK: 操作区

    private var actionRow: some View {
        HStack(spacing: 12) {
            Button {
                Task { await capture() }
            } label: {
                Label(loading ? "抓取中…" : (image == nil ? "抓取画面" : "重新抓取"),
                      systemImage: "camera.viewfinder")
            }
            .buttonStyle(AuroraButtonStyle())
            .disabled(loading)
            .opacity(loading ? 0.6 : 1)

            if image != nil {
                Button {
                    saveToAlbum()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 50, height: 48)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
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
