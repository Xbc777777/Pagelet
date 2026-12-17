import SwiftUI

enum Tab: Int, CaseIterable {
    case home, shelf, discover, mine
    var title: String { ["首页", "藏书", "发现", "我的"][rawValue] }
    var icon: String { ["house.fill", "books.vertical.fill", "safari.fill", "person.fill"][rawValue] }
}

struct RootView: View {
    @State private var tab: Tab = .home
    @State private var collapsed = false
    @State private var showSearch = false
    @ObservedObject private var themeStore = ThemePackStore.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch tab {
                case .home: HomeView()
                case .shelf: ShelfView()
                case .discover: DiscoverView()
                case .mine: MineView()
                }
            }
            GlassTabBar(tab: $tab, collapsed: $collapsed, onSearch: { showSearch = true })
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
        }
        .background(DawnBackground())
        .sheet(isPresented: $showSearch) { SearchView() }
    }
}

/// 底部滑动玻璃胶囊导航：选中指示器滑动、整条可拖动、下滑收拢到当前图标（搜索钮不收）。
struct GlassTabBar: View {
    @Binding var tab: Tab
    @Binding var collapsed: Bool
    var onSearch: () -> Void = {}
    @Namespace private var ns
    /// 按住拖动时的液态透镜放大（松开恢复）；只影响视觉缩放，不改布局/命中。
    @GestureState private var pressing = false

    var body: some View {
        glassContainer {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                ForEach(Tab.allCases, id: \.self) { item in
                    if !collapsed || item == tab {
                        Button {
                            withAnimation(.spring(response: 0.38, dampingFraction: 0.72)) {
                                if collapsed { collapsed = false } else { tab = item }
                            }
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: item.icon).font(.system(size: 19, weight: .semibold))
                                if !collapsed {
                                    Text(item.title).font(.system(size: 11, weight: .semibold))
                                }
                            }
                            .foregroundStyle(item == tab ? .white : Yueli.secondary)
                            .frame(width: collapsed ? 56 : 68, height: 52)
                            .background {
                                if item == tab { indicator }
                            }
                            .scaleEffect(pressing && item == tab ? 1.12 : 1)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(5)
            .yueliGlass(.capsule, interactive: true)
            .gesture(
                DragGesture(minimumDistance: 24)
                    .updating($pressing) { _, state, _ in state = true }
                    .onEnded { value in
                        // 左右拖动切换页签（液态透镜放大在阶段 2 用 magnification 细化）
                        let step = value.translation.width > 0 ? 1 : -1
                        let next = min(max(tab.rawValue + step, 0), Tab.allCases.count - 1)
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.72)) {
                            tab = Tab(rawValue: next) ?? tab
                        }
                    }
            )

            // 搜索钮：收拢时保持原位原大小
            Button { onSearch() } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Yueli.ink)
                    .frame(width: 58, height: 58)
                    .yueliGlass(.circle, interactive: true)
            }
            .buttonStyle(.plain)
        }
        }
    }

    /// iOS 26：GlassEffectContainer 让胶囊与搜索钮的液态玻璃互相融合/形变；
    /// 16–25：原样（各自毛玻璃模拟）。定版行为不变：搜索钮不随收拢移动/缩放。
    @ViewBuilder
    private func glassContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 10) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }

    /// 选中指示器：iOS 26 用 tint 液态玻璃（折射+高光），16–25 实心强调色。
    @ViewBuilder
    private var indicator: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Capsule()
                .fill(.clear)
                .glassEffect(.regular.tint(Yueli.accent).interactive(), in: Capsule())
                .matchedGeometryEffect(id: "indicator", in: ns)
        } else {
            Capsule().fill(Yueli.accent)
                .matchedGeometryEffect(id: "indicator", in: ns)
        }
        #else
        Capsule().fill(Yueli.accent)
            .matchedGeometryEffect(id: "indicator", in: ns)
        #endif
    }
}
