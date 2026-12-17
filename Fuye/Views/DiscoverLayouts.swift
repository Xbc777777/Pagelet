import SwiftUI

/// 发现页六版式。切换只换版式，当前书源与分类不变，选择由 AppStore 持久化记住。
/// 硬规则（所有版式共同遵守）：
/// - 不显示书籍总数、不显示分类数量；
/// - 单源书单里每本书不重复展示源名；
/// - 书籍状态只显示书源真实返回的 kind / latestChapter，没有就整块隐藏，绝不写死「连载」；
/// - 加载更多在下方追加，不刷新、不跳顶（见 AppStore.loadMoreDiscover）。
enum DiscoverLayout: String, Codable, CaseIterable, Identifiable {
    case plain    // 素页（默认）
    case oneBook  // 一屏一书
    case mosaic   // 混排流
    case stream   // 源流
    case wall     // 源墙
    case tarot    // 源塔罗

    var id: String { rawValue }

    var label: String {
        switch self {
        case .plain: return "素页"
        case .oneBook: return "一屏一书"
        case .mosaic: return "混排流"
        case .stream: return "源流"
        case .wall: return "源墙"
        case .tarot: return "源塔罗"
        }
    }

    var icon: String {
        switch self {
        case .plain: return "list.bullet"
        case .oneBook: return "rectangle.portrait"
        case .mosaic: return "square.grid.3x3"
        case .stream: return "waveform"
        case .wall: return "rectangle.stack"
        case .tarot: return "moon.stars.fill"
        }
    }

    var desc: String {
        switch self {
        case .plain: return "分类文字行 + 干净书单"
        case .oneBook: return "整屏一本，上滑换书"
        case .mosaic: return "分类瓷砖与书卡穿插"
        case .stream: return "流带流动，拨动切分类"
        case .wall: return "撕贴海报墙"
        case .tarot: return "深紫星轨，牌扇抽书"
        }
    }

    /// 深色底版式（页眉文字改浅色）。
    var isDark: Bool { self == .tarot }
}

// MARK: - 共享小件

/// 确定性配色（按名字取色，同一分类每次同色，不用随机 hashValue）。
enum DiscoverPalette {
    static let colors: [Color] = [
        Color(red: 0.180, green: 0.620, blue: 0.482), // 月璃绿
        Color(red: 0.780, green: 0.420, blue: 0.310), // 陶土
        Color(red: 0.360, green: 0.470, blue: 0.720), // 雾蓝
        Color(red: 0.720, green: 0.550, blue: 0.220), // 赭金
        Color(red: 0.500, green: 0.380, blue: 0.640), // 葡萄紫
        Color(red: 0.300, green: 0.580, blue: 0.600), // 青瓷
        Color(red: 0.760, green: 0.480, blue: 0.560), // 豆沙粉
        Color(red: 0.440, green: 0.520, blue: 0.300), // 苔绿
    ]

    static func color(for name: String) -> Color {
        let sum = name.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return colors[sum % colors.count]
    }
}

/// 封面图：fit = 按宽度完整显示不拉伸不裁切；fill = 填满裁切（网格/海报用）。
/// 无封面或加载失败时用书名占位，不造假图。
struct CoverArt: View {
    var book: Book
    var fit: Bool = false

    var body: some View {
        AsyncImage(url: book.coverUrl.flatMap(URL.init)) { phase in
            switch phase {
            case .success(let image):
                if fit {
                    image.resizable().scaledToFit()
                } else {
                    image.resizable().scaledToFill()
                }
            case .empty, .failure:
                placeholder
            @unknown default:
                placeholder
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [DiscoverPalette.color(for: book.title).opacity(0.75),
                                    DiscoverPalette.color(for: book.title)],
                           startPoint: .top, endPoint: .bottom)
            Text(book.title)
                .font(.system(size: 15, weight: .bold, design: .serif))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(10)
        }
        .aspectRatio(fit ? 3.0 / 4.0 : nil, contentMode: .fit)
    }
}

/// 真实状态行：kind / latestChapter 有才显示，都没有整块不出现。
struct BookMetaLine: View {
    var book: Book
    var dark: Bool = false
    var alignment: HorizontalAlignment = .leading

    private var kind: String? {
        guard let kind = book.kind?.trimmingCharacters(in: .whitespacesAndNewlines),
              !kind.isEmpty else { return nil }
        return kind
    }

    private var latest: String? {
        guard let latest = book.latestChapter?.trimmingCharacters(in: .whitespacesAndNewlines),
              !latest.isEmpty else { return nil }
        return latest
    }

