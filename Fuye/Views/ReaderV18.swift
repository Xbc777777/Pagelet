import SwiftUI
import UIKit

// MARK: - 阅读界面 v18（暖桃奶油纸面 + 原生液态玻璃铬层）
//
// 对照演示图三屏原生重画：
// 屏1 阅读页：暖桃渐变纸面（大圆光晕 + 波浪底纹原生绘制）、左上玻璃返回圆钮、
//      右上圆形封面头像、章节头（章节序 + 竖线圆点 + 大标题 + 书名）、
//      右侧竖向玻璃胶囊（上下箭头 / 太阳 / 玻璃透镜滑钮 / 月亮，上下滑动切白天黑夜）、
//      左下玻璃胶囊目录钮、右下玻璃胶囊设置齿轮钮、底部居中「本章剩余 N 页」。
// 屏2 点封面头像展开玻璃二级面板（小尖角指向头像）：封面 + 书名作者 +
//      配置/进度两条玻璃胶囊 + 八宫格橙色图标，全部接真实功能。
// 屏3 设置面板在 ReaderPanel.swift（ReaderSettingsPanel v18）。
// 在线书与本地 TXT/EPUB 共用本文件同一套组件，漫画复用同风格浮钮，不再分叉。
// 玻璃走 yueliGlass：iOS 26+ 原生 glassEffect，16–25 毛玻璃兜底。

enum ReaderV18 {
    /// 演示图橙（图标 / 选中框 / 滑钮圆点）。
    static let accent = Color(red: 0.851, green: 0.412, blue: 0.180)
    /// 正文顶部预留（返回/头像行之下），分页测高与渲染共用同一数值。
    static let topInset: CGFloat = 72
    /// 正文底部预留（目录/齿轮胶囊 + 本章剩余行之上）。
    static let bottomInset: CGFloat = 30
    /// 第一页章节头预留高度（章节序 + 大标题 + 书名），分页时扣除。
    static let chapterHeaderExtra: CGFloat = 122
}

// MARK: - 纸面背景（纯净底：只用用户选的纸色，无渐变/光晕/波浪）

struct ReaderPaperBackground: View {
    var paper: Color
    var ink: Color
    var dark: Bool
    var peach: Bool

