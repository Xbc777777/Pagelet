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
        .accentColor, .orange, .blue, .purple,
        .pink, .indigo, .teal, .brown,
    ]

    static func color(for name: String) -> Color {
        let sum = name.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return colors[sum % colors.count]
    }
}

/// 封面图：fit = 按宽度完整显示不拉伸不裁切；fill = 填满裁切（网格/海报用）。
/// 带书源 Referer 请求头加载（防盗链封面），支持本地文件与 data URI；
/// 无封面或加载失败时用书名占位，不造假图。
struct CoverArt: View {
    var book: Book
    var fit: Bool = false
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fit ? .fit : .fill)
            } else {
                placeholder
            }
        }
        .task(id: book.coverUrl) { await load() }
    }

    private func load() async {
        image = nil
        guard let cover = book.coverUrl, !cover.isEmpty else { return }
        if cover.hasPrefix("file://"), let path = URL(string: cover)?.path {
            image = LocalImageLoader.image(atPath: path, maxPixel: 900)
            return
        }
        if cover.hasPrefix("data:"), let comma = cover.firstIndex(of: ","),
           let data = Data(base64Encoded: String(cover[cover.index(after: comma)...])) {
            image = UIImage(data: data)
            return
        }
        guard let url = URL(string: cover) else { return }
        if let cached = CoverCache.shared.image(for: cover) {
            image = cached
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // 防盗链：Referer 用书源站根，UA 用移动 Safari。
        if let source = URL(string: book.sourceUrl), let host = source.host {
            request.setValue("\(source.scheme ?? "https")://\(host)/",
                             forHTTPHeaderField: "Referer")
        }
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        if let (data, _) = try? await URLSession.shared.data(for: request),
           let loaded = UIImage(data: data) {
            CoverCache.shared.store(loaded, for: cover)
            image = loaded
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

/// 封面内存缓存，避免滚动反复拉图。
final class CoverCache {
    static let shared = CoverCache()
    private let cache = NSCache<NSString, UIImage>()
    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func store(_ image: UIImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

/// 真实状态行：状态（完本/连载只认 kind 明确写的）/ 最新章 / 字数 / 更新时间，
/// 有才显示，都没有整块不出现，绝不写死「连载」。
struct BookMetaLine: View {
    var book: Book
    var dark: Bool = false
    var alignment: HorizontalAlignment = .leading

    private var status: String? {
        guard let kind = book.kind else { return nil }
        if kind.contains("完本") || kind.contains("完结") || kind.contains("已完") {
            return "完本"
        }
        if kind.contains("连载") || kind.contains("更新中") {
            return "连载"
        }
        return nil
    }

    private var kindText: String? {
        guard let kind = book.kind?.trimmingCharacters(in: .whitespacesAndNewlines),
              !kind.isEmpty else { return nil }
        return kind
    }

    private func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    var body: some View {
        let latest = clean(book.latestChapter)
        let words = clean(book.wordCount)
        let updated = clean(book.updateTime)
        if status != nil || kindText != nil || latest != nil || words != nil || updated != nil {
            VStack(alignment: alignment, spacing: 2) {
                HStack(spacing: 6) {
                    if let status {
                        Text(status)
                            .font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background((dark ? Color(red: 0.85, green: 0.72, blue: 0.42)
                                              : Yueli.accent).opacity(0.16), in: Capsule())
                            .foregroundStyle(dark ? Color(red: 0.85, green: 0.72, blue: 0.42)
                                                  : Yueli.accent)
                    }
                    if let kindText, kindText != status {
                        Text(kindText)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(dark ? Color(red: 0.85, green: 0.72, blue: 0.42)
                                                  : Yueli.accent)
                            .lineLimit(1)
                    }
                    if let words {
                        Text(words)
                            .font(.system(size: 12))
                            .foregroundStyle(dark ? Color.white.opacity(0.7) : Yueli.secondary)
                            .lineLimit(1)
                    }
                }
                if let latest {
                    Text("最新：\(latest)")
                        .font(.system(size: 12))
                        .foregroundStyle(dark ? Color.white.opacity(0.75) : Yueli.secondary)
                        .lineLimit(1)
                }
                if let updated {
                    Text("更新于 \(updated)")
                        .font(.system(size: 11))
                        .foregroundStyle(dark ? Color.white.opacity(0.6) : Yueli.secondary)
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

/// 空状态：加载中 / 没源 / 加载失败 / 该分类无书，如实区分并给恢复动作，
/// 不拿假书填充。
struct DiscoverEmptyView: View {
    @EnvironmentObject var store: AppStore
    var dark: Bool = false
    @State private var showImport = false
    @State private var showSearch = false

    private var mainColor: Color { dark ? .white : Yueli.ink }
    private var subColor: Color { dark ? Color.white.opacity(0.7) : Yueli.secondary }

    var body: some View {
        VStack(spacing: 10) {
            if store.isLoadingDiscover {
                ProgressView()
                Text("正在拉取\(store.selectedCategory.map { "「\($0.name)」" } ?? "")书单…")
                    .font(.subheadline).foregroundStyle(subColor)
            } else if store.currentSource == nil {
                Image(systemName: "books.vertical")
                    .font(.system(size: 30)).foregroundStyle(subColor)
                Text("还没有可用书源")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(mainColor)
                Text("添加书源后就能逛发现，导入先检测勾选。")
                    .font(.subheadline).foregroundStyle(subColor)
                Button("添加书源") { showImport = true }
                    .systemGlassButton(prominent: true)
            } else if let error = store.lastError {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 30)).foregroundStyle(subColor)
                Text("书单加载失败")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(mainColor)
                Text(error)
                    .font(.subheadline).foregroundStyle(subColor)
                    .multilineTextAlignment(.center).lineLimit(3)
                HStack(spacing: 10) {
                    Button("重试") { Task { await store.loadDiscover() } }
                        .systemGlassButton(prominent: true)
                    Button("去搜索") { showSearch = true }
                        .systemGlassButton()
                }
            } else {
                Image(systemName: "tray")
                    .font(.system(size: 30)).foregroundStyle(subColor)
                Text("这个分类暂时没有书")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(mainColor)
                Text("换个分类或书源试试。")
                    .font(.subheadline).foregroundStyle(subColor)
                HStack(spacing: 10) {
                    Button("重试") { Task { await store.loadDiscover() } }
                        .systemGlassButton(prominent: true)
                    Button("去搜索") { showSearch = true }
                        .systemGlassButton()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .sheet(isPresented: $showImport) { SourceImportView().glassSheet() }
        .sheet(isPresented: $showSearch) { SearchView().glassSheet() }
    }
}

/// 玻璃弹幕：同分类其他书的真实书名飘过，点中跳到那本书。不造假点赞/热度。
struct DanmakuLayer: View {
    var books: [Book]
    var dark: Bool = false
    /// 按住暂停（方便点选），由宿主长按控制。
    var paused: Bool = false
    var onTap: (Book) -> Void

    @State private var frozenAt: Date?

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = (paused ? (frozenAt ?? context.date) : context.date).timeIntervalSinceReferenceDate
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
                                CoverArt(book: book)
                                    .frame(width: 16, height: 22)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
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
        .onChange(of: paused) { isPaused in
            frozenAt = isPaused ? Date() : nil
        }
    }
}

/// 右侧正中间分类滚轮：上下拨动跟手偏移，松手吸附停稳后才切分类
/// （连拨不逐格重拉）；点邻项直接切。只露选中附近几个，不显示分类数量。
struct CategoryWheel: View {
    var categories: [DiscoverCategory]
    var selected: DiscoverCategory?
    var onSelect: (DiscoverCategory) -> Void

    @State private var dragOffset: CGFloat = 0

    private var selectedIndex: Int {
        categories.firstIndex { $0 == selected } ?? 0
    }

    /// 拖动中的预览中心（不触发切分类）。
    private var previewIndex: Int {
        let steps = Int((-dragOffset / 34).rounded())
        return min(max(selectedIndex + steps, 0), max(categories.count - 1, 0))
    }

    private var windowIndices: [Int] {
        guard !categories.isEmpty else { return [] }
        let center = dragOffset == 0 ? selectedIndex : previewIndex
        let start = min(max(0, center - 2), max(0, categories.count - 5))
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
                    let isCenter = i == (dragOffset == 0 ? selectedIndex : previewIndex)
                    let distance = abs(i - previewIndex)
                    Button { onSelect(cat) } label: {
                        Text(cat.name)
                            .font(.system(size: isCenter ? 13 : 12,
                                          weight: isCenter ? .bold : .regular))
                            .foregroundStyle(isCenter ? .white : Yueli.ink)
                            .lineLimit(1)
                            .frame(width: 72, height: 32)
                            .background(isCenter ? Yueli.accent : Color.clear, in: Capsule())
                            .opacity(isCenter ? 1 : max(0.35, 1 - Double(distance) * 0.28))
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
            .offset(y: dragOffset * 0.18)
            .highPriorityGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in dragOffset = value.translation.height }
                    .onEnded { value in
                        // 速度加成：快拨多走几格，停稳才切一次分类。
                        let predicted = value.predictedEndTranslation.height
                        let steps = Int((-predicted / 34).rounded())
                        let next = min(max(selectedIndex + steps, 0),
                                       categories.count - 1)
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            dragOffset = 0
                        }
                        if next != selectedIndex {
                            onSelect(categories[next])
                        }
                    }
            )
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

/// 素页（默认）：分类文字行（自动滚到选中）+ 干净书单，近底自动加载更多。
struct PlainLayout: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !store.categories.isEmpty {
                    ScrollViewReader { proxy in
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
                                    .id(cat.id)
                                }
                            }
                            .padding(.horizontal, 2)
                        }
                        .onAppear {
                            if let selected = store.selectedCategory {
                                proxy.scrollTo(selected.id, anchor: .center)
                            }
                        }
                        .onChange(of: store.selectedCategory?.id) { id in
                            if let id {
                                withAnimation { proxy.scrollTo(id, anchor: .center) }
                            }
                        }
                    }
                }
                if store.discoverBooks.isEmpty {
                    DiscoverEmptyView()
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(store.discoverBooks.enumerated()), id: \.element.id) { i, book in
                            DiscoverBookRow(book: book)
                                .onAppear {
                                    if i >= store.discoverBooks.count - 4 {
                                        Task { await store.loadMoreDiscover() }
                                    }
                                }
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
        // 随机 10 个瓷砖封顶、每瓷砖跟 5 本书，瓷砖用完只剩书，不轮转重复。
        var result: [MosaicItem] = []
        var bookIndex = 0
        for (round, tile) in tileCategories.enumerated() {
            guard bookIndex < books.count else { break }
            result.append(.tile(tile, round: round))
            for _ in 0..<5 where bookIndex < books.count {
                result.append(.book(books[bookIndex]))
                bookIndex += 1
            }
        }
        while bookIndex < books.count {
            result.append(.book(books[bookIndex]))
            bookIndex += 1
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
                        // 三列瀑布：条目按序轮流进列，瓷砖自然分散左/中/右，
                        // 不恒挤第一列。
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(0..<3, id: \.self) { column in
                                LazyVStack(spacing: 16) {
                                    ForEach(Array(items.enumerated())
                                                .filter { $0.offset % 3 == column },
                                            id: \.element.id) { _, item in
                                        cell(for: item)
                                            .id(item.id)
                                    }
                                }
                                .frame(maxWidth: .infinity)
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
        // 种子按分类集合固定：进出混排流/加载更多瓷砖不换，换源才重抽。
        var rng = SeededRNG(seed: store.categories.reduce(UInt64(146959)) {
            $0 &* 1099511628211 &+ UInt64($1.name.unicodeScalars.reduce(0) { $0 + Int($1.value) })
        })
        var cats = store.categories
        cats.shuffle(using: &rng)
        tileCategories = Array(cats.prefix(10))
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
    @State private var danmakuOn = true
    @State private var danmakuPaused = false
    @State private var pinchScale: CGFloat = 1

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
                            .scaleEffect(i == index ? pinchScale : 1)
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
                    .onChanged { value in
                        pinchScale = min(max(value, 0.55), 1.12)
                    }
                    .onEnded { value in
                        // 捏合跟手缩放，松手过阈值落封面墙。
                        if value < 0.78 && !books.isEmpty { showWall = true }
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            pinchScale = 1
                        }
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
                    .frame(maxWidth: geo.size.width - 140,
                           maxHeight: geo.size.height * 0.44)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(10)
                    .yueliGlass(.rounded(20))
                VStack(alignment: .leading, spacing: 6) {
                    if let cat = store.selectedCategory {
                        Text("— \(cat.name)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Yueli.accent)
                    }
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
                            Text("开始阅读")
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
                if isCurrent && danmakuOn {
                    // 同分类其他书的玻璃弹幕，点中跳到那本书；长按暂停方便点。
                    DanmakuLayer(books: otherBooks, paused: danmakuPaused) { target in
                        if let i = books.firstIndex(where: { $0.id == target.id }) {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                                index = i
                            }
                        }
                    }
                    .frame(height: 160)
                    .offset(y: geo.size.height * 0.06)
                    .onLongPressGesture(minimumDuration: 0.25) {
                        danmakuPaused.toggle()
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if isCurrent {
                    Button {
                        danmakuOn.toggle()
                    } label: {
                        Image(systemName: danmakuOn ? "text.bubble.fill" : "text.bubble")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Yueli.ink)
                            .frame(width: 38, height: 38)
                            .yueliGlass(.circle, interactive: true)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 18)
                    .padding(.top, 76)
                    .accessibilityLabel(danmakuOn ? "关闭弹幕" : "打开弹幕")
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
            ScrollViewReader { proxy in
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
                                .id(i)
                                .onAppear {
                                    if i >= books.count - 6 {
                                        Task { await store.loadMoreDiscover() }
                                    }
                                }
                            }
                        }
                        LoadMoreFooter()
                    }
                    .padding(18)
                    .padding(.bottom, 40)
                }
                .onAppear {
                    // 进墙自动滚到当前本所在行。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        proxy.scrollTo(selectedIndex, anchor: .center)
                    }
                }
            }
        }
        .simultaneousGesture(
            MagnificationGesture()
                .onEnded { value in
                    // 双指张开返回一屏一书。
                    if value > 1.35 { dismiss() }
                }
        )
    }
}

// MARK: - 源流

/// 源流：分类是持续流动的流带，选中带飘当前分类书名弹幕，上下拨动流带切分类；
/// 下方是选中分类的书单。
struct StreamLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var dragY: CGFloat = 0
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
                        // 选中流带分叉出的前 3 本书节点，下方书单跳过不重复。
                        bookNodes
                        LazyVStack(spacing: 0) {
                            ForEach(Array(store.discoverBooks.dropFirst(3).enumerated()),
                                    id: \.element.id) { i, book in
                                DiscoverBookRow(book: book)
                                    .onAppear {
                                        if i >= store.discoverBooks.count - 7 {
                                            Task { await store.loadMoreDiscover() }
                                        }
                                    }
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

    private var bookNodes: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(Array(store.discoverBooks.prefix(3))) { book in
                NavigationLink { BookDetailView(book: book) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        CoverArt(book: book)
                            .frame(height: 118)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Text(book.title)
                            .font(.system(size: 13, weight: .semibold, design: .serif))
                            .foregroundStyle(Yueli.ink).lineLimit(1)
                        if !book.author.isEmpty {
                            Text(book.author)
                                .font(.system(size: 11))
                                .foregroundStyle(Yueli.secondary).lineLimit(1)
                        }
                        BookMetaLine(book: book)
                    }
                    .padding(9)
                    .yueliGlass(.rounded(16), interactive: true)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
        }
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
                    DanmakuLayer(books: Array(store.discoverBooks.prefix(3))) { book in
                        danmakuBook = book
                    }
                    .frame(height: 44)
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
        .offset(y: dragY * 0.12)
        .highPriorityGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in dragY = value.translation.height }
                .onEnded { value in
                    // 跟手拨动，松手按速度吸附停稳后只切一次分类。
                    let steps = Int((-value.predictedEndTranslation.height / 44).rounded())
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        dragY = 0
                    }
                    if steps != 0 { stepCategory(steps) }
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
    @State private var posterBook: Book?

    private var selected: DiscoverCategory? { store.selectedCategory }

    /// 侧海报 = 选中分类的邻居（±1~±3，靠边补位），不是表头前几个。
    private var others: [DiscoverCategory] {
        let cats = store.categories
        guard let selected, let idx = cats.firstIndex(of: selected) else {
            return Array(cats.prefix(3))
        }
        var result: [DiscoverCategory] = []
        for delta in [1, -1, 2, -2, 3, -3] {
            let i = idx + delta
            if cats.indices.contains(i) { result.append(cats[i]) }
            if result.count == 3 { break }
        }
        return result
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
                        // 第一本已在选中海报上，书单跳过不重复；近底自动加载。
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14),
                                                 count: 3),
                                  spacing: 16) {
                            ForEach(Array(store.discoverBooks.dropFirst().enumerated()),
                                    id: \.element.id) { i, book in
                                NavigationLink { BookDetailView(book: book) } label: {
                                    BookCell(book: book)
                                }
                                .buttonStyle(.plain)
                                .onAppear {
                                    if i >= store.discoverBooks.count - 7 {
                                        Task { await store.loadMoreDiscover() }
                                    }
                                }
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
        .navigationDestination(isPresented: Binding(get: { posterBook != nil }, set: { if !$0 { posterBook = nil } })) { if let book = posterBook { BookDetailView(book: book) } }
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
                    if !first.author.isEmpty {
                        Text(first.author)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
            }
            .padding(14)
        }
        .clipShape(TornShape())
        .overlay(alignment: .topLeading) { tape.offset(x: 26, y: -7) }
        .shadow(color: Color.black.opacity(0.18), radius: 10, y: 5)
        .contentShape(Rectangle())
        .onTapGesture {
            // 点选中大海报打开该分类第一本书。
            if let first = store.discoverBooks.first {
                posterBook = first
            }
        }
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

/// 源塔罗：牌扇是分类——横滑切分类、选中牌居中翻开露该分类第一本书封面；
/// 下方「塔罗揭示」两张书牌（第 2、3 本）+ 跳过前 3 本的书单。
/// 深紫天鹅绒星轨背景，侧牌金纹牌背无字。
struct TarotLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var dragX: CGFloat = 0
    @State private var detailBook: Book?

    private var categories: [DiscoverCategory] { store.categories }
    private var books: [Book] { store.discoverBooks }
    private var selectedIndex: Int {
        categories.firstIndex { $0 == store.selectedCategory } ?? 0
    }
    private var firstBook: Book? { books.first }

    private let gold = Color(red: 0.85, green: 0.72, blue: 0.42)
    private let cream = Color(red: 0.96, green: 0.92, blue: 0.83)

    var body: some View {
        ZStack {
            tarotBackground
            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    if categories.isEmpty {
                        Spacer(minLength: 120)
                        DiscoverEmptyView(dark: true)
                    } else {
                        cardFan
                            .frame(height: 330)
                            .padding(.top, 70)
                        if let cat = store.selectedCategory {
                            Text(cat.name)
                                .font(.system(size: 19, weight: .bold, design: .serif))
                                .foregroundStyle(gold)
                                .lineLimit(1)
                        }
                        if books.isEmpty {
                            DiscoverEmptyView(dark: true)
                        } else {
                            if let firstBook {
                                VStack(spacing: 5) {
                                    Text(firstBook.title)
                                        .font(.system(size: 18, weight: .bold, design: .serif))
                                        .foregroundStyle(cream)
                                        .lineLimit(1)
                                    if !firstBook.author.isEmpty {
                                        Text(firstBook.author)
                                            .font(.system(size: 13))
                                            .foregroundStyle(gold)
                                            .lineLimit(1)
                                    }
                                    BookMetaLine(book: firstBook, dark: true, alignment: .center)
                                }
                                .padding(.horizontal, 24)
                            }
                            revealCards
                            bookList
                            LoadMoreFooter(dark: true)
                            Text("左右滑动牌扇切分类 · 点中央牌看详情")
                                .font(.system(size: 12))
                                .foregroundStyle(cream.opacity(0.55))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 104)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .navigationDestination(isPresented: Binding(get: { detailBook != nil }, set: { if !$0 { detailBook = nil } })) { if let book = detailBook { BookDetailView(book: book) } }
    }

    /// 塔罗揭示：第 2、3 本书牌。
    private var revealCards: some View {
        let reveal = Array(books.dropFirst().prefix(2))
        return Group {
            if !reveal.isEmpty {
                HStack(spacing: 14) {
                    ForEach(Array(reveal.enumerated()), id: \.element.id) { i, book in
                        Button { detailBook = book } label: {
                            VStack(spacing: 6) {
                                Text(i == 0 ? "II" : "VII")
                                    .font(.system(size: 12, weight: .bold, design: .serif))
                                    .foregroundStyle(gold)
                                CoverArt(book: book)
                                    .frame(width: 86, height: 118)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(gold.opacity(0.7), lineWidth: 1.2)
                                    )
                                Text(book.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(cream)
                                    .lineLimit(1)
                                    .frame(width: 104)
                            }
                            .padding(10)
                            .background(Color.white.opacity(0.07),
                                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(gold.opacity(0.35), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    /// 书单：跳过牌扇/揭示已露的前 3 本。
    private var bookList: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(books.dropFirst(3).enumerated()), id: \.element.id) { i, book in
                Button { detailBook = book } label: {
                    HStack(spacing: 12) {
                        CoverArt(book: book)
                            .frame(width: 44, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.title)
                                .font(.system(size: 15, weight: .semibold, design: .serif))
                                .foregroundStyle(cream).lineLimit(1)
                            if !book.author.isEmpty {
                                Text(book.author)
                                    .font(.system(size: 12))
                                    .foregroundStyle(cream.opacity(0.7)).lineLimit(1)
                            }
                            BookMetaLine(book: book, dark: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onAppear {
                    if i >= books.count - 7 {
                        Task { await store.loadMoreDiscover() }
                    }
                }
                Divider().background(gold.opacity(0.25)).padding(.leading, 56)
            }
        }
        .padding(.horizontal, 20)
    }

    private var cardFan: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(visibleIndices, id: \.self) { i in
                    let offset = i - selectedIndex
                    card(category: categories[i], offset: offset, isSelected: offset == 0)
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
                        // 速度吸附：快滑可连过多个分类，停稳只切一次。
                        let steps = Int((-value.predictedEndTranslation.width / 72).rounded())
                        let next = min(max(selectedIndex + steps, 0),
                                       categories.count - 1)
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                            dragX = 0
                        }
                        if next != selectedIndex {
                            Task { await store.selectCategory(categories[next]) }
                        }
                    }
            )
            .animation(.spring(response: 0.45, dampingFraction: 0.82), value: selectedIndex)
        }
    }

    private var visibleIndices: [Int] {
        (selectedIndex - 4...selectedIndex + 4)
            .filter { $0 >= 0 && $0 < categories.count }
    }

    @ViewBuilder
    private func card(category: DiscoverCategory, offset: Int, isSelected: Bool) -> some View {
        if isSelected {
            // 选中牌翻开：该分类第一本书封面 + 分类名，金边。点进详情。
            Button {
                if let firstBook { detailBook = firstBook }
            } label: {
                ZStack(alignment: .bottomLeading) {
                    if let firstBook {
                        CoverArt(book: firstBook)
                            .frame(width: 154, height: 232)
                            .clipped()
                    } else {
                        LinearGradient(colors: [Color(red: 0.23, green: 0.14, blue: 0.42),
                                                Color(red: 0.13, green: 0.08, blue: 0.28)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(width: 154, height: 232)
                    }
                    LinearGradient(colors: [Color.clear, Color.black.opacity(0.62)],
                                   startPoint: .center, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(category.name)
                            .font(.system(size: 16, weight: .bold, design: .serif))
                            .foregroundStyle(gold)
                            .lineLimit(2)
                        if let firstBook {
                            Text(firstBook.title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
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
            // 侧牌：金纹牌背 + 分类名。点按滑到中央切分类。
            Button {
                Task { await store.selectCategory(category) }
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
                    VStack(spacing: 8) {
                        Image(systemName: "moon.stars.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(gold)
                        Text(category.name)
                            .font(.system(size: 13, weight: .bold, design: .serif))
                            .foregroundStyle(cream)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 14)
                    }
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


/// 确定性随机（混排瓷砖种子固定用）。
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 88172645463325252 : seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 11
    }
}
