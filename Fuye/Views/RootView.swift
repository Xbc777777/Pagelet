import SwiftUI

enum AppTab: Int, CaseIterable {
    case home, shelf, discover, mine, search
    var title: String { ["首页", "藏书", "发现", "我的", "搜索"][rawValue] }
    var icon: String { ["house.fill", "books.vertical.fill", "safari.fill", "person.fill", "magnifyingglass"][rawValue] }
}

struct RootView: View {
    @EnvironmentObject var store: AppStore
    @State private var tab: AppTab = .home
    @State private var collapsed = false
    @State private var showSearch = false
    @State private var externalSourceText: String?
    @State private var externalAlert: String?
    @ObservedObject private var themeStore = ThemePackStore.shared

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            nativeBody
        } else {
            legacyBody
        }
        #else
        legacyBody
        #endif
    }

    /// iOS 26+：系统原生 TabView —— 液态玻璃胶囊、右侧独立搜索钮、
    /// 下滑收拢到当前图标（tabBarMinimizeBehavior）全是系统渲染，
    /// 与系统 App / Leaflow 同款；自绘胶囊调不出这个折射与形变。
    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var nativeBody: some View {
        TabView(selection: $tab) {
            Tab(AppTab.home.title, systemImage: AppTab.home.icon, value: AppTab.home) { HomeView() }
            Tab(AppTab.shelf.title, systemImage: AppTab.shelf.icon, value: AppTab.shelf) { ShelfView() }
            Tab(AppTab.discover.title, systemImage: AppTab.discover.icon, value: AppTab.discover) { DiscoverView() }
            Tab(AppTab.mine.title, systemImage: AppTab.mine.icon, value: AppTab.mine) { MineView() }
            Tab(value: AppTab.search, role: .search) { SearchView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tint(Yueli.accent)
        .background(DawnBackground())
        .sheet(isPresented: Binding(get: { externalSourceText != nil },
                                     set: { if !$0 { externalSourceText = nil } })) {
            SourceImportView(initialText: externalSourceText).glassSheet()
        }
        .alert("导入结果", isPresented: Binding(
            get: { externalAlert != nil },
            set: { if !$0 { externalAlert = nil } })
        ) {
            Button("好", role: .cancel) { externalAlert = nil }
        } message: {
            Text(externalAlert ?? "")
        }
        .onOpenURL { url in
            Task { await handleExternal(url) }
        }
    }
    #endif

    /// iOS 16–25：自绘玻璃胶囊兜底（系统无液态玻璃）。
    private var legacyBody: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch tab {
                case .home: HomeView()
                case .shelf: ShelfView()
                case .discover: DiscoverView()
                case .mine: MineView()
                case .search: SearchView()
                }
            }
            if store.pushedDepth == 0 {
                BottomNavBar(tab: $tab, collapsed: $collapsed, onSearch: { showSearch = true })
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(DawnBackground())
        // 下滑收拢：手指上滑（内容下滑）收拢到当前图标，手指下滑展开；
        // 只认纵向为主的手势，不干扰横滑与点按。
        .simultaneousGesture(
            DragGesture(minimumDistance: 36)
                .onEnded { value in
                    guard store.pushedDepth == 0 else { return }
                    let v = value.translation.height
                    guard abs(v) > abs(value.translation.width) * 1.4 else { return }
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                        collapsed = v < 0
                    }
                }
        )
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: store.pushedDepth)
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showSearch) { SearchView().glassSheet() }
        .sheet(isPresented: Binding(get: { externalSourceText != nil },
                                     set: { if !$0 { externalSourceText = nil } })) {
            SourceImportView(initialText: externalSourceText).glassSheet()
        }
        .alert("导入结果", isPresented: Binding(
            get: { externalAlert != nil },
            set: { if !$0 { externalAlert = nil } })
        ) {
            Button("好", role: .cancel) { externalAlert = nil }
        } message: {
            Text(externalAlert ?? "")
        }
        .onOpenURL { url in
            // 文件/微信里「用浮页打开」：书源 JSON 进识别页，电子书/漫画/视频进藏书。
            Task { await handleExternal(url) }
        }
    }
}

extension RootView {
    private func handleExternal(_ url: URL) async {
        if let text = LocalImporter.sourceJSONText(at: url),
           !AppStore.parseSourcesDetailed(fromJSON: text).sources.isEmpty {
            externalSourceText = text
            return
        }
        do {
            let outcome = try await LocalImporter.importFile(at: url)
            if let index = store.shelf.firstIndex(where: { $0.id == outcome.book.id }) {
                store.shelf[index].book = outcome.book
                let entry = store.shelf.remove(at: index)
                store.shelf.insert(entry, at: 0)
            } else {
                store.shelf.insert(ShelfEntry(book: outcome.book), at: 0)
            }
            tab = .shelf
            externalAlert = outcome.message
        } catch {
            externalAlert = "\(url.lastPathComponent)：\(error.localizedDescription)"
        }
    }
}

/// 二级页标记：出现时隐藏根视图底部胶囊导航（只留页面自己的底栏），消失恢复。
/// 深度计数支持详情→阅读等多层推入；sheet 里用也无害（胶囊本就在 sheet 之下）。
struct HidesTabBarModifier: ViewModifier {
    @EnvironmentObject var store: AppStore
    func body(content: Content) -> some View {
        content
            .toolbar(.hidden, for: .tabBar)
            .onAppear { store.pushedDepth += 1 }
            .onDisappear { store.pushedDepth = max(store.pushedDepth - 1, 0) }
    }
}

extension View {
    func hidesTabBar() -> some View { modifier(HidesTabBarModifier()) }
}