    var body: some View {
        paper
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

// MARK: - 翻页模式（在线 / 本地共用，方向感知）
//
// pageMode: 0 平移（新旧页整屏一起移）/ 1 无动画 / 2 上下滚动（不走分页）
//           3 滑动（新页盖住旧页滑入）/ 4 仿真（3D 翻页）/ 5 波纹（水滴滴入，
//           涟漪扩散处圆形揭示新页）。direction: 1 下一页 / -1 上一页，
//           上一页所有动画镜像，不再永远从右侧来。

enum ReaderPageTurn {
    static func animation(mode: Int) -> Animation? {
        switch mode {
        case 1: return nil
        case 3: return .easeOut(duration: 0.42)
        case 4: return .easeInOut(duration: 0.58)
        case 5: return .easeInOut(duration: 0.95)
        default: return .easeInOut(duration: 0.34)
        }
    }

    static func transition(mode: Int, direction: Int,
                           paper: Color, ink: Color) -> AnyTransition {
        let forward = direction >= 0
        switch mode {
        case 1:
            return .identity
        case 3: // 滑动：新页从翻页方向盖入，旧页原地微缩变暗
            return .asymmetric(
                insertion: .move(edge: forward ? .trailing : .leading)
                    .combined(with: .opacity),
                removal: .scale(scale: 0.97).combined(with: .opacity))
        case 4: // 仿真：走 ReaderCurlView 跟手卷曲，不走转场
            return .identity
        case 5: // 波纹：水滴落下，涟漪扩散圆形揭示新页，旧页原地不动
            return .asymmetric(
                insertion: .modifier(
                    active: ReaderRippleModifier(progress: 0, paper: paper, ink: ink),
                    identity: ReaderRippleModifier(progress: 1, paper: paper, ink: ink)),
                removal: .identity)
        default: // 平移：新旧页整屏同向移动
            return .asymmetric(
                insertion: .move(edge: forward ? .trailing : .leading),
                removal: .move(edge: forward ? .leading : .trailing))
        }
    }
}

/// 真仿真卷曲翻页（跟手）：折线随手指移动，翻起部分显示纸张背面
/// （正面内容镜像 + 纸色罩淡），折线两侧与翻起边缘下都有渐变阴影，
/// 折线倾斜跟手指纵向位置（抓下角折线斜、抓中间折线直）。
/// direction 1 下一页：当前页从右向左卷起，露出下层下一页；
/// direction -1 上一页：镜像，上一页从左向右展开盖回。
/// progress 0 = 未翻 / 1 = 翻完（折线走完整屏宽）。
struct ReaderCurlView<Front: View, Under: View>: View {
    var direction: Int
    var progress: CGFloat
    var touchYRatio: CGFloat
    var paper: Color
    @ViewBuilder var front: () -> Front
    @ViewBuilder var under: () -> Under

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let forward = direction >= 0
            let p = min(max(progress, 0), 1)
            // 折线位置（翻页坐标系：下一页折线从右缘走向左缘）。
            let fold = w * (1 - p)
            // 抓角倾斜：手指越靠下，折线下端越领先。
            let tilt = (touchYRatio - 0.5) * 0.34 * w * sin(p * .pi)
            let foldTop = fold + tilt * 0.45
            let foldBottom = fold - tilt
            // 翻起的纸边：折叠部分长度 = w - fold，纸边在折线另一侧等距处。
            let edgeTop = 2 * foldTop - w
            let edgeBottom = 2 * foldBottom - w
            // 翻页坐标 -> 屏幕坐标（上一页整体镜像）。
            let mx: (CGFloat) -> CGFloat = { x in forward ? x : w - x }
            let poly: ([(CGFloat, CGFloat)]) -> Path = { pts in
                Path { path in
                    for (i, pt) in pts.enumerated() {
                        let point = CGPoint(x: mx(pt.0), y: pt.1)
                        if i == 0 { path.move(to: point) }
                        else { path.addLine(to: point) }
                    }
                    path.closeSubpath()
                }
            }
            let frontPoly = poly([(0, 0), (foldTop, 0), (foldBottom, h), (0, h)])
            let flapPoly = poly([(edgeTop, 0), (foldTop, 0),
                                 (foldBottom, h), (edgeBottom, h)])
            let revealedPoly = poly([(foldTop, 0), (w, 0), (w, h), (foldBottom, h)])
            let strength = Double(sin(p * .pi))
            ZStack {
                // 下层页（下一页 / 当前页）。
                under()
                    .frame(width: w, height: h)
                    .background(paper)
                // 折线在下层页上投下的阴影（靠折线最深，向外散开）。
                revealedPoly.fill(LinearGradient(
                    colors: [Color.black.opacity(0.30 * strength), Color.clear],
                    startPoint: UnitPoint(x: mx(fold) / w, y: 0.5),
                    endPoint: UnitPoint(x: mx(fold + 84) / w, y: 0.5)))
                    .allowsHitTesting(false)
                // 当前页正面（折线以内）。
                front()
                    .frame(width: w, height: h)
                    .background(paper)
                    .clipShape(frontPoly)
                // 正面靠翻起纸边处的投影（翻起的纸盖在正面上方）。
                frontPoly.fill(LinearGradient(
                    colors: [Color.black.opacity(0.22 * strength), Color.clear],
                    startPoint: UnitPoint(x: mx(max(edgeTop, edgeBottom)) / w, y: 0.5),
                    endPoint: UnitPoint(x: mx(max(edgeTop, edgeBottom) - 56) / w, y: 0.5)))
                    .allowsHitTesting(false)
                // 纸张背面：正面内容镜像到折线另一侧，纸色罩淡如透光背面，
                // 靠折线处弯曲最暗、靠纸边渐亮。
                front()
                    .frame(width: w, height: h)
                    .background(paper)
                    .scaleEffect(x: -1, y: 1)
                    .offset(x: forward ? 2 * fold - w : w - 2 * fold)
                    .overlay(paper.opacity(0.42))
                    .clipShape(flapPoly)
                    .shadow(color: Color.black.opacity(0.25 * strength),
                            radius: 14, x: forward ? -6 : 6, y: 0)
                // 背面弯曲 shading：靠折线最暗、中段微亮、纸边再暗。
                flapPoly.fill(LinearGradient(
                    colors: [Color.black.opacity(0.26 * strength),
                             Color.white.opacity(0.10 * strength),
                             Color.black.opacity(0.10 * strength)],
                    startPoint: UnitPoint(x: mx(fold) / w, y: 0.5),
                    endPoint: UnitPoint(
                        x: mx(max(edgeTop, edgeBottom)) / w, y: 0.5)))
                    .allowsHitTesting(false)
                // 折线高光。
                Path { path in
                    path.move(to: CGPoint(x: mx(foldTop), y: 0))
                    path.addLine(to: CGPoint(x: mx(foldBottom), y: h))
                }
                .stroke(Color.white.opacity(0.35 * strength), lineWidth: 1)
                .allowsHitTesting(false)
            }
            .frame(width: w, height: h)
            .clipped()
        }
    }
}

