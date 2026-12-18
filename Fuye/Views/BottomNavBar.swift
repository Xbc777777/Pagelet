import SwiftUI

/// 底部导航低版本兜底（iOS 16–25 自绘毛玻璃；iOS 26+ 走 RootView 原生 TabView）
///
/// 左侧四页胶囊 + 右侧独立搜索钮，两者固定间距 14 明确断开，
/// 搜索钮不进胶囊、不随收拢移位。整体放大一档：
/// 胶囊高 74→82、图标 20→23、字号 11→12.5、搜索钮 62→72。
/// 格宽按可用宽度现算（扣搜索钮与间距后四等分），不再固定 72×4
/// 溢出屏宽把间距挤没、看起来与搜索钮连成一条。
///
/// 流畅：指示器是单个偏移视图（无 matchedGeometryEffect），
/// 拖动时偏移直跟手指、无隐式 spring 动画；dragIndex 只在跨格时更新，
/// 避免每帧整栏重绘+动画叠加造成的卡顿。松开才 spring 落定。
///
/// 定版行为：
/// - 点按切换；按住左右滑动时指示器跟手、当前项透镜放大，松开落定；
/// - 页面下滑（手指上滑）时胶囊向左收拢到只剩当前页图标，
///   上下位置不变；上滑回顶方向展开；收拢状态点按展开；
/// - 右侧搜索按钮始终原位原大小，不随胶囊收拢；
/// - 二级页由 RootView 按 pushedDepth 整体隐藏。
struct BottomNavBar: View {
    @Binding var tab: AppTab
    @Binding var collapsed: Bool
    var onSearch: () -> Void = {}

    /// 按住滑动时手指所在项（透镜跟随）；nil 表示未按住。
    @State private var dragIndex: Int? = nil
    /// 拖动中指示器左缘偏移（跟手）；nil 表示按 tab 落定。
    @State private var dragOffset: CGFloat? = nil

    private let barHeight: CGFloat = 72
    private let searchSize: CGFloat = 72
    private let gap: CGFloat = 14
    private let hPad: CGFloat = 5
    private let collapsedItemWidth: CGFloat = 72

    /// 胶囊内四页下标（搜索不在胶囊内，tab=.search 时钳到最后一页防越界）。
    private var currentIndex: Int { min(max(tab.rawValue, 0), 3) }
    private var shownIndex: Int { dragIndex ?? currentIndex }

    var body: some View {
        GeometryReader { geo in
            // 格宽 =（可用宽 - 搜索钮 - 断开间距 - 胶囊内边距）/ 4，
            // 保证胶囊与搜索钮之间永远留得出 gap，不被挤压连体。
            let itemWidth = max((geo.size.width - searchSize - gap - hPad * 2) / 4, 48)
            HStack(alignment: .center, spacing: gap) {
                capsule(itemWidth: itemWidth)
                Spacer(minLength: 0)
                searchButton
            }
            .frame(width: geo.size.width, height: barHeight + 10)
        }
        .frame(height: barHeight + 10)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: collapsed)
    }

    // MARK: - 胶囊

    private func capsule(itemWidth: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            indicator(itemWidth: itemWidth)
            HStack(spacing: 0) {
                if collapsed {
                    itemView(Array(AppTab.allCases.prefix(4))[currentIndex],
                             selected: true, lens: false)
                        .frame(width: collapsedItemWidth, height: barHeight)
                } else {
                    ForEach(Array(AppTab.allCases.prefix(4)), id: \.self) { item in
                        itemView(item,
                                 selected: item.rawValue == shownIndex,
                                 lens: dragIndex == item.rawValue)
                            .frame(width: itemWidth, height: barHeight)
                    }
                }
            }
        }
        .padding(.horizontal, hPad)
        .frame(height: barHeight + 10)
        .yueliGlass(.capsule, interactive: true, clear: true)
        .contentShape(Capsule())
        .gesture(slideGesture(itemWidth: itemWidth))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("底部导航")
    }

    /// 选中指示器：主题强调色 tint 玻璃胶囊，半透透出背景折射。
    private func indicator(itemWidth: CGFloat) -> some View {
        Color.clear
            .frame(width: collapsed ? collapsedItemWidth : itemWidth,
                   height: barHeight)
            .yueliGlass(.capsule, tint: Yueli.accent.opacity(0.55), interactive: true)
            .offset(x: collapsed ? 0
                    : (dragOffset ?? CGFloat(currentIndex) * itemWidth))
            .allowsHitTesting(false)
    }

    private func itemView(_ item: AppTab, selected: Bool, lens: Bool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: item.icon)
                .font(.system(size: 23, weight: .semibold))
            if !collapsed {
                Text(item.title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
        }
        .foregroundStyle(selected ? Yueli.accent : Yueli.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 透镜放大只在按住滑动时出现，松开恢复；纯视觉缩放不改布局。
        .scaleEffect(lens ? 1.16 : 1)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 搜索钮（与胶囊断开、不收拢、不移位）

    private var searchButton: some View {
        Button { onSearch() } label: {
            VStack(spacing: 2) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24, weight: .semibold))
                Text("搜索")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Yueli.ink)
            .frame(width: searchSize, height: searchSize)
            .yueliGlass(.circle, interactive: true, clear: true)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")
    }

    // MARK: - 按住滑动切换

    private func slideGesture(itemWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !collapsed else { return }
                // 指示器左缘直跟手指（钳制在胶囊内），无动画叠加。
                let maxOffset = CGFloat(3) * itemWidth
                let x = value.location.x - hPad - itemWidth / 2
                dragOffset = min(max(x, 0), maxOffset)
                // 页签只在跨格时更新，避免每帧重绘整栏。
                let idx = min(max(Int((value.location.x - hPad) / itemWidth), 0), 3)
                if idx != dragIndex { dragIndex = idx }
            }
            .onEnded { _ in
                if collapsed {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        collapsed = false
                    }
                } else if let idx = dragIndex, let next = AppTab(rawValue: idx) {
                    // 松开 spring 落定到目标格。
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                        tab = next
                        dragOffset = nil
                    }
                } else {
                    dragOffset = nil
                }
                dragIndex = nil
            }
    }
}
