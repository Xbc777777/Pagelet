import SwiftUI

/// 玻璃双轨：
/// - iOS 26+：真液态玻璃 `glassEffect`（折射/高光由系统渲染）；
/// - iOS 16–25：毛玻璃材质模拟（ultraThinMaterial + 暖棕描边 + 顶部高光 + 投影）。
/// `glassEffect` 需要 iOS 26 SDK 才能编译，故用编译器版本再挡一层：
/// 旧 Xcode（Swift < 6.2）编译时整段不参与，自动只走材质模拟，不会报错。
enum YueliGlassShape {
    case capsule
    case circle
    case rounded(CGFloat)
}

struct YueliGlassModifier: ViewModifier {
    var shape: YueliGlassShape = .rounded(20)
    var tint: Color? = nil
    var interactive: Bool = false
    /// clear 玻璃更透（浅底上 regular 发白看不出玻璃时用）。
    var clear: Bool = false

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(glass, in: glassShape)
        } else {
            materialGlass(content)
        }
        #else
        materialGlass(content)
        #endif
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var glass: Glass {
        var g = clear ? Glass.clear : Glass.regular
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }

    @available(iOS 26.0, *)
    private var glassShape: AnyShape {
        switch shape {
        case .capsule: return AnyShape(Capsule())
        case .circle: return AnyShape(Circle())
        case .rounded(let r): return AnyShape(RoundedRectangle(cornerRadius: r, style: .continuous))
        }
    }
    #endif

    @ViewBuilder
    private func materialGlass(_ content: Content) -> some View {
        switch shape {
        case .capsule:
            content
                .background { Capsule().fill(.ultraThinMaterial) }
                .background { if let tint { Capsule().fill(tint.opacity(0.35)) } }
                .overlay(Capsule().stroke(Yueli.border, lineWidth: 0.8))
                .overlay(alignment: .top) {
                    Capsule().stroke(
                        LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0)],
                                       startPoint: .top, endPoint: .center),
                        lineWidth: 1)
                }
                .shadow(color: Color.primary.opacity(0.12), radius: 14, y: 6)
        case .circle:
            content
                .background { Circle().fill(.ultraThinMaterial) }
                .background { if let tint { Circle().fill(tint.opacity(0.35)) } }
                .overlay(Circle().stroke(Yueli.border, lineWidth: 0.8))
                .overlay(alignment: .top) {
                    Circle().stroke(
                        LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0)],
                                       startPoint: .top, endPoint: .center),
                        lineWidth: 1)
                }
                .shadow(color: Color.primary.opacity(0.12), radius: 14, y: 6)
        case .rounded(let r):
            let rect = RoundedRectangle(cornerRadius: r, style: .continuous)
            content
                .background { rect.fill(.ultraThinMaterial) }
                .background { if let tint { rect.fill(tint.opacity(0.35)) } }
                .overlay(rect.stroke(Yueli.border, lineWidth: 0.8))
                .overlay(alignment: .top) {
                    rect.stroke(
                        LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0)],
                                       startPoint: .top, endPoint: .center),
                        lineWidth: 1)
                }
                .shadow(color: Color.primary.opacity(0.10), radius: 14, y: 6)
        }
    }
}

extension View {
    /// 月璃玻璃：iOS 26 真液态玻璃，16–25 材质模拟。
    func yueliGlass(_ shape: YueliGlassShape = .rounded(20),
                    tint: Color? = nil,
                    interactive: Bool = false,
                    clear: Bool = false) -> some View {
        modifier(YueliGlassModifier(shape: shape, tint: tint, interactive: interactive, clear: clear))
    }
}

// MARK: - 全 App 玻璃控件样式（按钮 / 输入框 / 弹窗底）

/// 主按钮：强调色 tint 液态玻璃胶囊（iOS 26 真玻璃，16–25 材质模拟）。
struct GlassProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // 原生液态玻璃主按钮（iOS 26/27 系统渲染折射与按压形变）。
            configuration.label
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .glassEffect(.regular.tint(.accentColor).interactive(), in: Capsule())
                .foregroundStyle(.white)
                .opacity(isEnabled ? 1 : 0.45)
        } else {
            fallback(configuration)
        }
        #else
        fallback(configuration)
        #endif
    }

    private func fallback(_ configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .yueliGlass(.capsule, tint: .accentColor, interactive: true)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// 次按钮：透明液态玻璃胶囊。
struct GlassButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            configuration.label
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .glassEffect(.regular.interactive(), in: Capsule())
                .foregroundStyle(Color.primary)
                .opacity(isEnabled ? 1 : 0.45)
        } else {
            fallback(configuration)
        }
        #else
        fallback(configuration)
        #endif
    }

    private func fallback(_ configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .yueliGlass(.capsule, interactive: true)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

extension View {
    /// 输入框玻璃化：内凹感毛玻璃胶囊边框，替代系统 roundedBorder。
    func glassField() -> some View {
        self.modifier(GlassFieldModifier())
    }

    func glassFieldFallback() -> some View {
        self
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background { Capsule().fill(.ultraThinMaterial) }
            .overlay(Capsule().stroke(Yueli.border, lineWidth: 0.8))
            .overlay(alignment: .top) {
                Capsule().stroke(
                    LinearGradient(colors: [.white.opacity(0.5), .white.opacity(0)],
                                   startPoint: .top, endPoint: .center),
                    lineWidth: 1)
            }
    }

    /// 弹窗/sheet 玻璃底：材质背景 + 圆角（iOS 16.4+ presentationBackground，
    /// 16.0–16.3 自动忽略走系统底）。
    func glassSheet() -> some View {
        self.modifier(GlassSheetModifier())
    }
}

struct GlassSheetModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content
                .presentationBackground(.ultraThinMaterial)
                .presentationCornerRadius(28)
        } else {
            content
        }
    }
}


struct GlassFieldModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .glassEffect(.regular, in: Capsule())
        } else {
            content.glassFieldFallback()
        }
        #else
        content.glassFieldFallback()
        #endif
    }
}

/// 玻璃容器：iOS 26/27 用 GlassEffectContainer 让相邻玻璃件融合形变，
/// 低版本原样（各自毛玻璃）。页眉/导航/工具栏等成组玻璃件都应套它。
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: Content
    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// 系统 glass 按钮样式：iOS 26+ 用系统 .glass / .glassProminent，
    /// 低版本用自绘玻璃按钮兜底。菜单/按钮统一走这里。
    @ViewBuilder
    func systemGlassButton(prominent: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else if prominent {
            self.buttonStyle(GlassProminentButtonStyle())
        } else {
            self.buttonStyle(GlassButtonStyle())
        }
        #else
        if prominent {
            self.buttonStyle(GlassProminentButtonStyle())
        } else {
            self.buttonStyle(GlassButtonStyle())
        }
        #endif
    }
}