/// 波纹翻页：水滴从上方落到页面中上部，触水后涟漪一圈圈扩散，
/// 新页在扩散的圆形区域内揭示（圆内是新页纯净纸面+正文，圆外仍是旧页）。
struct ReaderRippleModifier: ViewModifier, Animatable {
    var progress: CGFloat // 0 = 水滴刚落下 / 1 = 新页完全揭示
    var paper: Color
    var ink: Color
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    /// 落点（相对坐标）：页面中上部。
    private let dropCenter = UnitPoint(x: 0.5, y: 0.40)

    func body(content: Content) -> some View {
        // 揭示进度：水滴触水（0.18）后圆形加速扩散到全屏。
        let reveal = min(max((progress - 0.18) / 0.82, 0), 1)
        let revealEase = reveal * reveal * (3 - 2 * reveal)
        return content
            .background(paper)
            .mask {
                GeometryReader { geo in
                    let diameter = hypot(geo.size.width, geo.size.height) * 2 * revealEase
                    Circle()
                        .frame(width: max(diameter, 0.1), height: max(diameter, 0.1))
                        .position(x: geo.size.width * dropCenter.x,
                                  y: geo.size.height * dropCenter.y)
                }
            }
            .overlay {
                GeometryReader { geo in
                    rippleLayer(size: geo.size)
                }
                .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private func rippleLayer(size: CGSize) -> some View {
        let cx = size.width * dropCenter.x
        let cy = size.height * dropCenter.y
        ZStack {
            // 水滴：0→0.18 从上方加速落到落点，触水后消失。
            if progress < 0.2 {
                let fall = min(progress / 0.18, 1)
                let dropY = cy - (1 - fall * fall) * size.height * 0.30
                ReaderDropletShape()
                    .fill(ink.opacity(0.55))
                    .frame(width: 13, height: 19)
                    .position(x: cx, y: dropY)
                    .opacity(progress < 0.16 ? 1 : Double(1 - (progress - 0.16) / 0.04))
            }
            // 涟漪：三圈错峰扩散，越扩越淡；最后一圈跟揭示圆边缘走。
            ForEach(0..<3, id: \.self) { ring in
                let start = 0.18 + CGFloat(ring) * 0.13
                let local = min(max((progress - start) / (1 - start), 0), 1)
                if local > 0 {
                    let radius = 8 + local * hypot(size.width, size.height) * 0.62
                    Circle()
                        .stroke(ink.opacity(Double(0.38 * (1 - local))),
                                lineWidth: 1.6)
                        .frame(width: radius * 2, height: radius * 2)
                        .position(x: cx, y: cy)
                }
            }
        }
    }
}

/// 水滴形：上尖下圆。
struct ReaderDropletShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let cx = rect.midX
        path.move(to: CGPoint(x: cx, y: rect.minY))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.68),
            control1: CGPoint(x: cx + rect.width * 0.18, y: rect.minY + rect.height * 0.34),
            control2: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.48))
        path.addArc(
            center: CGPoint(x: cx, y: rect.minY + rect.height * 0.68),
            radius: rect.width / 2,
            startAngle: .degrees(0), endAngle: .degrees(180),
            clockwise: false)
        path.addCurve(
            to: CGPoint(x: cx, y: rect.minY),
            control1: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.48),
            control2: CGPoint(x: cx - rect.width * 0.18, y: rect.minY + rect.height * 0.34))
        path.closeSubpath()
        return path
    }
}

// MARK: - 章节头（小字章节序 + 竖线圆点 + 大标题 + 书名）

struct ReaderChapterHeader: View {
    var chapterTitle: String
    var bookTitle: String
    var chapterIndex: Int
    var inkColor: Color
    var secondaryColor: Color
    var titleSize: Double
    var centered: Bool

