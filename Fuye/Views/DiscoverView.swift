import SwiftUI

/// 发现页：页眉（版式徽章 + 选源 + 全部分类 + 搜索 + 版式切换）+ 六版式分发。
/// 切换版式只换版式，当前书源与分类不变并记住选择；换源整套分类书单跟着换。
struct DiscoverView: View {
    @EnvironmentObject var store: AppStore
    @State private var showSourceDrawer = false
    @State private var showLayoutPicker = false
    @State private var showCategoryPanel = false
    @State private var showSearch = false
    @State private var loginSource: BookSource?

    private var layout: DiscoverLayout { store.discoverLayout }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                Group {
                    switch layout {
                    case .plain: PlainLayout()
                    case .oneBook: OneBookLayout()
                    case .mosaic: MosaicLayout()
                    case .stream: StreamLayout()
                    case .wall: PosterWallLayout()
                    case .tarot: TarotLayout()
                    }
                }
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [(layout.isDark
                                  ? Color(red: 0.13, green: 0.08, blue: 0.26)
                                  : Yueli.background).opacity(0.94),
                                 Color.clear],
                        startPoint: .top, endPoint: .bottom)
                        .frame(height: 118)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
                VStack(spacing: 8) {
                    header
                    subHeader
                    if let error = store.lastError, !store.discoverBooks.isEmpty {
                        errorBanner(error)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            }
            .sheet(isPresented: $showSourceDrawer) { SourceDrawerView().glassSheet() }
            .sheet(isPresented: $showLayoutPicker) { LayoutPickerView().glassSheet() }
            .sheet(isPresented: $showCategoryPanel) { CategoryPanelView().glassSheet() }
            .sheet(isPresented: $showSearch) { SearchView().glassSheet() }
            .sheet(item: $loginSource) { source in SourceLoginView(source: source).glassSheet() }
            .task {
                if store.categories.isEmpty {
                    await store.loadDiscover()
                }
            }
        }
    }

    private var header: some View {
        GlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                Text("发现")
                    .font(.system(size: 26, weight: .bold, design: .serif))
                    .foregroundStyle(layout.isDark ? .white : Yueli.ink)
                Text(layout.label)
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .yueliGlass(.capsule, tint: Yueli.accent.opacity(0.5))
                    .foregroundStyle(layout.isDark ? .white : Yueli.accent)
                Spacer()
                Button {
                    showSourceDrawer = true
                } label: {
                    HStack(spacing: 6) {
                        Text("书源").foregroundStyle(Yueli.secondary)
                        Text(store.currentSource?.bookSourceName ?? "未选择")
                            .foregroundStyle(Yueli.ink)
                            .lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption)
                            .foregroundStyle(Yueli.secondary)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .yueliGlass(.capsule, interactive: true)
                }
                .buttonStyle(.plain)
                headerIconButton("square.grid.2x2", label: "全部分类") {
                    showCategoryPanel = true
                }
                headerIconButton("magnifyingglass", label: "搜索") {
                    showSearch = true
                }
                headerIconButton(layout.icon, label: "切换版式，当前\(layout.label)") {
                    showLayoutPicker = true
                }
            }
        }
    }

    private func headerIconButton(_ icon: String, label: String,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Yueli.ink)
                .frame(width: 40, height: 40)
                .yueliGlass(.circle, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 第二行：当前源状态 + 需登录入口 + 加载提示。
    @ViewBuilder
    private var subHeader: some View {
        if let source = store.currentSource {
            HStack(spacing: 8) {
                Circle().fill(source.checkStatusColor).frame(width: 8, height: 8)
                Text(source.bookSourceName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(layout.isDark ? .white : Yueli.ink)
                    .lineLimit(1)
                if store.isLoadingDiscover {
                    ProgressView().scaleEffect(0.75)
                    Text("加载中…")
                        .font(.system(size: 12))
                        .foregroundStyle(layout.isDark ? Color.white.opacity(0.7) : Yueli.secondary)
                } else if let summary = source.checkSummaryText {
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(layout.isDark ? Color.white.opacity(0.7) : Yueli.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if source.needsLogin {
                    Button {
                        loginSource = source
                    } label: {
                        Label("书源登录", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .yueliGlass(.capsule, interactive: true)
                            .foregroundStyle(Yueli.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            Text(error)
                .font(.system(size: 13))
                .foregroundStyle(Yueli.ink)
                .lineLimit(3)
            Spacer(minLength: 0)
            Button("重试") { Task { await store.loadDiscover() } }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Yueli.accent)
            Button {
                store.lastError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Yueli.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .yueliGlass(.rounded(16))
    }
}

/// 全部分类面板：可搜分类，★常用行 + 频道与功能/榜单/题材分组。
/// 聚合源几百个分类靠它快速定位；点选切分类并关面板，版式不变。
struct CategoryPanelView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filtered: [DiscoverCategory] {
        guard !searchText.isEmpty else { return store.categories }
        return store.categories.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var groups: [(String, [DiscoverCategory])] {
        let order = ["频道与功能", "榜单", "题材"]
        return order.compactMap { group in
            let items = filtered.filter { $0.group == group }
            return items.isEmpty ? nil : (group, items)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Yueli.secondary)
                        TextField("搜分类", text: $searchText)
                            .autocorrectionDisabled()
                    }
                    .glassField()

                    if searchText.isEmpty, !store.frequentCategories.isEmpty {
                        section(title: "★ 常用", categories: store.frequentCategories)
                    }
                    if filtered.isEmpty {
                        Text(store.categories.isEmpty
                             ? "当前书源没有发现分类。"
                             : "没有匹配「\(searchText)」的分类。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                    ForEach(groups, id: \.0) { group, categories in
                        section(title: group, categories: categories)
                    }
                }
                .padding(18).padding(.bottom, 40)
            }
            .background(DawnBackground())
            .navigationTitle("全部分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func section(title: String, categories: [DiscoverCategory]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 15, weight: .bold, design: .serif))
                .foregroundStyle(Yueli.ink)
            FlowLayout(spacing: 8) {
                ForEach(categories) { cat in
                    let isSelected = store.selectedCategory == cat
                    Button {
                        dismiss()
                        Task { await store.selectCategory(cat) }
                    } label: {
                        Text(cat.name)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .yueliGlass(.capsule,
                                        tint: isSelected ? Yueli.accent : nil,
                                        interactive: true)
                            .foregroundStyle(isSelected ? .white : Yueli.ink)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// 选源底部抽屉：可搜胶囊云（状态点+类型），当前源高亮，管理入口真跳转。
/// 只列启用且有发现规则的源；换源整套分类书单跟着换。
struct SourceDrawerView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var showManage = false
    @State private var showImport = false

    private var candidates: [BookSource] {
        store.sources.filter { $0.enabled && $0.hasExplore }
            .filter {
                searchText.isEmpty
                    || $0.bookSourceName.localizedCaseInsensitiveContains(searchText)
                    || $0.group.localizedCaseInsensitiveContains(searchText)
            }
            .sorted {
                if $0.customOrder != $1.customOrder { return $0.customOrder < $1.customOrder }
                return $0.bookSourceName < $1.bookSourceName
            }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Yueli.secondary)
                    TextField("搜书源", text: $searchText)
                        .autocorrectionDisabled()
                }
                .glassField()

                if store.sources.filter(\.enabled).isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("还没有启用的书源，先添加书源。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                        Button("添加书源") { showImport = true }
                            .systemGlassButton(prominent: true)
                    }
                } else if candidates.isEmpty {
                    Text(searchText.isEmpty
                         ? "启用的书源都没有发现规则，发现页无分类可逛；可去搜索用。"
                         : "没有匹配「\(searchText)」的书源。")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                } else {
                    ScrollView {
                        FlowLayout(spacing: 8) {
                            ForEach(candidates) { source in
                                let isCurrent = store.currentSource?.id == source.id
                                Button {
                                    dismiss()
                                    Task { await store.switchSource(source) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle().fill(source.checkStatusColor)
                                            .frame(width: 7, height: 7)
                                        Text("\(source.bookSourceName) · \(source.mediaType.label)")
                                            .font(.system(size: 13, weight: .semibold))
                                            .lineLimit(1)
                                        if source.needsLogin {
                                            Image(systemName: "lock.fill")
                                                .font(.system(size: 10))
                                        }
                                    }
                                    .padding(.horizontal, 14).padding(.vertical, 9)
                                    .yueliGlass(.capsule,
                                                tint: isCurrent ? Yueli.accent : nil,
                                                interactive: true)
                                    .foregroundStyle(isCurrent ? .white : Yueli.ink)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                HStack(spacing: 16) {
                    Button {
                        showManage = true
                    } label: {
                        Label("管理全部书源", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Yueli.accent)
                    }
                    Button {
                        showImport = true
                    } label: {
                        Label("添加书源", systemImage: "plus.circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Yueli.accent)
                    }
                    Spacer()
                }
            }
            .padding(20)
            .background(DawnBackground())
            .navigationTitle("切换书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showManage) {
                NavigationStack { SourcesView() }.glassSheet()
            }
            .sheet(isPresented: $showImport) { SourceImportView().glassSheet() }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// 简易流式布局（胶囊云换行）。
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
