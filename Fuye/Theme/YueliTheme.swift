import SwiftUI

/// 系统原生颜色：全界面不再用绿色强调，统一走系统色
/// （accentColor / primary / secondary / systemBackground 等，随系统深浅色自动适配）。
/// 主题包数据保留，但界面颜色先全部原生。
enum Yueli {
    static var background: Color { Color(.systemBackground) }
    static var paper: Color { Color(.secondarySystemBackground) }
    static var accent: Color { .accentColor }
    static var ink: Color { .primary }
    static var secondary: Color { .secondary }
    static var border: Color { Color(.separator) }
}

struct GlassCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.yueliGlass(.rounded(20))
    }
}

struct DawnBackground: View {
    var body: some View {
        Color(.systemBackground)
            .ignoresSafeArea()
    }
}