    var body: some View {
        if kind != nil || latest != nil {
            VStack(alignment: alignment, spacing: 2) {
                if let kind {
                    Text(kind)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(dark ? Color(red: 0.85, green: 0.72, blue: 0.42) : Yueli.accent)
                        .lineLimit(1)
                }
                if let latest {
                    Text("最新：\(latest)")
                        .font(.system(size: 12))
                        .foregroundStyle(dark ? Color.white.opacity(0.75) : Yueli.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// 书单行（素页 / 源流共用）：封面 + 书名 + 作者 + 真实状态 + 简介，不带源名。
struct DiscoverBookRow: View {
    var book: Book

    var body: some View {
        NavigationLink { BookDetailView(book: book) } label: {
            HStack(spacing: 14) {
                CoverArt(book: book)
                    .frame(width: 62, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.title)
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundStyle(Yueli.ink)
                        .lineLimit(1)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.system(size: 13))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(1)
                    }
                    BookMetaLine(book: book)
                    if !book.intro.isEmpty {
                        Text(book.intro)
                            .font(.system(size: 13))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Yueli.secondary.opacity(0.6))
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 加载更多页脚：点击在下方追加；到底如实显示，没有书时不出现。
struct LoadMoreFooter: View {
    @EnvironmentObject var store: AppStore
    var dark: Bool = false

    var body: some View {
        if !store.discoverBooks.isEmpty {
            Group {
                if store.isLoadingMoreDiscover {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在加载…").font(.system(size: 13))
                    }
                    .foregroundStyle(dark ? Color.white.opacity(0.8) : Yueli.secondary)
                } else if store.discoverHasMore {
                    Button {
                        Task { await store.loadMoreDiscover() }
                    } label: {
                        Text("加载更多")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(dark ? Color(red: 0.92, green: 0.82, blue: 0.55) : Yueli.accent)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 9)
                            .yueliGlass(.capsule, interactive: true)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("已经到底了")
                        .font(.system(size: 12))
                        .foregroundStyle(dark ? Color.white.opacity(0.55) : Yueli.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }
}

/// 空状态：没源 / 加载中 / 该分类无书，如实区分，不拿假书填充。
struct DiscoverEmptyView: View {
    @EnvironmentObject var store: AppStore
    var dark: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            if store.isLoadingDiscover {
                ProgressView()
                Text("正在拉取书单…")
                    .font(.subheadline)
                    .foregroundStyle(dark ? Color.white.opacity(0.8) : Yueli.secondary)
            } else if store.currentSource == nil {
                Image(systemName: "books.vertical")
                    .font(.system(size: 30))
                    .foregroundStyle(dark ? Color.white.opacity(0.7) : Yueli.secondary)
                Text("还没有可用书源")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(dark ? .white : Yueli.ink)
                Text("先到「我的」添加书源，再回来逛发现。")
                    .font(.subheadline)
                    .foregroundStyle(dark ? Color.white.opacity(0.7) : Yueli.secondary)
            } else {
                Image(systemName: "tray")
                    .font(.system(size: 30))
                    .foregroundStyle(dark ? Color.white.opacity(0.7) : Yueli.secondary)
                Text("这个分类暂时没有书")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(dark ? .white : Yueli.ink)
                Text("换个分类或书源试试。")
                    .font(.subheadline)
                    .foregroundStyle(dark ? Color.white.opacity(0.7) : Yueli.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
    }
}

/// 玻璃弹幕：同分类其他书的真实书名飘过，点中跳到那本书。不造假点赞/热度。
struct DanmakuLayer: View {
    var books: [Book]
    var dark: Bool = false
    var onTap: (Book) -> Void

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                ZStack {
                    ForEach(0..<min(books.count, 10), id: \.self) { i in
                        let book = books[i]
                        let lane = i % 4
                        let speed = 26.0 + Double(i % 3) * 11.0
                        let span = Double(geo.size.width) + 300.0
                        let travelled = (t * speed + Double(i) * 173.0)
                            .truncatingRemainder(dividingBy: span)
                        Button { onTap(book) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "book.closed.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Yueli.accent)
                                Text(book.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(dark ? .white : Yueli.ink)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .yueliGlass(.capsule, interactive: true)
                        }
                        .buttonStyle(.plain)
                        .position(x: geo.size.width + 150 - CGFloat(travelled),
                                  y: 20 + CGFloat(lane) * 37)
                    }
                }
            }
        }
    }
}

/// 右侧正中间分类滚轮：上下拨动吸附切换，点按也可切。只露选中附近几个分类，不显示分类数量。
struct CategoryWheel: View {
    var categories: [DiscoverCategory]
    var selected: DiscoverCategory?
    var onSelect: (DiscoverCategory) -> Void

    @State private var lastY: CGFloat = 0
    @State private var accum: CGFloat = 0

    private var selectedIndex: Int {
        categories.firstIndex { $0 == selected } ?? 0
    }

    private var windowIndices: [Int] {
        guard !categories.isEmpty else { return [] }
        let start = min(max(0, selectedIndex - 2), max(0, categories.count - 5))
        return Array(start..<min(categories.count, start + 5))
    }

    var body: some View {
        if !categories.isEmpty {
            VStack(spacing: 2) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Yueli.secondary)
                ForEach(windowIndices, id: \.self) { i in
                    let cat = categories[i]
                    let isSelected = i == selectedIndex
                    let distance = abs(i - selectedIndex)
                    Button { onSelect(cat) } label: {
                        Text(cat.name)
                            .font(.system(size: isSelected ? 13 : 12,
                                          weight: isSelected ? .bold : .regular))
                            .foregroundStyle(isSelected ? .white : Yueli.ink)
                            .lineLimit(1)
                            .frame(width: 72, height: 32)
                            .background(isSelected ? Yueli.accent : Color.clear, in: Capsule())
                            .opacity(isSelected ? 1 : max(0.35, 1 - Double(distance) * 0.28))
                    }
                    .buttonStyle(.plain)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Yueli.secondary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 5)
            .yueliGlass(.rounded(24), interactive: true)
            .highPriorityGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        let dy = value.translation.height - lastY
                        lastY = value.translation.height
                        accum += dy
                        if accum <= -30 {
                            accum = 0
                            step(1)
                        } else if accum >= 30 {
                            accum = 0
                            step(-1)
                        }
                    }
                    .onEnded { _ in
                        lastY = 0
                        accum = 0
                    }
            )
        }
    }

    private func step(_ delta: Int) {
        let next = min(max(selectedIndex + delta, 0), categories.count - 1)
        if next != selectedIndex {
            onSelect(categories[next])
        }
    }
}

/// 版式切换面板：六版式可选，切换只换版式，书源与分类不变。
struct LayoutPickerView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("发现版式")
                .font(.system(size: 19, weight: .bold, design: .serif))
                .foregroundStyle(Yueli.ink)
            Text("切换只换样子，当前书源和分类不变。")
                .font(.subheadline)
                .foregroundStyle(Yueli.secondary)
                .padding(.bottom, 10)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(DiscoverLayout.allCases) { layout in
                    let isSelected = store.discoverLayout == layout
                    Button {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                            store.discoverLayout = layout
                        }
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Image(systemName: layout.icon)
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(isSelected ? Yueli.accent : Yueli.secondary)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Yueli.accent)
                                }
                            }
                            Text(layout.label)
                                .font(.system(size: 15, weight: .bold, design: .serif))
                                .foregroundStyle(Yueli.ink)
                            Text(layout.desc)
                                .font(.system(size: 12))
                                .foregroundStyle(Yueli.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(isSelected ? Yueli.accent.opacity(0.10) : Color.white.opacity(0.65),
                                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(isSelected ? Yueli.accent : Yueli.border,
                                        lineWidth: isSelected ? 2 : 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 素页

/// 素页（默认）：分类文字行 + 干净书单。
struct PlainLayout: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !store.categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 20) {
                            ForEach(store.categories) { cat in
                                let isSelected = store.selectedCategory == cat
                                Button {
                                    Task { await store.selectCategory(cat) }
                                } label: {
                                    VStack(spacing: 5) {
                                        Text(cat.name)
                                            .font(.system(size: 15,
                                                          weight: isSelected ? .bold : .regular))
                                            .foregroundStyle(isSelected ? Yueli.accent : Yueli.ink)
                                        Capsule()
                                            .fill(isSelected ? Yueli.accent : Color.clear)
                                            .frame(width: 18, height: 3)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                }
                if store.discoverBooks.isEmpty {
                    DiscoverEmptyView()
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(store.discoverBooks) { book in
                            DiscoverBookRow(book: book)
                            Divider().padding(.leading, 76)
                        }
                    }
                    LoadMoreFooter()
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 78)
            .padding(.bottom, 110)
        }
    }
}

// MARK: - 混排流

/// 混排流：三列，分类瓷砖与书卡全程穿插（随机 10 个瓷砖轮转，每个瓷砖跟 5 本书，
/// 加载更多后继续穿插）。点瓷砖只看该分类，再点同一瓷砖恢复原书单与滚动位置。
struct MosaicLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var tileCategories: [DiscoverCategory] = []
    @State private var focused: DiscoverCategory?
    @State private var savedCategory: DiscoverCategory?
    @State private var savedBooks: [Book] = []
    @State private var savedPage: Int = 1
    @State private var savedHasMore: Bool = true
    @State private var restoreAnchor: String?
    @State private var scrollProxy: ScrollViewProxy?

    private enum MosaicItem: Identifiable {
        case tile(DiscoverCategory, round: Int)
        case book(Book)

        var id: String {
            switch self {
            case .tile(let cat, let round): return "tile-\(round)-\(cat.id)"
            case .book(let book): return "book-\(book.id)"
            }
        }
    }

    private var items: [MosaicItem] {
        let books = store.discoverBooks
        if let focused {
            return [.tile(focused, round: 0)] + books.map { MosaicItem.book($0) }
        }
        guard !tileCategories.isEmpty else { return books.map { MosaicItem.book($0) } }
        var result: [MosaicItem] = []
        var bookIndex = 0
        var round = 0
        while bookIndex < books.count {
            result.append(.tile(tileCategories[round % tileCategories.count], round: round))
            for _ in 0..<5 where bookIndex < books.count {
                result.append(.book(books[bookIndex]))
                bookIndex += 1
            }
            round += 1
        }
        return result
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let focused {
                        HStack(spacing: 8) {
                            Text("只看「\(focused.name)」")
                                .font(.system(size: 14, weight: .bold, design: .serif))
                                .foregroundStyle(Yueli.ink)
                            Spacer()
                            Button("恢复全部") { restore() }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Yueli.accent)
                        }
                    }
                    if store.discoverBooks.isEmpty && focused == nil {
                        DiscoverEmptyView()
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14),
                                                 count: 3),
                                  spacing: 16) {
                            ForEach(items) { item in
                                cell(for: item)
                                    .id(item.id)
                            }
                        }
                        if store.discoverBooks.isEmpty {
                            DiscoverEmptyView()
                        }
                        LoadMoreFooter()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 78)
                .padding(.bottom, 110)
            }
            .onAppear {
                scrollProxy = proxy
                if tileCategories.isEmpty { refreshTiles() }
            }
        }
        .onChange(of: store.categories.map(\.id)) { _ in
            // 换源后分类整套换：瓷砖重抽，聚焦状态清掉。
            focused = nil
            savedCategory = nil
            savedBooks = []
            refreshTiles()
        }
    }

    @ViewBuilder
    private func cell(for item: MosaicItem) -> some View {
        switch item {
        case .tile(let cat, _):
            Button { tileTap(cat, anchor: item.id) } label: { tileView(cat) }
                .buttonStyle(.plain)
        case .book(let book):
            NavigationLink { BookDetailView(book: book) } label: { BookCell(book: book) }
                .buttonStyle(.plain)
        }
    }

    private func tileView(_ cat: DiscoverCategory) -> some View {
        let color = DiscoverPalette.color(for: cat.name)
        let isFocused = focused == cat
        return ZStack {
            LinearGradient(colors: [color.opacity(0.82), color],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle()
                .stroke(Color.white.opacity(0.28), lineWidth: 1.2)
                .frame(width: 86, height: 86)
                .offset(x: 34, y: -42)
            Circle()
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
                .frame(width: 54, height: 54)
                .offset(x: -36, y: 48)
            VStack(spacing: 6) {
                Image(systemName: "tag.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.white.opacity(0.85))
                Text(cat.name)
                    .font(.system(size: 16, weight: .bold, design: .serif))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                if isFocused {
                    Text("再点恢复")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.25), in: Capsule())
                } else if store.selectedCategory == cat {
                    Text("当前分类")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.9))
                }
            }
            .padding(8)
        }
        .aspectRatio(0.72, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isFocused ? Yueli.accent : Color.clear, lineWidth: 2.5)
        )
        .shadow(color: color.opacity(0.35), radius: 8, y: 4)
    }

    private func refreshTiles() {
        tileCategories = Array(store.categories.shuffled().prefix(10))
    }

    private func tileTap(_ cat: DiscoverCategory, anchor: String) {
        if focused == cat {
            restore()
            return
        }
        restoreAnchor = anchor
        if store.selectedCategory == cat {
            // 已是当前分类：只进入聚焦，不重拉。
            savedCategory = nil
            savedBooks = []
            focused = cat
        } else {
            // 存下原书单（含已加载页数），恢复时原样放回，不重拉、不丢页。
            savedCategory = store.selectedCategory
            savedBooks = store.discoverBooks
            savedPage = store.discoverPage
            savedHasMore = store.discoverHasMore
            focused = cat
            Task { await store.selectCategory(cat) }
        }
    }

    private func restore() {
        focused = nil
        if let savedCategory, !savedBooks.isEmpty {
            store.selectedCategory = savedCategory
            store.discoverBooks = savedBooks
            store.discoverPage = savedPage
            store.discoverHasMore = savedHasMore
        } else if let savedCategory {
            Task { await store.selectCategory(savedCategory) }
        }
        self.savedCategory = nil
        savedBooks = []
        if let anchor = restoreAnchor, let proxy = scrollProxy {
            // 等书单放回、瓷砖重新排布后再滚回点按处。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(anchor, anchor: .top)
                }
            }
        }
        restoreAnchor = nil
    }
}