    /// 拆章节序与标题：「第七章 潮汐以南」→（第七章， 潮汐以南）；
    /// 拆不出时章节序用真实序号「第 N 章」，大标题用原题，不编造。
    private var parts: (ordinal: String?, title: String) {
        let title = chapterTitle.trimmingCharacters(in: .whitespaces)
        if let regex = try? NSRegularExpression(
            pattern: #"^(第[^\s章回节卷部篇]{1,12}[章回节卷部篇])[\s：:、.\-—]*(.+)$"#),
           let match = regex.firstMatch(
               in: title, range: NSRange(title.startIndex..., in: title)),
           let ordinalRange = Range(match.range(at: 1), in: title),
           let restRange = Range(match.range(at: 2), in: title) {
            let rest = String(title[restRange])
                .trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty {
                return (String(title[ordinalRange]), rest)
            }
        }
        if title.isEmpty { return (nil, bookTitle) }
        return ("第 \(chapterIndex + 1) 章", title)
    }

    var body: some View {
        let parts = parts
        HStack(alignment: .top, spacing: 14) {
            // 竖线 + 顶部圆点（演示图章节头左侧标记）。
            VStack(spacing: 5) {
                Circle().fill(ReaderV18.accent).frame(width: 9, height: 9)
                Rectangle().fill(ReaderV18.accent.opacity(0.75))
                    .frame(width: 1.6, height: 74)
            }
            .padding(.top, 5)
            VStack(alignment: .leading, spacing: 7) {
                if let ordinal = parts.ordinal {
                    Text(ordinal)
                        .font(.system(size: 16, design: .serif))
                        .foregroundStyle(secondaryColor)
                }
                Text(parts.title)
                    .font(.system(size: min(max(titleSize * 1.6, 30), 42),
                                  weight: .bold, design: .serif))
                    .foregroundStyle(inkColor)
                    .lineLimit(2)
                if !bookTitle.isEmpty {
                    Text(bookTitle)
                        .font(.system(size: 15, design: .serif))
                        .foregroundStyle(secondaryColor)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity,
               alignment: centered ? .center : .leading)
        .padding(.bottom, 10)
    }
}

// MARK: - 铬层原语

/// 左上玻璃返回圆钮。
struct ReaderBackButton: View {
    var inkColor: Color
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(inkColor)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .yueliGlass(.circle, interactive: true)
        .accessibilityLabel("返回")
    }
}

/// 右上圆形封面头像（点开二级面板；展开时橙圈）。
struct ReaderCoverAvatarV18: View {
    var book: Book
    var highlighted: Bool = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            CoverArt(book: book, showsPlaceholderText: false, maxPixel: 240)
                .frame(width: 48, height: 48)
                .clipShape(Circle())
                .overlay(Circle().stroke(
                    highlighted ? ReaderV18.accent : Color.white.opacity(0.75),
                    lineWidth: highlighted ? 2 : 1))
                .shadow(color: Color.black.opacity(0.18), radius: 10, y: 4)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("书籍菜单")
    }
}

/// 底部玻璃胶囊钮（左下目录 / 右下齿轮，同宽同高）。
struct ReaderBottomCapsule: View {
    var icon: String
    var label: String
    var inkColor: Color
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(inkColor)
                .frame(width: 108, height: 54)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .yueliGlass(.capsule, interactive: true)
        .accessibilityLabel(label)
    }
}

/// 右侧竖向玻璃胶囊：上箭头（上一章）/ 太阳 / 玻璃透镜滑钮 / 月亮 / 下箭头（下一章）。
/// 在胶囊上上下滑动（或拖滑钮、点太阳/月亮）切白天黑夜，滑钮位置即当前模式。
struct ReaderDayNightCapsule: View {
    var effectiveDark: Bool
    var inkColor: Color
    var onSetDark: (Bool) -> Void
    var onPrevChapter: () -> Void
    var onNextChapter: () -> Void

    /// 拖动中的滑钮偏移（-46 白天端 / +46 黑夜端）；nil = 按当前模式停靠。
    @State private var dragOffset: CGFloat?
    private var knobOffset: CGFloat {
        dragOffset ?? (effectiveDark ? 46 : -46)
    }

