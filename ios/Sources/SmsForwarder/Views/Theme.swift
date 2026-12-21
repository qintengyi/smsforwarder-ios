import SwiftUI

// MARK: - 视觉预设「Aurora Glass / 极光玻璃」
//
// 与 Web 面板共用同一套 token：青→靛的极光渐变作强调色，
// 卡片一律半透明玻璃 + 1px 高光描边，圆角阶梯 20 / 16 / 12，胶囊 999。
// 所有颜色都做成动态色，浅色模式下自动降饱和，不会出现深色底配深色字。

enum Theme {

    // MARK: 强调色

    /// 极光起点：青绿
    static let aqua = Color(light: 0x0E9E92, dark: 0x2AD4C0)
    /// 极光终点：靛蓝
    static let indigo = Color(light: 0x3D6BFA, dark: 0x6D8DFF)
    /// 极光尾段：紫
    static let violet = Color(light: 0x7C5CFF, dark: 0x9B7BFF)

    /// 主强调色（按钮、选中态、tint）
    static let accent = Color(light: 0x3D6BFA, dark: 0x6D8DFF)

    static var accentGradient: LinearGradient {
        LinearGradient(colors: [aqua, indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var accentGradientWide: LinearGradient {
        LinearGradient(colors: [aqua, indigo, violet], startPoint: .leading, endPoint: .trailing)
    }

    /// 极光渐变的极淡版本：给卡片做底色晕染
    static var accentWash: LinearGradient {
        LinearGradient(
            colors: [aqua.opacity(0.16), indigo.opacity(0.10), .clear],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    // MARK: 语义色

    static let success = Color(light: 0x16A34A, dark: 0x4ADE80)
    static let warning = Color(light: 0xD08A11, dark: 0xF0B429)
    static let danger = Color(light: 0xE0483C, dark: 0xFF7B72)

    // MARK: 形状

    static let radiusCard: CGFloat = 20
    static let radiusTile: CGFloat = 16
    static let radiusControl: CGFloat = 12

    /// 页面水平内边距：全站统一，避免各页左右边距不一致
    static let pagePadding: CGFloat = 16
}

// MARK: - 动态色工具

extension Color {
    /// 用十六进制 + 深浅两套取值构造动态色
    init(light: UInt32, dark: UInt32) {
        self.init(UIColor { trait in
            let hex = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: 1
            )
        })
    }
}

// MARK: - 页面背景

/// 全站背景：深色是一块近黑蓝底 + 两团极光，浅色是雾白 + 同位置淡彩。
/// 用固定位置而不是动画，滚动时不会重绘抖动。
struct AuroraBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            (scheme == .dark ? Color(hex: 0x0B0D14) : Color(hex: 0xF5F6FA))
            // 左上：青
            RadialGradient(
                colors: [Theme.aqua.opacity(scheme == .dark ? 0.26 : 0.16), .clear],
                center: .topLeading, startRadius: 8, endRadius: 420
            )
            // 右侧：靛
            RadialGradient(
                colors: [Theme.indigo.opacity(scheme == .dark ? 0.30 : 0.16), .clear],
                center: UnitPoint(x: 0.95, y: 0.12), startRadius: 8, endRadius: 480
            )
            // 底部：紫，压住大面积空区
            RadialGradient(
                colors: [Theme.violet.opacity(scheme == .dark ? 0.18 : 0.10), .clear],
                center: UnitPoint(x: 0.1, y: 1.0), startRadius: 8, endRadius: 460
            )
        }
        .ignoresSafeArea()
    }
}

extension Color {
    /// 纯十六进制（不随深浅切换）
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1
        )
    }
}

// MARK: - 玻璃卡片

struct GlassCardModifier: ViewModifier {
    var radius: CGFloat = Theme.radiusCard
    var padding: CGFloat = 16
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.ultraThinMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(scheme == .dark ? 0.22 : 0.85),
                                Color.white.opacity(scheme == .dark ? 0.04 : 0.20)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            }
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.42 : 0.07), radius: 16, x: 0, y: 8)
    }
}

extension View {
    /// 玻璃卡片：替代裸 secondarySystemGroupedBackground，深浅色都有边界
    func glassCard(radius: CGFloat = Theme.radiusCard, padding: CGFloat = 16) -> some View {
        modifier(GlassCardModifier(radius: radius, padding: padding))
    }

    /// 玻璃表面：只换背景，不改内边距（给已经自己抓好间距的卡片用）
    func glassSurface(radius: CGFloat = Theme.radiusTile) -> some View {
        modifier(GlassSurfaceModifier(radius: radius))
    }

    /// 极光渐变描边（选中态、强调容器用）
    func auroraBorder(radius: CGFloat = Theme.radiusCard, lineWidth: CGFloat = 1.5) -> some View {
        overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Theme.accentGradient, lineWidth: lineWidth)
        }
    }
}

/// 无内边距版本的玻璃底，供「自己已经 padding 过」的卡片直接套用
struct GlassSurfaceModifier: ViewModifier {
    var radius: CGFloat = Theme.radiusTile
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.ultraThinMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(scheme == .dark ? 0.16 : 0.55), lineWidth: 0.6)
            }
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.35 : 0.05), radius: 12, x: 0, y: 6)
    }
}

// MARK: - 主按钮样式

struct AuroraButtonStyle: ButtonStyle {
    var fullWidth: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.vertical, 13)
            .padding(.horizontal, 18)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                    .fill(Theme.accentGradient)
            )
            .shadow(color: Theme.indigo.opacity(configuration.isPressed ? 0.15 : 0.35),
                    radius: configuration.isPressed ? 6 : 14, x: 0, y: configuration.isPressed ? 2 : 8)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

// MARK: - 胶囊标签

struct AuroraPill: View {
    let text: String
    var tint: Color = Theme.accent
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon).font(.system(size: 9, weight: .bold))
            }
            Text(text).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule(style: .continuous).fill(tint.opacity(0.14)))
        .overlay(Capsule(style: .continuous).strokeBorder(tint.opacity(0.22), lineWidth: 0.5))
    }
}

// MARK: - 小节标题

struct AuroraSectionHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // 左侧一道极光竖条，代替满屏加粗标题
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Theme.accentGradient)
                .frame(width: 3, height: 14)
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - 指标块

/// 仪表盘等页面用的小指标块：图标 + 标题 + 主值 + 说明，统一玻璃底
struct AuroraMetricTile<Content: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let caption: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, height: 22)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .glassCard(radius: Theme.radiusTile, padding: 14)
    }
}