// MARK: - 一屏一书

/// 一屏一书：整屏一本、上滑换书；封面按宽度完整显示不拉伸不裁切，
/// 下方同封面模糊渐变融合；同分类其他书作玻璃弹幕飘过可点跳；
/// 捏合进三列封面墙看分类全部书；分类滚轮在屏幕右侧正中间上下拨动吸附切换。
struct OneBookLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var index: Int = 0
    @State private var dragY: CGFloat = 0
    @State private var showWall = false

    private var books: [Book] { store.discoverBooks }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if books.isEmpty {
                    VStack {
                        Spacer()
                        DiscoverEmptyView()
                        Spacer()
                    }
                    .padding(.bottom, 80)
                } else {
                    ForEach(visibleIndices, id: \.self) { i in
                        page(book: books[i], isCurrent: i == index, geo: geo)
                            .offset(y: CGFloat(i - index) * geo.size.height + dragY)
                            .zIndex(i == index ? 1 : 0)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .overlay(alignment: .trailing) {
                CategoryWheel(categories: store.categories,
                              selected: store.selectedCategory) { cat in
                    Task { await store.selectCategory(cat) }
                }
                .padding(.trailing, 8)
            }
            .gesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in dragY = value.translation.height }
                    .onEnded { value in
                        let t = value.translation.height
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                            if t < -60 {
                                index = min(index + 1, max(books.count - 1, 0))
                            } else if t > 60 {
                                index = max(index - 1, 0)
                            }
                            dragY = 0
                        }
                    }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onEnded { value in
                        if value < 0.75 && !books.isEmpty { showWall = true }
                    }
            )
        }
        .ignoresSafeArea(edges: .bottom)
        .fullScreenCover(isPresented: $showWall) {
            CoverWallView(categoryName: store.selectedCategory?.name ?? "发现",
                          books: books,
                          selectedIndex: index) { picked in
                index = picked
            }
        }
        .onChange(of: store.selectedCategory?.id) { _ in index = 0 }
        .onChange(of: books.count) { count in
            if index >= count { index = max(0, count - 1) }
        }
        .onChange(of: index) { newIndex in
            if newIndex >= books.count - 3 {
                Task { await store.loadMoreDiscover() }
            }
        }
    }

    private var visibleIndices: [Int] {
        [index - 1, index, index + 1].filter { $0 >= 0 && $0 < books.count }
    }

    private func page(book: Book, isCurrent: Bool, geo: GeometryProxy) -> some View {
        ZStack {
            // 同封面模糊铺底 + 奶油渐变融合。
            CoverArt(book: book)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .blur(radius: 30)
                .scaleEffect(1.25)
                .overlay(
                    LinearGradient(colors: [Color.white.opacity(0.30),
                                            Yueli.background.opacity(0.72),
                                            Yueli.background.opacity(0.94)],
                                   startPoint: .top, endPoint: .bottom)
                )
            VStack(spacing: 14) {
                Spacer(minLength: 70)
                // 封面完整显示：fit 不裁切，玻璃框托住。
                CoverArt(book: book, fit: true)
                    .frame(maxWidth: geo.size.width - 170,
                           maxHeight: geo.size.height * 0.34)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(10)
                    .yueliGlass(.rounded(20))
                VStack(alignment: .leading, spacing: 6) {
                    Text(book.title)
                        .font(.system(size: 22, weight: .bold, design: .serif))
                        .foregroundStyle(Yueli.ink)
                        .lineLimit(2)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.system(size: 14))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(1)
                    }
                    BookMetaLine(book: book)
                    if !book.intro.isEmpty {
                        Text(book.intro)
                            .font(.system(size: 13))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 10) {
                        NavigationLink { BookDetailView(book: book) } label: {
                            Text("查看详情")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 9)
                                .background(Yueli.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        Button {
                            store.toggleShelf(book)
                        } label: {
                            Label(store.isOnShelf(book) ? "已在藏书" : "加入藏书",
                                  systemImage: store.isOnShelf(book) ? "checkmark" : "bookmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Yueli.ink)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .yueliGlass(.capsule, interactive: true)
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 0)
                        Button { showWall = true } label: {
                            Image(systemName: "square.grid.3x3")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Yueli.ink)
                                .frame(width: 38, height: 38)
                                .yueliGlass(.circle, interactive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("封面墙")
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .yueliGlass(.rounded(22))
                Spacer(minLength: 0)
                Text("上滑换书 · 捏合看封面墙")
                    .font(.system(size: 12))
                    .foregroundStyle(Yueli.secondary)
                    .padding(.bottom, 104)
            }
            .padding(.leading, 20)
            .padding(.trailing, 96) // 给右侧分类滚轮留位
            .overlay(alignment: .center) {
                if isCurrent {
                    // 同分类其他书的玻璃弹幕，点中跳到那本书。
                    DanmakuLayer(books: otherBooks) { target in
                        if let i = books.firstIndex(where: { $0.id == target.id }) {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                                index = i
                            }
                        }
                    }
                    .frame(height: 160)
                    .offset(y: geo.size.height * 0.06)
                }
            }
        }
        .frame(width: geo.size.width, height: geo.size.height)
    }

    private var otherBooks: [Book] {
        books.enumerated()
            .filter { $0.offset != index }
            .map { $0.element }
    }
}

/// 捏合进入的三列封面墙：当前分类全部书，点封面跳回一屏一书对应位置。
struct CoverWallView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var categoryName: String
    var books: [Book]
    var selectedIndex: Int
    var onPick: (Int) -> Void

    var body: some View {
        ZStack {
            DawnBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(categoryName)
                            .font(.system(size: 24, weight: .bold, design: .serif))
                            .foregroundStyle(Yueli.ink)
                        Spacer()
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(Yueli.ink)
                                .frame(width: 38, height: 38)
                                .yueliGlass(.circle, interactive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭")
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14),
                                             count: 3),
                              spacing: 16) {
                        ForEach(0..<books.count, id: \.self) { i in
                            Button {
                                onPick(i)
                                dismiss()
                            } label: {
                                BookCell(book: books[i])
                                    .padding(4)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(i == selectedIndex
                                                    ? Yueli.accent : Color.clear,
                                                    lineWidth: 2.5)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    LoadMoreFooter()
                }
                .padding(18)
                .padding(.bottom, 40)
            }
        }
    }
}

