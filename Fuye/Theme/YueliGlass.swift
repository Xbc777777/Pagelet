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
        var g = Glass.regular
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
                .shadow(color: Color(red: 0.45, green: 0.36, blue: 0.24).opacity(0.12), radius: 14, y: 6)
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
                .shadow(color: Color(red: 0.45, green: 0.36, blue: 0.24).opacity(0.12), radius: 14, y: 6)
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
                .shadow(color: Color(red: 0.45, green: 0.36, blue: 0.24).opacity(0.10), radius: 14, y: 6)
        }
    }
}

extension View {
    /// 月璃玻璃：iOS 26 真液态玻璃，16–25 材质模拟。
    func yueliGlass(_ shape: YueliGlassShape = .rounded(20),
                    tint: Color? = nil,
                    interactive: Bool = false) -> some View {
        modifier(YueliGlassModifier(shape: shape, tint: tint, interactive: interactive))
    }
}
