import SwiftUI

/// Subly 设计令牌（对接 UI 原型 DESIGN_TOKENS，浅/深双色）
enum SublyTheme {
    static let cardCornerRadius: CGFloat = 18
    static let hairlineWidth: CGFloat = 0.5
    static let accent = Color(light: 0x4F46E5, dark: 0x818CF8)
    static let canvas = Color(light: 0xF4F4F6, dark: 0x09090B)
    static let surfaceCard = Color(light: 0xFFFFFF, dark: 0x141417)
    static let surfaceElevated = Color(light: 0xEFEFF2, dark: 0x1C1C21)
    static let ready = Color(light: 0x16A34A, dark: 0x22C55E)
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { trait in
            let hex = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// 玻璃卡片：ultraThinMaterial + 发丝描边 + 18 圆角（原型 SectionCard）
struct GlassCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: SublyTheme.cardCornerRadius))
            .overlay(RoundedRectangle(cornerRadius: SublyTheme.cardCornerRadius)
                .strokeBorder(Color.primary.opacity(0.08),
                              lineWidth: SublyTheme.hairlineWidth))
    }
}

extension View {
    func glassCard() -> some View { modifier(GlassCard()) }
}

/// 原型 SectionCard：11pt 大写灰标题 + 18 圆角卡面（surfaceCard）
/// + 发丝描边 + 11pt 页脚说明。卡内行由调用方用 SettingsCardRow 分隔。
struct SectionCard<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SublyTheme.surfaceCard,
                            in: RoundedRectangle(cornerRadius: SublyTheme.cardCornerRadius))
                .overlay(RoundedRectangle(cornerRadius: SublyTheme.cardCornerRadius)
                    .strokeBorder(Color.primary.opacity(0.08),
                                  lineWidth: SublyTheme.hairlineWidth))
                .clipShape(RoundedRectangle(cornerRadius: SublyTheme.cardCornerRadius))
            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
        }
    }
}

/// SectionCard 内一行：左右 14、上下 11 内边距 + 发丝分隔线（末行传 isLast）
struct SettingsCardRow<Content: View>: View {
    var isLast = false
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            if !isLast {
                Divider().padding(.leading, 14)
            }
        }
    }
}

/// 原型 SettingsRow 图标块：28×28、8 圆角浅底
struct SettingsIcon: View {
    let systemName: String
    var destructive = false
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(destructive ? Color.red : Color.secondary)
            .frame(width: 28, height: 28)
            .background(destructive ? Color.red.opacity(0.12)
                        : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 8))
    }
}