// MARK: - 源流

/// 源流：分类是持续流动的流带，选中带飘当前分类书名弹幕，上下拨动流带切分类；
/// 下方是选中分类的书单。
struct StreamLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var lastY: CGFloat = 0
    @State private var accum: CGFloat = 0
    @State private var danmakuBook: Book?

    private var selectedIndex: Int {
        store.categories.firstIndex { $0 == store.selectedCategory } ?? 0
    }

    /// 流带窗口：选中分类附近最多 7 条。
    private var windowCategories: [DiscoverCategory] {
        let cats = store.categories
        guard cats.count > 7 else { return cats }
        let start = min(max(0, selectedIndex - 3), cats.count - 7)
        return Array(cats[start..<(start + 7)])
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.categories.isEmpty {
                    DiscoverEmptyView()
                } else {
                    ribbonArea
                        .frame(height: 320)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(store.selectedCategory?.name ?? "")
                            .font(.system(size: 19, weight: .bold, design: .serif))
                            .foregroundStyle(Yueli.ink)
                        Text("上下拨动流带切分类")
                            .font(.system(size: 12))
                            .foregroundStyle(Yueli.secondary)
                        Spacer()
                    }
                    if store.discoverBooks.isEmpty {
                        DiscoverEmptyView()
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(store.discoverBooks) { book in
                                DiscoverBookRow(book: book)
                                Divider().padding(.leading, 76)
                            }
                        }
                        LoadMoreFooter()
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 78)
            .padding(.bottom, 110)
        }
        .navigationDestination(isPresented: Binding(get: { danmakuBook != nil }, set: { if !$0 { danmakuBook = nil } })) { if let book = danmakuBook { BookDetailView(book: book) } }
    }

    private var ribbonArea: some View {
        GeometryReader { geo in
            let cats = windowCategories
            let height = geo.size.height
            let spacing = height / CGFloat(max(cats.count, 1) + 1)
            ZStack {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    Canvas { ctx, size in
                        for (i, cat) in cats.enumerated() {
                            let isSelected = cat == store.selectedCategory
                            let baseY = spacing * CGFloat(i + 1)
                            let amp: CGFloat = isSelected ? 15 : 9
                            let color = isSelected
                                ? Yueli.accent
                                : DiscoverPalette.color(for: cat.name).opacity(0.38)
                            var path = Path()
                            var x: CGFloat = 0
                            while x <= size.width {
                                let y = baseY + CGFloat(sin(Double(x) / 90.0 + t * 1.6
                                                            + Double(i) * 1.3)) * amp
                                if x == 0 {
                                    path.move(to: CGPoint(x: x, y: y))
                                } else {
                                    path.addLine(to: CGPoint(x: x, y: y))
                                }
                                x += 8
                            }
                            ctx.stroke(path,
                                       with: .color(color),
                                       style: StrokeStyle(lineWidth: isSelected ? 3.5 : 1.6,
                                                          lineCap: .round))
                            // 沿流带流动的光点。
                            for k in 0..<5 {
                                let speed = 34.0 + Double(i) * 6.0
                                let span = Double(size.width) + 40.0
                                let travelled = (t * speed + Double(k) * span / 5.0)
                                    .truncatingRemainder(dividingBy: span)
                                let dotX = CGFloat(travelled) - 20
                                let dotY = baseY + CGFloat(sin(Double(dotX) / 90.0 + t * 1.6
                                                               + Double(i) * 1.3)) * amp
                                let r: CGFloat = isSelected ? 3.6 : 2.2
                                ctx.fill(Path(ellipseIn: CGRect(x: dotX - r, y: dotY - r,
                                                                width: r * 2, height: r * 2)),
                                         with: .color(color.opacity(0.85)))
                            }
                        }
                    }
                }
                // 分类名贴在各自流带左端，点按切换。
                ForEach(0..<cats.count, id: \.self) { i in
                    let cat = cats[i]
                    let isSelected = cat == store.selectedCategory
                    Button {
                        Task { await store.selectCategory(cat) }
                    } label: {
                        Text(cat.name)
                            .font(.system(size: isSelected ? 15 : 13,
                                          weight: isSelected ? .bold : .regular,
                                          design: .serif))
                            .foregroundStyle(isSelected ? Yueli.accent : Yueli.secondary)
                            .lineLimit(1)
                            .frame(width: 104, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: 60, y: spacing * CGFloat(i + 1))
                }
                // 选中带飘书名弹幕（真实书名），点中进详情。
                if let selected = store.selectedCategory,
                   let selOffset = cats.firstIndex(of: selected) {
                    DanmakuLayer(books: store.discoverBooks) { book in
                        danmakuBook = book
                    }
                    .frame(height: 150)
                    .padding(.leading, 108)
                    .position(x: geo.size.width / 2,
                              y: spacing * CGFloat(selOffset + 1))
                }
            }
        }
        .background(Color.white.opacity(0.38),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Yueli.border, lineWidth: 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .highPriorityGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    let dy = value.translation.height - lastY
                    lastY = value.translation.height
                    accum += dy
                    if accum <= -36 {
                        accum = 0
                        stepCategory(1)
                    } else if accum >= 36 {
                        accum = 0
                        stepCategory(-1)
                    }
                }
                .onEnded { _ in
                    lastY = 0
                    accum = 0
                }
        )
    }

    private func stepCategory(_ delta: Int) {
        let cats = store.categories
        guard !cats.isEmpty else { return }
        let next = min(max(selectedIndex + delta, 0), cats.count - 1)
        if next != selectedIndex {
            Task { await store.selectCategory(cats[next]) }
        }
    }
}