    var body: some View {
        VStack(spacing: 2) {
            chevron("chevron.up", label: "上一章", action: onPrevChapter)
            Button { onSetDark(false) } label: {
                Image(systemName: "sun.max")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(effectiveDark ? inkColor.opacity(0.45) : inkColor)
                    .frame(width: 44, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("白天模式")
            track
            Button { onSetDark(true) } label: {
                Image(systemName: effectiveDark ? "moon.fill" : "moon")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(effectiveDark ? inkColor : inkColor.opacity(0.55))
                    .frame(width: 44, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("黑夜模式")
            chevron("chevron.down", label: "下一章", action: onNextChapter)
        }
        .padding(.vertical, 8)
        .frame(width: 50)
        .yueliGlass(.capsule, interactive: true)
        // 整条胶囊上下滑动切白天黑夜（与按钮点按并行，不吞点按）。
        .simultaneousGesture(
            DragGesture(minimumDistance: 14)
                .onChanged { value in
                    let base: CGFloat = effectiveDark ? 46 : -46
                    dragOffset = min(max(base + value.translation.height, -46), 46)
                }
                .onEnded { value in
                    let target = (dragOffset ?? 0) > 0
                        || (abs(value.translation.height) > 28
                            && value.translation.height > 0)
                    withAnimation(.easeOut(duration: 0.22)) { dragOffset = nil }
                    onSetDark(target)
                })
    }

    private func chevron(_ icon: String, label: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(inkColor.opacity(0.65))
                .frame(width: 44, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 轨道 + 玻璃透镜滑钮（橙点芯）。
    private var track: some View {
        ZStack {
            Capsule()
                .fill(LinearGradient(
                    colors: [ReaderV18.accent.opacity(0.85),
                             Color(red: 0.16, green: 0.20, blue: 0.38).opacity(0.9)],
                    startPoint: .top, endPoint: .bottom))
                .frame(width: 3.5, height: 104)
            Circle()
                .fill(Color.white.opacity(0.35))
                .frame(width: 30, height: 30)
                .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1))
                .overlay(Circle().fill(ReaderV18.accent).frame(width: 7, height: 7))
                .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
                .offset(y: knobOffset)
        }
        .frame(width: 44, height: 118)
        .contentShape(Rectangle())
        .onTapGesture { onSetDark(!effectiveDark) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(effectiveDark ? "当前黑夜模式，点按切白天" : "当前白天模式，点按切黑夜")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - 文本阅读铬层整套（在线 / 本地共用）

struct ReaderChromeV18: View {
    var book: Book
    var inkColor: Color
    var secondaryColor: Color
    var effectiveDark: Bool
    var avatarHighlighted: Bool
    var onDismiss: () -> Void
    var onAvatar: () -> Void
    var onTOC: () -> Void
    var onSettings: () -> Void
    var onSetDark: (Bool) -> Void
    var onPrevChapter: () -> Void
    var onNextChapter: () -> Void

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    ReaderBackButton(inkColor: inkColor, action: onDismiss)
                    Spacer()
                    ReaderCoverAvatarV18(book: book,
                                         highlighted: avatarHighlighted,
                                         action: onAvatar)
                }
                Spacer()
                HStack(alignment: .bottom) {
                    ReaderBottomCapsule(icon: "list.bullet", label: "目录",
                                        inkColor: inkColor, action: onTOC)
                    Spacer()
                    ReaderBottomCapsule(icon: "gearshape.fill", label: "阅读设置",
                                        inkColor: inkColor, action: onSettings)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 6)
            // 右侧竖向胶囊：屏幕右侧正中间偏下（演示图位置）。
            HStack {
                Spacer()
                ReaderDayNightCapsule(
                    effectiveDark: effectiveDark, inkColor: inkColor,
                    onSetDark: onSetDark,
                    onPrevChapter: onPrevChapter,
                    onNextChapter: onNextChapter)
                    .padding(.trailing, 12)
                    .offset(y: 36)
            }
        }
        .transition(.opacity)
    }
}

/// 漫画铬层：同风格浮钮（左上返回 / 右上头像 / 左下目录胶囊 / 右下齿轮胶囊），
/// 不带日夜胶囊与文本设置面板，齿轮开漫画自己的更多/模式菜单。
struct MediaReaderChromeV18: View {
    var book: Book
    var inkColor: Color
    var secondaryColor: Color
    var captionText: String
    var onDismiss: () -> Void
    var onAvatar: () -> Void
    var onTOC: () -> Void
    var onGear: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                ReaderBackButton(inkColor: inkColor, action: onDismiss)
                Spacer()
                ReaderCoverAvatarV18(book: book, action: onAvatar)
            }
            Spacer()
            HStack(alignment: .bottom) {
                ReaderBottomCapsule(icon: "list.bullet", label: "目录",
                                    inkColor: inkColor, action: onTOC)
                Spacer()
                ReaderBottomCapsule(icon: "gearshape.fill", label: "更多设置",
                                    inkColor: inkColor, action: onGear)
            }
            Text(captionText.isEmpty ? " " : captionText)
                .font(.system(size: 13))
                .foregroundStyle(secondaryColor)
                .lineLimit(1)
                .frame(height: 20)
                .padding(.top, 5)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .transition(.opacity)
    }
}

// MARK: - 屏2：封面头像二级面板

struct ReaderBookAction: Identifiable {
    var id: String
    var label: String
    var icon: String? = nil
    /// 文字图标（如替换净化的 A→B），与 icon 二选一。
    var textIcon: String? = nil
    var enabled: Bool = true
    var action: () -> Void
}

/// 玻璃二级面板：左封面 + 书名/作者，配置/进度两条玻璃胶囊，八宫格橙色图标。
/// 顶部小尖角指向右上封面头像。无书源项（本地书）由调用方如实禁用变灰。
struct ReaderBookPanelV18: View {
    var book: Book
    var configText: String
    var progressText: String
    var actions: [ReaderBookAction]
    var inkColor: Color
    var secondaryColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                CoverImageView(book: book)
                    .frame(width: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: Color.black.opacity(0.16), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 7) {
                    Text(book.title)
                        .font(.system(size: 21, weight: .bold, design: .serif))
                        .foregroundStyle(inkColor)
                        .lineLimit(2)
                    if !book.author.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("\(book.author) 著")
                            .font(.system(size: 14))
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                    }
                    infoCapsule(tag: "配置", text: configText)
                    infoCapsule(tag: "进度", text: progressText)
                }
                Spacer(minLength: 0)
            }
            Divider()
                .overlay(inkColor.opacity(0.12))
                .padding(.vertical, 14)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6),
                                     count: 4),
                      spacing: 16) {
                ForEach(actions) { item in
                    Button(action: item.action) {
                        VStack(spacing: 7) {
                            Group {
                                if let textIcon = item.textIcon {
                                    Text(textIcon)
                                        .font(.system(size: 17, weight: .bold))
                                } else {
                                    Image(systemName: item.icon ?? "circle")
                                        .font(.system(size: 23, weight: .regular))
                                }
                            }
                            .foregroundStyle(ReaderV18.accent)
                            .frame(height: 28)
                            Text(item.label)
                                .font(.system(size: 13))
                                .foregroundStyle(inkColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .opacity(item.enabled ? 1 : 0.32)
                    }
                    .buttonStyle(.plain)
                    .disabled(!item.enabled)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: 348)
        .yueliGlass(.rounded(28), interactive: false)
        .overlay(alignment: .topTrailing) {
            // 小尖角指向头像（头像在面板右上方）。
            ReaderPanelPointer()
                .fill(Color.white.opacity(0.55))
                .frame(width: 20, height: 12)
                .offset(x: -26, y: -11)
        }
    }

    private func infoCapsule(tag: String, text: String) -> some View {
        HStack(spacing: 10) {
            Text(tag)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ReaderV18.accent)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(inkColor)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Capsule().fill(Color.white.opacity(0.38)))
        .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 0.8))
    }
}

