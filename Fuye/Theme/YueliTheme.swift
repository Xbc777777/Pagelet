import SwiftUI

/// 月璃主题：奶油白底、清新中绿强调、液态玻璃分层。
enum Yueli {
    // 动态读当前主题包：默认月璃（奶油白 FAF6EE / 清新中绿 2E9E7B），
    // 主题工坊一键应用整套换色，RootView 观察 ThemePackStore 整树重绘。
    static var background: Color { ThemePackStore.shared.current.background }
    static var paper: Color { ThemePackStore.shared.current.paper }
    static var accent: Color { ThemePackStore.shared.current.accent }
    static var ink: Color { ThemePackStore.shared.current.ink }
    static var secondary: Color { ThemePackStore.shared.current.secondary }
    static var border: Color { ThemePackStore.shared.current.border.opacity(0.55) }
}

struct GlassCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.yueliGlass(.rounded(20))
    }
}

struct DawnBackground: View {
    var body: some View {
        LinearGradient(colors: [Yueli.paper,
                                Yueli.background,
                                Yueli.background.opacity(0.92)],
                       startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
    }
}