// MARK: - 源墙

/// 撕贴海报的撕边形状（底边锯齿）。
struct TornShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - 5))
        var x = rect.maxX
        var up = false
        while x > rect.minX {
            x = max(rect.minX, x - 13)
            path.addLine(to: CGPoint(x: x, y: up ? rect.maxY - 5 : rect.maxY))
            up.toggle()
        }
        path.closeSubpath()
        return path
    }
}

/// 源墙：海报墙。分类作撕贴海报，选中最大展开带封面，点其他切换；
/// 上半部压缩，下方书单多露。
struct PosterWallLayout: View {
    @EnvironmentObject var store: AppStore

    private var selected: DiscoverCategory? { store.selectedCategory }

    private var others: [DiscoverCategory] {
        store.categories.filter { $0 != selected }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.categories.isEmpty {
                    DiscoverEmptyView()
                } else {
                    posterWall
                    if store.discoverBooks.isEmpty {
                        DiscoverEmptyView()
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14),
                                                 count: 3),
                                  spacing: 16) {
                            ForEach(store.discoverBooks) { book in
                                NavigationLink { BookDetailView(book: book) } label: {
                                    BookCell(book: book)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        LoadMoreFooter()
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 78)
            .padding(.bottom, 110)
        }
    }

    private var posterWall: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                if let selected {
                    selectedPoster(selected)
                        .frame(maxWidth: .infinity)
                        .frame(height: 238)
                }
                VStack(spacing: 10) {
                    ForEach(0..<min(others.count, 3), id: \.self) { i in
                        poster(others[i], rotation: i % 2 == 0 ? 1.6 : -1.8)
                            .frame(width: 102, height: 72)
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(0..<store.categories.count, id: \.self) { i in
                        poster(store.categories[i],
                               rotation: Double(i % 5 - 2) * 1.4,
                               highlighted: store.categories[i] == selected)
                            .frame(width: 84, height: 104)
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 4)
            }
        }
    }

    /// 选中海报：最大展开，带当前分类第一本书的真实封面。
    private func selectedPoster(_ cat: DiscoverCategory) -> some View {
        let color = DiscoverPalette.color(for: cat.name)
        return ZStack(alignment: .bottomLeading) {
            color
            if let first = store.discoverBooks.first {
                CoverArt(book: first)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .opacity(0.92)
            }
            LinearGradient(colors: [Color.clear, Color.black.opacity(0.55)],
                           startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 4) {
                Text(cat.name)
                    .font(.system(size: 27, weight: .bold, design: .serif))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if let first = store.discoverBooks.first {
                    Text(first.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.9))
                        .lineLimit(1)
                }
            }
            .padding(14)
        }
        .clipShape(TornShape())
        .overlay(alignment: .topLeading) { tape.offset(x: 26, y: -7) }
        .shadow(color: Color.black.opacity(0.18), radius: 10, y: 5)
    }

    private func poster(_ cat: DiscoverCategory, rotation: Double,
                        highlighted: Bool = false) -> some View {
        let color = DiscoverPalette.color(for: cat.name)
        return Button {
            Task { await store.selectCategory(cat) }
        } label: {
            ZStack {
                LinearGradient(colors: [color.opacity(0.85), color],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle()
                    .stroke(Color.white.opacity(0.25), lineWidth: 1.2)
                    .frame(width: 64, height: 64)
                    .offset(x: 26, y: -30)
                VStack(spacing: 4) {
                    Text(cat.name)
                        .font(.system(size: 15, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    if highlighted {
                        Text("当前")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.3), in: Capsule())
                    }
                }
                .padding(7)
            }
            .clipShape(TornShape())
            .overlay(alignment: .top) { tape.scaleEffect(0.72).offset(y: -6) }
            .overlay(
                TornShape().stroke(highlighted ? Yueli.accent : Color.clear, lineWidth: 2.5)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .rotationEffect(.degrees(rotation))
    }

    /// 胶带条。
    private var tape: some View {
        Rectangle()
            .fill(Color.white.opacity(0.45))
            .frame(width: 56, height: 16)
            .rotationEffect(.degrees(-5))
    }
}

// MARK: - 源塔罗

/// 源塔罗：深紫天鹅绒星轨背景，牌扇左右滑动、选中牌始终居中翻开露封面，
/// 侧牌金纹牌背无字。
struct TarotLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var index: Int = 0
    @State private var dragX: CGFloat = 0
    @State private var detailBook: Book?

    private var books: [Book] { store.discoverBooks }
    private var current: Book? {
        books.indices.contains(index) ? books[index] : nil
    }

    private let gold = Color(red: 0.85, green: 0.72, blue: 0.42)
    private let cream = Color(red: 0.96, green: 0.92, blue: 0.83)

    var body: some View {
        ZStack {
            tarotBackground
            ScrollView(showsIndicators: false) {
            VStack(spacing: 12) {
                categoryChips
                    .padding(.top, 78)
                if books.isEmpty {
                    Spacer()
                    DiscoverEmptyView(dark: true)
                    Spacer()
                } else {
                    cardFan
                        .frame(height: 310)
                    if let current {
                        VStack(spacing: 5) {
                            Text(current.title)
                                .font(.system(size: 20, weight: .bold, design: .serif))
                                .foregroundStyle(cream)
                                .lineLimit(1)
                            if !current.author.isEmpty {
                                Text(current.author)
                                    .font(.system(size: 13))
                                    .foregroundStyle(gold)
                                    .lineLimit(1)
                            }
                            BookMetaLine(book: current, dark: true, alignment: .center)
                            if !current.intro.isEmpty {
                                Text(current.intro)
                                    .font(.system(size: 13))
                                    .foregroundStyle(cream.opacity(0.78))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                    .padding(.horizontal, 34)
                            }
                        }
                    }
                    LoadMoreFooter(dark: true)
                    Text("左右滑动抽牌 · 点中央牌看详情")
                        .font(.system(size: 12))
                        .foregroundStyle(cream.opacity(0.55))
                    Spacer(minLength: 0)
                }
            }
            .padding(.bottom, 104)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .navigationDestination(isPresented: Binding(get: { detailBook != nil }, set: { if !$0 { detailBook = nil } })) { if let book = detailBook { BookDetailView(book: book) } }
        .onChange(of: store.selectedCategory?.id) { _ in index = 0 }
        .onChange(of: books.count) { count in
            if index >= count { index = max(0, count - 1) }
        }
        .onChange(of: index) { newIndex in
            if newIndex >= books.count - 3 {
                Task { await store.loadMoreDiscover() }
            }
        }
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) {
                ForEach(store.categories) { cat in
                    let isSelected = store.selectedCategory == cat
                    Button {
                        Task { await store.selectCategory(cat) }
                    } label: {
                        Text(cat.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected
                                             ? Color(red: 0.16, green: 0.10, blue: 0.28)
                                             : cream)
                            .padding(.horizontal, 15)
                            .padding(.vertical, 7)
                            .background(isSelected ? gold : Color.white.opacity(0.13),
                                        in: Capsule())
                            .overlay(Capsule().stroke(gold.opacity(0.55), lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
        }
    }

    private var cardFan: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(visibleIndices, id: \.self) { i in
                    let offset = i - index
                    card(book: books[i], offset: offset, isSelected: offset == 0)
                        .position(x: geo.size.width / 2 + CGFloat(offset) * 66 + dragX,
                                  y: geo.size.height / 2 + CGFloat(abs(offset)) * 17)
                        .rotationEffect(.degrees(Double(offset) * 8))
                        .rotation3DEffect(.degrees(Double(offset) * -14),
                                          axis: (x: 0, y: 1, z: 0),
                                          perspective: 0.45)
                        .scaleEffect(offset == 0 ? 1 : 0.92 - CGFloat(abs(offset)) * 0.03)
                        .zIndex(Double(10 - abs(offset)))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 18)
                    .onChanged { value in dragX = value.translation.width * 0.55 }
                    .onEnded { value in
                        let t = value.translation.width
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                            if t < -44 {
                                index = min(index + 1, max(books.count - 1, 0))
                            } else if t > 44 {
                                index = max(index - 1, 0)
                            }
                            dragX = 0
                        }
                    }
            )
            .animation(.spring(response: 0.45, dampingFraction: 0.82), value: index)
        }
    }

    private var visibleIndices: [Int] {
        (index - 3...index + 3).filter { $0 >= 0 && $0 < books.count }
    }

    @ViewBuilder
    private func card(book: Book, offset: Int, isSelected: Bool) -> some View {
        if isSelected {
            // 选中牌翻开：封面 + 书名/作者/真实状态，金边。
            Button { detailBook = book } label: {
                ZStack(alignment: .bottomLeading) {
                    CoverArt(book: book)
                        .frame(width: 154, height: 232)
                        .clipped()
                    LinearGradient(colors: [Color.clear, Color.black.opacity(0.62)],
                                   startPoint: .center, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(book.title)
                            .font(.system(size: 15, weight: .bold, design: .serif))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if !book.author.isEmpty {
                            Text(book.author)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.85))
                                .lineLimit(1)
                        }
                    }
                    .padding(11)
                }
                .frame(width: 154, height: 232)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(gold, lineWidth: 2)
                )
                .shadow(color: gold.opacity(0.45), radius: 16, y: 6)
            }
            .buttonStyle(.plain)
        } else {
            // 侧牌：金纹牌背，无字。点按抽到中央。
            Button {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                    index += offset
                }
            } label: {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.23, green: 0.14, blue: 0.42),
                                            Color(red: 0.13, green: 0.08, blue: 0.28)],
                                   startPoint: .top, endPoint: .bottom)
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(gold.opacity(0.8), lineWidth: 1.2)
                        .padding(8)
                    Circle()
                        .stroke(gold.opacity(0.65), lineWidth: 1)
                        .frame(width: 92, height: 92)
                    Circle()
                        .stroke(gold.opacity(0.4), lineWidth: 0.8)
                        .frame(width: 66, height: 66)
                    Image(systemName: "moon.stars.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(gold)
                    Image(systemName: "sparkle")
                        .font(.system(size: 12))
                        .foregroundStyle(gold.opacity(0.8))
                        .offset(x: -46, y: -84)
                    Image(systemName: "sparkle")
                        .font(.system(size: 12))
                        .foregroundStyle(gold.opacity(0.8))
                        .offset(x: 46, y: 84)
                }
                .frame(width: 154, height: 232)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(gold.opacity(0.7), lineWidth: 1.2)
                )
                .shadow(color: Color.black.opacity(0.4), radius: 10, y: 5)
            }
            .buttonStyle(.plain)
        }
    }

    /// 深紫天鹅绒 + 星点 + 金色星轨。
    private var tarotBackground: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.09, blue: 0.31),
                                    Color(red: 0.10, green: 0.06, blue: 0.22),
                                    Color(red: 0.07, green: 0.04, blue: 0.16)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Color(red: 0.42, green: 0.26, blue: 0.66).opacity(0.55),
                                    Color.clear],
                           center: .center, startRadius: 20, endRadius: 340)
            Canvas { ctx, size in
                // 确定性星点（线性同余），不闪烁抢戏。
                var seed: UInt64 = 88172645463325252
                func next() -> Double {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    return Double(seed >> 33) / Double(UInt64(1) << 31)
                }
                for _ in 0..<120 {
                    let x = next() * size.width
                    let y = next() * size.height
                    let r = 0.7 + next() * 1.5
                    let alpha = 0.25 + next() * 0.65
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r,
                                                    width: r * 2, height: r * 2)),
                             with: .color(Color.white.opacity(alpha)))
                }
            }
            Ellipse()
                .stroke(gold.opacity(0.35),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 7]))
                .frame(width: 540, height: 210)
                .rotationEffect(.degrees(-17))
                .offset(y: -90)
            Ellipse()
                .stroke(gold.opacity(0.20),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 9]))
                .frame(width: 660, height: 270)
                .rotationEffect(.degrees(11))
                .offset(y: 40)
        }
        .ignoresSafeArea()
    }
}