struct ReaderPanelPointer: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 操作反馈小胶囊（刷新目录/清缓存/换源结果如实报，不静默）。
struct ReaderToastV18: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color(red: 0.227, green: 0.192, blue: 0.153))
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .yueliGlass(.capsule, interactive: false)
            .shadow(color: Color.black.opacity(0.16), radius: 14, y: 6)
    }
}

// MARK: - 正文插画（data URI / 远程图）

struct ReaderInlineImage: View {
    var source: String
    var body: some View {
        Group {
            if source.hasPrefix("data:"),
               let comma = source.firstIndex(of: ","),
               let data = Data(base64Encoded: String(source[source.index(after: comma)...])),
               let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage).resizable().scaledToFit()
            } else if source.hasPrefix("http://") || source.hasPrefix("https://") {
                AsyncImage(url: URL(string: source)) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFit()
                    default:
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.gray.opacity(0.15))
                            .frame(height: 220)
                            .overlay(ProgressView())
                    }
                }
            } else {
                EmptyView()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: .infinity)
    }
}

/// 阅读页禁用系统左滑返回手势：右滑上一页不被 interactive pop 吞掉。
struct DisableInteractivePop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.isUserInteractionEnabled = false
        return vc
    }
    func updateUIViewController(_ vc: UIViewController, context: Context) {
        DispatchQueue.main.async {
            vc.navigationController?.interactivePopGestureRecognizer?.isEnabled = false
        }
    }
    static func dismantleUIViewController(
        _ vc: UIViewController, coordinator: ()) {
        vc.navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }
}
