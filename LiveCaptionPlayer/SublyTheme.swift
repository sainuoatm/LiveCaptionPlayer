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
