import SwiftUI

/// 四页（首页/藏书/发现/我的）共用的同一套主题色，禁止各页自带独立配色：
/// - 当前主题包是「系统」预设（默认）：全部走系统原生色
///   （systemGroupedBackground / primary / secondary / separator / accentColor），
///   随系统深浅色自动适配；
/// - 用户在主题工坊应用了其它主题包：整套换成该包的配色。
/// RootView 观察 ThemePackStore.shared，切换主题时整棵视图树重绘，
/// 四页（含发现页六版式与底部导航 tint）同步一致，不存在发现页单独一套。
enum Yueli {
    private static var pack: ThemePack { ThemePackStore.shared.current }

    // 系统预设时 ThemePack 的颜色访问器返回系统原生色，其它包返回包内配色。
    static var background: Color { pack.background }
    static var paper: Color { pack.paper }
    static var accent: Color { pack.accent }
    static var ink: Color { pack.ink }
    static var secondary: Color { pack.secondary }
    static var border: Color { pack.border }
}

struct GlassCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.yueliGlass(.rounded(20))
    }
}

/// 全页统一底色（四页共用）：系统预设时为系统分组底，应用主题包后随包走。
struct DawnBackground: View {
    var body: some View {
        Yueli.background
            .ignoresSafeArea()
    }
}
