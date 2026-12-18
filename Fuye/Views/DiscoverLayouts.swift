import SwiftUI
import ImageIO

/// 发现页五版式（排布骨架各异，主题与首页/藏书/我的共用同一套）：
/// 素页文字分类行 / 一屏一书整屏封面 / 混排流三列瓷砖 /
/// 源流发光溪流带 / 源塔罗星轨牌扇。
/// 所有底色/卡面/文字/强调色一律取 Yueli（系统原生色或当前主题包），
/// 版式不再自带深色骨架或独立配色；真实封面图本身的颜色不受影响。
/// 切换只换版式，当前书源与分类不变，选择由 AppStore 持久化记住。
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
    case tarot    // 源塔罗

    var id: String { rawValue }

    var label: String {
        switch self {
        case .plain: return "素页"
        case .oneBook: return "一屏一书"
        case .mosaic: return "混排流"
        case .stream: return "源流"
        case .tarot: return "源塔罗"
        }
    }

    var icon: String {
        switch self {
        case .plain: return "list.bullet"
        case .oneBook: return "rectangle.portrait"
        case .mosaic: return "square.grid.3x3"
        case .stream: return "waveform"
        case .tarot: return "moon.stars.fill"
        }
    }

    var desc: String {
        switch self {
        case .plain: return "朴素清爽"
        case .oneBook: return "全屏沉浸"
        case .mosaic: return "分类与书混排"
        case .stream: return "数据溪流"
        case .tarot: return "塔罗牌扇"
        }
    }

    /// 强调色与其它三页共用同一主题，不再各版式一个色。
    var accent: Color { Yueli.accent }

    /// 页眉下方是否显示源名行（Flutter hideSourceLine：一屏一书/混排流/源流隐藏）。
    var showsSourceLine: Bool {
        switch self {
        case .plain, .tarot: return true
        case .oneBook, .mosaic, .stream: return false
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

// MARK: - 共享小件

/// 书源真实连载/完结状态：kind 明确写了才有，否则 nil 整块不显示。
func discoverStatusLabel(_ book: Book) -> String? {
    guard let kind = book.kind else { return nil }
    if kind.contains("完本") || kind.contains("完结") || kind.contains("已完") {
        return "完本"
    }
    if kind.contains("连载") { return "连载" }
    return nil
}

/// 章节 · 更新时间（无则退到真实状态），卡下信息行共用（Flutter _chapterLine）。
func discoverChapterLine(_ book: Book) -> String {
    var parts: [String] = []
    if let latest = book.latestChapter?.trimmingCharacters(in: .whitespaces),
       !latest.isEmpty { parts.append(latest) }
    if let updated = book.updateTime?.trimmingCharacters(in: .whitespaces),
       !updated.isEmpty { parts.append(updated) }
    return parts.isEmpty ? (discoverStatusLabel(book) ?? "") : parts.joined(separator: " · ")
}

/// 封面来源解析（移植 Flutter 版 cover_url.dart resolveCoverSource）：
/// trim/去引号、Legado 选项后缀 `url,{"headers":{...}}` 拆头、
/// `//host` 补 https、相对路径用 bookUrl/sourceUrl 补全、空格编码、
/// data/file 归类。旧实现直接 URL(string: coverUrl) 请求，
/// 相对路径与带选项后缀的封面必然失败、只剩占位。
enum CoverResolver {
    enum Kind { case none, network, file, data }
    struct Source {
        var kind: Kind
        var value: String
        var headers: [String: String] = [:]
    }

    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
        + "Mobile/15E148 Safari/604.1"

    static func resolve(book: Book) -> Source {
        var raw = stripQuotes(book.coverUrl?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? "")
        if raw.isEmpty { return Source(kind: .none, value: "") }

        var optionHeaders: [String: String] = [:]
        if let optionAt = requestOptionIndex(raw) {
            let optionJSON = String(raw[raw.index(after: optionAt)...])
                .trimmingCharacters(in: .whitespaces)
            raw = stripQuotes(String(raw[..<optionAt])
                .trimmingCharacters(in: .whitespaces))
            if let data = optionJSON.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data),
               let dict = decoded as? [String: Any] {
                if let method = dict["method"] as? String,
                   method.uppercased() != "GET" {
                    return Source(kind: .none, value: "")
                }
                optionHeaders = stringMap(dict["headers"])
            }
            if raw.isEmpty { return Source(kind: .none, value: "") }
        }

        let lower = raw.lowercased()
        if lower.hasPrefix("data:image/") {
            return Source(kind: .data, value: raw)
        }
        if lower.hasPrefix("file://") {
            guard let path = URL(string: raw)?.path, !path.isEmpty else {
                return Source(kind: .none, value: "")
            }
            return Source(kind: .file, value: path)
        }

        var candidate = raw
        if candidate.hasPrefix("//") { candidate = "https:" + candidate }
        let candidateLower = candidate.lowercased()
        if candidateLower.hasPrefix("http://")
            || candidateLower.hasPrefix("https://") {
            guard let url = normalize(candidate) else {
                return Source(kind: .none, value: "")
            }
            return Source(kind: .network, value: url,
                          headers: headers(book: book, extra: optionHeaders))
        }

        // 相对路径：用 bookUrl / sourceUrl 补全。
        for base in [book.bookUrl, book.sourceUrl] {
            guard let baseURL = httpURL(base),
                  let resolved = URL(string: candidate
                        .replacingOccurrences(of: " ", with: "%20"),
                        relativeTo: baseURL)?.absoluteURL,
                  let url = normalize(resolved.absoluteString) else { continue }
            return Source(kind: .network, value: url,
                          headers: headers(book: book, extra: optionHeaders))
        }
        // 补不全的按本地文件路径处理（本地书封面文件）。
        return Source(kind: .file, value: raw)
    }

    private static func headers(book: Book,
                                extra: [String: String]) -> [String: String] {
        var headers = extra
        func has(_ name: String) -> Bool {
            headers.keys.contains { $0.lowercased() == name }
        }
        if !has("user-agent") { headers["User-Agent"] = userAgent }
        if !has("referer"),
           let origin = origin(of: book.sourceUrl) ?? origin(of: book.bookUrl) {
            headers["Referer"] = origin
        }
        return headers
    }

    private static func origin(of value: String?) -> String? {
        guard let url = httpURL(value), let host = url.host else { return nil }
        return "\(url.scheme ?? "https")://\(host)/"
    }

    private static func httpURL(_ value: String?) -> URL? {
        let text = stripQuotes(value?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? "")
        guard !text.isEmpty,
              let url = URL(string: text.replacingOccurrences(of: " ", with: "%20")),
              url.scheme == "http" || url.scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private static func normalize(_ value: String) -> String? {
        guard let url = httpURL(value) else { return nil }
        return url.absoluteString
    }

    private static func stringMap(_ value: Any?) -> [String: String] {
        guard let dict = value as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, v) in dict where !(v is [String: Any]) && !(v is [Any]) {
            result[key] = "\(v)"
        }
        return result
    }

    private static func stripQuotes(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespaces)
        while result.count >= 2,
              let first = result.first, let last = result.last,
              (first == "\"" && last == "\"")
                || (first == "'" && last == "'")
                || (first == "`" && last == "`") {
            result = String(result.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    /// Legado 选项后缀逗号位置：`,{` 且后面能解析为 JSON 对象才算。
    private static func requestOptionIndex(_ value: String) -> String.Index? {
        var searchFrom = value.startIndex
        while let range = value.range(of: ",{", range: searchFrom..<value.endIndex) {
            let jsonText = String(value[value.index(after: range.lowerBound)...])
                .trimmingCharacters(in: .whitespaces)
            if let data = jsonText.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data),
               decoded is [String: Any] {
                return range.lowerBound
            }
            searchFrom = range.upperBound
        }
        return nil
    }
}

/// 封面图：fit = 按宽度完整显示不拉伸不裁切；fill = 填满裁切（网格/海报用）。
/// 带书源 Referer 请求头加载（防盗链封面），支持本地文件与 data URI；
/// 无封面或加载失败时用书名占位，不造假图。
struct CoverArt: View {
    var book: Book
    var fit: Bool = false
    /// 模糊延伸层/弹幕小图关掉占位文字，只留主题色渐变，避免大字被拉伸铺满。
    var showsPlaceholderText: Bool = true
    /// 降采样上限（像素）：列表小图传小值（如搜索行 180），
    /// 避免原图整幅解码占内存、滚动时主线程解码掉帧。
    var maxPixel: CGFloat = 900
    @State private var image: UIImage?

    init(book: Book, fit: Bool = false, showsPlaceholderText: Bool = true,
         maxPixel: CGFloat = 900) {
        self.book = book
        self.fit = fit
        self.showsPlaceholderText = showsPlaceholderText
        self.maxPixel = maxPixel
        // 缓存命中同步取图：行滚回视口不闪占位、不重复解码。
        let resolved = CoverResolver.resolve(book: book)
        if resolved.kind != .none {
            _image = State(initialValue: CoverCache.shared.image(
                for: resolved.value, maxPixel: maxPixel))
        }
    }

    var body: some View {
        Group {
            if fit {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    placeholder
                }
            } else {
                // 填满裁切：严格占满调用方给的框，图再宽/再窄都裁掉，
                // 不溢出盖住旁边格子（网格宽窄不一的根因）。
                Color.clear
                    .overlay {
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            placeholderContent
                        }
                    }
                    .clipped()
            }
        }
        .task(id: "\(book.coverUrl ?? "")|\(Int(maxPixel))") { await load() }
    }

    private func load() async {
        let source = CoverResolver.resolve(book: book)
        guard source.kind != .none else { image = nil; return }
        if let cached = CoverCache.shared.image(for: source.value,
                                                maxPixel: maxPixel) {
            image = cached
            return
        }
        image = nil
        let limit = maxPixel
        let loaded: UIImage?
        switch source.kind {
        case .none:
            loaded = nil
        case .file:
            // 本地文件降采样解码放后台，不堵主线程滚动。
            let path = source.value
            loaded = await Task.detached(priority: .userInitiated) {
                LocalImageLoader.image(atPath: path, maxPixel: limit)
            }.value
        case .data:
            if let comma = source.value.firstIndex(of: ","),
               let data = Data(base64Encoded: String(
                    source.value[source.value.index(after: comma)...])) {
                loaded = await Task.detached(priority: .userInitiated) {
                    Self.downsampled(data: data, maxPixel: limit)
                }.value
            } else {
                loaded = nil
            }
        case .network:
            loaded = await Self.fetchCover(source: source, book: book,
                                           maxPixel: limit)
        }
        if let loaded {
            CoverCache.shared.store(loaded, for: source.value, maxPixel: limit)
        }
        if !Task.isCancelled { image = loaded }
    }

    /// 网络封面：带解析出的请求头（UA/Referer/书源自定义头）；
    /// 首选 Referer 被防盗链拒时，换 bookUrl 来源再试一次、最后无 Referer，
    /// 三次都失败才回退占位，不拿错误页当封面。
    private static func fetchCover(source: CoverResolver.Source, book: Book,
                                   maxPixel: CGFloat) async -> UIImage? {
        guard let url = URL(string: source.value) else { return nil }
        var referers: [String?] = [source.headers["Referer"]]
        if let bookURL = URL(string: book.bookUrl), let host = bookURL.host {
            let bookOrigin = "\(bookURL.scheme ?? "https")://\(host)/"
            if bookOrigin != source.headers["Referer"] {
                referers.append(bookOrigin)
            }
        }
        referers.append(nil)
        for referer in referers {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            for (field, value) in source.headers where field != "Referer" {
                request.setValue(value, forHTTPHeaderField: field)
            }
            if let referer {
                request.setValue(referer, forHTTPHeaderField: "Referer")
            }
            guard let (data, response) = try? await URLSession.sourceSites.data(
                    for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty else { continue }
            let loaded = await Task.detached(priority: .userInitiated) {
                downsampled(data: data, maxPixel: maxPixel)
            }.value
            if let loaded { return loaded }
        }
        return nil
    }

    /// ImageIO 缩略图降采样：只解出 maxPixel 以内的图，不整幅解码原图。
    nonisolated private static func downsampled(data: Data, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    /// 占位双色：书名哈希选一组沉稳配色，同书恒定。
    private static func placeholderColors(for book: Book) -> [Color] {
        let palettes: [(UInt32, UInt32)] = [
            (0x3E5C50, 0x22382F), (0x5C4033, 0x38251C),
            (0x4A3B5C, 0x2C2138), (0x6B4F2A, 0x42301A),
            (0x37505C, 0x20313A), (0x5C3542, 0x382028),
            (0x4F5C35, 0x2F3820), (0x59452E, 0x362A1C),
        ]
        var hash: UInt64 = 5381
        for byte in book.title.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        let pair = palettes[Int(hash % UInt64(palettes.count))]
        return [Color(hex: pair.0), Color(hex: pair.1)]
    }

    private var placeholder: some View {
        placeholderContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
    }

    private var placeholderContent: some View {
        ZStack {
            // 无封面占位：按书名哈希的沉稳双色渐变 + 书名/作者
            // （Flutter coverStart/coverEnd 同思路），不用系统强调色，
            // 避免加载中/失败时整片刺眼的系统蓝。
            LinearGradient(colors: Self.placeholderColors(for: book),
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if showsPlaceholderText {
            VStack(spacing: 5) {
                Text(book.title)
                    .font(.system(size: 15, weight: .bold, design: .serif))
                    .multilineTextAlignment(.center)
                if !book.author.isEmpty {
                    Text(book.author)
                        .font(.system(size: 12))
                        .opacity(0.85)
                        .multilineTextAlignment(.center)
                }
            }
            .foregroundStyle(.white)
            .padding(10)
            }
        }
    }
}

/// 封面内存缓存：按 URL+降采样尺寸分键，限张数与总内存，
/// 避免滚动反复拉图/解码，也避免原图缓存无限涨。
final class CoverCache {
    static let shared = CoverCache()
    private let cache = NSCache<NSString, UIImage>()
    private init() {
        cache.countLimit = 300
        cache.totalCostLimit = 64 * 1024 * 1024
    }
    private func key(_ url: String, _ maxPixel: CGFloat) -> NSString {
        "\(url)|\(Int(maxPixel))" as NSString
    }
    func image(for url: String, maxPixel: CGFloat) -> UIImage? {
        cache.object(forKey: key(url, maxPixel))
    }
    func store(_ image: UIImage, for url: String, maxPixel: CGFloat) {
        let cost = image.cgImage.map { $0.width * $0.height * 4 } ?? 0
        cache.setObject(image, forKey: key(url, maxPixel), cost: cost)
    }
}

/// 真实状态行：状态（完本/连载只认 kind 明确写的）/ 最新章 / 字数 / 更新时间，
/// 有才显示，都没有整块不出现，绝不写死「连载」。
struct BookMetaLine: View {
    var book: Book
    var alignment: HorizontalAlignment = .leading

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
        let status = discoverStatusLabel(book)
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
                            .background(Yueli.accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(Yueli.accent)
                    }
                    if let kindText, kindText != status {
                        Text(kindText)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Yueli.accent)
                            .lineLimit(1)
                    }
                    if let words {
                        Text(words)
                            .font(.system(size: 12))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(1)
                    }
                }
                if let latest {
                    Text("最新：\(latest)")
                        .font(.system(size: 12))
                        .foregroundStyle(Yueli.secondary)
                        .lineLimit(1)
                }
                if let updated {
                    Text("更新于 \(updated)")
                        .font(.system(size: 11))
                        .foregroundStyle(Yueli.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// 书单行（源流/塔罗共用）：
/// 42 宽封面 + 书名 + 作者 + 章节行，不带源名。
struct DiscoverBookRow: View {
    var book: Book
    /// 深色场景（源流深蓝底）：白字 + 蓝灰次级（Flutter _BookRow）。
    var onDark: Bool = false
    private var titleColor: Color { onDark ? .white : Yueli.ink }
    private var subColor: Color {
        onDark ? Color(hex: 0x9FB0D0) : Yueli.secondary
    }

    var body: some View {
        NavigationLink { BookDetailView(book: book) } label: {
            HStack(spacing: 12) {
                CoverArt(book: book)
                    .frame(width: 42, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(book.title)
                        .font(.system(size: 15, weight: .semibold, design: .serif))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.system(size: 12))
                            .foregroundStyle(subColor)
                            .lineLimit(1)
                    }
                    let line = discoverChapterLine(book)
                    if !line.isEmpty {
                        Text(line)
                            .font(.system(size: 11.5))
                            .foregroundStyle(subColor)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 加载更多页脚：点击在下方追加；到底如实显示，没有书时不出现。
struct LoadMoreFooter: View {
    @EnvironmentObject var store: AppStore
    /// 深色版式不用主题色：塔罗金、源流橙（darkMain/darkSub 可传）。
    var onDark: Bool = false
    var darkMain: Color = Color(hex: 0xE8C476)
    var darkSub: Color = Color(hex: 0xB9C4DE)
    private var mainColor: Color { onDark ? darkMain : Yueli.accent }
    private var subColor: Color { onDark ? darkSub : Yueli.secondary }

    var body: some View {
        if !store.discoverBooks.isEmpty {
            Group {
                if store.isLoadingMoreDiscover {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("加载中…").font(.system(size: 13))
                    }
                    .foregroundStyle(subColor)
                } else if store.discoverHasMore {
                    Button {
                        Task { await store.loadMoreDiscover() }
                    } label: {
                        Text("加载更多")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(mainColor)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 9)
                            .overlay(Capsule().stroke(
                                mainColor.opacity(0.55),
                                lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("已经到底了")
                        .font(.system(size: 12))
                        .foregroundStyle(subColor)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }
}

/// 空状态：加载中 / 没源 / 加载失败 / 该分类无书，如实区分并给恢复动作。
struct DiscoverEmptyView: View {
    @EnvironmentObject var store: AppStore
    /// 深色版式（源塔罗深紫底）用白/浅紫配色，不用主题色。
    var onDark: Bool = false
    @State private var showImport = false
    @State private var showSearch = false

    private var mainColor: Color { onDark ? .white : Yueli.ink }
    private var subColor: Color {
        onDark ? Color(hex: 0xB9C4DE) : Yueli.secondary
    }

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
            } else if let error = store.lastError,
                      !error.contains("CancellationError") {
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

/// 玻璃弹幕：同分类其他书的真实书名以玻璃胶囊飘过，点中跳到那本书。
/// 定位由调用方以 overlay(alignment: .top) 固定在封面上部（页眉/开关下方），
/// 不用中心偏移猜位置；不造假点赞/热度。
struct DanmakuLayer: View {
    @EnvironmentObject var store: AppStore
    var books: [Book]
    var paused: Bool = false
    var onTap: (Book) -> Void

    @State private var frozenAt: Date?

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused || store.pushedDepth > 0)) { context in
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
                                CoverArt(book: book, showsPlaceholderText: false)
                                    .frame(width: 16, height: 22)
                                    .opacity(0.85)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                                Text(book.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Yueli.ink.opacity(0.85))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .frame(minHeight: 34)
                            .background(.ultraThinMaterial.opacity(0.55),
                                        in: Capsule())
                            .background(Yueli.paper.opacity(0.18), in: Capsule())
                            .overlay(Capsule().stroke(
                                Yueli.border.opacity(0.45), lineWidth: 0.8))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .position(x: geo.size.width + 150 - CGFloat(travelled),
                                  y: 19 + CGFloat(lane) * 37)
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
                            .font(.system(size: isCenter ? 16 : 12,
                                          weight: isCenter ? .heavy : .regular))
                            .foregroundStyle(Yueli.ink)
                            .lineLimit(1)
                            .frame(width: 84, height: 34)
                            .scaleEffect(isCenter ? 1.18 : 1)
                            .opacity(isCenter ? 1 : max(0.35, 1 - Double(distance) * 0.28))
                            .shadow(color: Yueli.background.opacity(0.9), radius: 6)
                            .shadow(color: Yueli.background.opacity(0.9), radius: 3)
                    }
                    .buttonStyle(.plain)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Yueli.secondary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 5)
            // 无底无边框：文字直接浮在封面上，选中靠放大+加粗区分（不用蓝色）。
            .contentShape(Rectangle())
            .offset(y: dragOffset * 0.18)
            .highPriorityGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in dragOffset = value.translation.height }
                    .onEnded { value in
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

/// 版式切换面板：与四页共用同一主题底色，六版式可选，
/// 切换只换版式，书源与分类不变。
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
                                    .foregroundStyle(layout.accent)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(layout.accent)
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
                        .background(isSelected ? layout.accent.opacity(0.16)
                                               : Yueli.paper,
                                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(isSelected ? layout.accent
                                                   : Yueli.border,
                                        lineWidth: isSelected ? 2 : 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Yueli.background)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 素页

/// 素页（默认）：共用主题底，分类一排文字标签
/// （露 10 个、选中必在其中，选中主题强调色 + 下划线），干净书单（54 宽封面 + 《书名》+ 作者 + 章节行），无书量数字。
struct PlainLayout: View {
    @EnvironmentObject var store: AppStore

    // 与其它三页共用同一主题色（系统原生或当前主题包）。
    private var ink: Color { Yueli.ink }
    private var grey: Color { Yueli.secondary }
    private var green: Color { Yueli.accent }
    private var line: Color { Yueli.border }

    /// 版式内直接露出的分类（选中必在其中），其余进全部分类面板。
    private var visibleCategories: [DiscoverCategory] {
        let cats = store.categories
        guard cats.count > 10 else { return cats }
        var head = Array(cats.prefix(10))
        if let selected = store.selectedCategory, !head.contains(selected) {
            head[9] = selected
        }
        return head
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !store.categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 26) {
                            ForEach(visibleCategories) { cat in
                                let isSelected = store.selectedCategory == cat
                                Button {
                                    Task { await store.selectCategory(cat) }
                                } label: {
                                    VStack(spacing: 4) {
                                        Text(cat.name)
                                            .font(.system(size: 16,
                                                          weight: isSelected ? .heavy : .medium))
                                            .foregroundStyle(isSelected ? green
                                                                        : Yueli.ink)
                                        Capsule()
                                            .fill(isSelected ? green : Color.clear)
                                            .frame(width: 22, height: 3)
                                    }
                                    .frame(height: 42)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                if store.discoverBooks.isEmpty {
                    DiscoverEmptyView()
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(store.discoverBooks.enumerated()),
                                id: \.element.id) { i, book in
                            plainRow(book)
                                .onAppear {
                                    if i >= store.discoverBooks.count - 4 {
                                        Task { await store.loadMoreDiscover() }
                                    }
                                }
                            Divider().background(line)
                                .padding(.horizontal, 20)
                        }
                    }
                    LoadMoreFooter()
                }
            }
            .padding(.top, 86)
            .padding(.bottom, 110)
        }
        .background(DawnBackground())
    }

    private func plainRow(_ book: Book) -> some View {
        NavigationLink { BookDetailView(book: book) } label: {
            HStack(alignment: .top, spacing: 16) {
                CoverArt(book: book)
                    .frame(width: 54, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                VStack(alignment: .leading, spacing: 5) {
                    Text("《\(book.title)》")
                        .font(.system(size: 16.5, weight: .bold, design: .serif))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.system(size: 13))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(1)
                    }
                    let chapter = discoverChapterLine(book)
                    if !chapter.isEmpty {
                        Text(chapter)
                            .font(.system(size: 12.5))
                            .foregroundStyle(grey)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 混排流

/// 混排流：共用主题底，三列，
/// 分类瓷砖与书卡全程穿插（随机 10 个瓷砖封顶、每瓷砖跟 5 本书，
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
        case book(Book, index: Int)

        var id: String {
            switch self {
            case .tile(let cat, let round): return "tile-\(round)-\(cat.id)"
            case .book(let book, _): return "book-\(book.id)"
            }
        }
    }

    private var items: [MosaicItem] {
        let books = store.discoverBooks
        if let focused {
            return [.tile(focused, round: 0)]
                + books.enumerated().map { MosaicItem.book($0.element, index: $0.offset) }
        }
        guard !tileCategories.isEmpty else {
            return books.enumerated().map { MosaicItem.book($0.element, index: $0.offset) }
        }
        var result: [MosaicItem] = []
        var bookIndex = 0
        for (round, tile) in tileCategories.enumerated() {
            guard bookIndex < books.count else { break }
            result.append(.tile(tile, round: round))
            for _ in 0..<5 where bookIndex < books.count {
                result.append(.book(books[bookIndex], index: bookIndex))
                bookIndex += 1
            }
        }
        while bookIndex < books.count {
            result.append(.book(books[bookIndex], index: bookIndex))
            bookIndex += 1
        }
        return result
    }

    /// 三列一次分好：混排周期 6 与三列整除会让瓷砖全挤左列，
    /// 每组起始列轮换一位（Flutter 同款算法）；聚焦时顺序轮列。
    private var columns: [[MosaicItem]] {
        var cols: [[MosaicItem]] = [[], [], []]
        for (offset, item) in items.enumerated() {
            let col = focused != nil ? offset % 3
                                     : (offset + offset / 6) % 3
            cols[col].append(item)
        }
        return cols
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if store.discoverBooks.isEmpty && focused == nil {
                        DiscoverEmptyView()
                    } else {
                        // 三列：混排周期 6 与三列整除会让瓷砖全挤左列，
                        // 每组起始列轮换一位（Flutter 同款算法）。
                        HStack(alignment: .top, spacing: 9) {
                            ForEach(0..<3, id: \.self) { column in
                                LazyVStack(spacing: 9) {
                                    ForEach(columns[column]) { item in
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
                .padding(.horizontal, 12)
                .padding(.top, 78)
                .padding(.bottom, 110)
            }
            .onAppear {
                scrollProxy = proxy
                if tileCategories.isEmpty { refreshTiles() }
            }
        }
        .background(DawnBackground())
        .onChange(of: store.categories.map(\.id)) { _ in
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
        case .book(let book, let index):
            NavigationLink { BookDetailView(book: book) } label: { flowBookCard(book) }
                .buttonStyle(.plain)
                .onAppear {
                    if index >= store.discoverBooks.count - 6 {
                        Task { await store.loadMoreDiscover() }
                    }
                }
        }
    }

    /// 分类瓷砖（Flutter _CategoryTile）：渐变压暗、首字大水印、右上外链箭头。
    private func tileView(_ cat: DiscoverCategory) -> some View {
        let color = Yueli.accent
        let isFocused = focused == cat
        let selected = store.selectedCategory == cat
        return ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [color, color.opacity(0.55)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(String(cat.name.prefix(1)))
                .font(.system(size: 54, weight: .heavy, design: .serif))
                .foregroundStyle(Color.white.opacity(0.16))
                .offset(x: 52, y: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.7))
                }
                Spacer(minLength: 0)
                Text(cat.name)
                    .font(.system(size: 19, weight: .heavy, design: .serif))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(isFocused ? "正在看 · 再点恢复" : "点开看看 ›")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.white.opacity(0.7))
                    .lineLimit(1)
            }
            .padding(10)
        }
        .frame(height: 100) // 定高：选中态变高会让恢复时整列错位
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(selected ? Color.white : Color.clear, lineWidth: 1.6)
        )
    }

    /// 书卡：主题卡面，封面铺满列宽，
    /// 无真实封面时占位已印书名作者，卡下只留章节行。
    private func flowBookCard(_ book: Book) -> some View {
        let hasCover = !(book.coverUrl ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            CoverArt(book: book, maxPixel: 360)
                .aspectRatio(store.effectiveMediaType(for: book) == .video ? 16.0 / 9.0 : 3.0 / 4.0, contentMode: .fit)
                .clipped()
            VStack(alignment: .leading, spacing: 3) {
                if hasCover {
                    Text(book.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Yueli.ink)
                        .lineLimit(1)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Yueli.secondary)
                            .lineLimit(1)
                    }
                }
                let line = discoverChapterLine(book)
                if !line.isEmpty {
                    Text(line)
                        .font(.system(size: hasCover ? 11 : 11.5))
                        .foregroundStyle(Yueli.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            // 定高：卡高恒定，懒栈滚动时不反复量高跳动。
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        }
        .background(Yueli.paper)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func refreshTiles() {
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
            savedCategory = nil
            savedBooks = []
            focused = cat
        } else {
            savedCategory = store.selectedCategory
            savedBooks = store.discoverBooks
            savedPage = store.discoverPage
            savedHasMore = store.discoverHasMore
            focused = cat
            Task { await store.selectCategory(cat) }
        }
        // 聚焦后瓷砖重排到列首：自动上滑到它，别停在原滚动位置
        // 看不到该分类。anchor 纵向留出页眉浮层高度。
        let tileID = "tile-0-\(cat.id)"
        if let proxy = scrollProxy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(tileID,
                                   anchor: UnitPoint(x: 0.5, y: 0.09))
                }
            }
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
            // 锚点留页眉浮层高度（.top 会把瓷砖顶到页眉底下重叠）；
            // 恢复后三列懒栈要重新布局，单次 scrollTo 估位不准，
            // 布局稳定后再无动画校正两次，位置才准。
            let target = UnitPoint(x: 0.5, y: 0.09)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(anchor, anchor: target)
                }
            }
            for delay in [0.45, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    proxy.scrollTo(anchor, anchor: target)
                }
            }
        }
        restoreAnchor = nil
    }
}

// MARK: - 一屏一书

/// 一屏一书：共用主题底整屏，封面按屏幕宽度完整显示
/// （高 = 宽×4/3，底部渐隐融入同封面模糊延伸区与主题底），信息在延伸区
/// 左下（— 分类强调色字 / 34 号衬线书名 / 作者·最新章节·更新 / 简介 /
/// 开始阅读 + 加入藏书）；上滑换书，玻璃弹幕飘同分类其他书可点跳
/// （可关）；捏合进三列封面墙；右侧分类滚轮居正中间。
struct OneBookLayout: View {
    @EnvironmentObject var store: AppStore

    @State private var index: Int = 0
    @State private var dragY: CGFloat = 0
    @State private var showWall = false
    @State private var danmakuOn = true
    @State private var pinchScale: CGFloat = 1

    private var books: [Book] { store.discoverBooks }

    /// 视频源适配：封面是横图（约 16:9），不能套小说竖封面的
    /// 宽×4/3 高框（会大面积留白、弹幕压封面）。
    private var isVideo: Bool {
        books.indices.contains(index)
            && store.effectiveMediaType(for: books[index]) == .video
    }
    private func coverHeight(_ width: CGFloat) -> CGFloat {
        isVideo ? (width - 32) * 9 / 16 : width * 4 / 3
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Yueli.background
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
            // 弹幕固定在封面上部：页眉（约 56）+ 开关行（112 起）下方，
            // 四条泳道 148 高，不再用中心偏移（原 -0.22×屏高随屏高漂移、
            // 且整屏 VStack 盖在上面抢点按）。overlay 层在页面之上可点跳。
            .overlay(alignment: .top) {
                if danmakuOn && !books.isEmpty {
                    DanmakuLayer(books: otherBooks) { target in
                        if let i = books.firstIndex(where: { $0.id == target.id }) {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                                index = i
                            }
                        }
                    }
                    .frame(height: isVideo ? 110 : 148)
                    .padding(.top, isVideo
                             ? 196 + coverHeight(geo.size.width) + 14
                             : 209)
                }
            }
            .overlay(alignment: .topLeading) {
                if !books.isEmpty {
                    Button { danmakuOn.toggle() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: danmakuOn
                                  ? "captions.bubble.fill" : "captions.bubble")
                                .font(.system(size: 13))
                            Text(danmakuOn ? "弹幕开" : "弹幕关")
                                .font(.system(size: 11))
                        }
                        .foregroundStyle(Yueli.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Yueli.paper.opacity(0.85), in: Capsule())
                        .overlay(Capsule().stroke(Yueli.border, lineWidth: 0.8))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 16)
                    .padding(.top, 171)
                }
            }
            .overlay(alignment: .bottom) {
                if !books.isEmpty {
                    Text("上滑换一本 · 捏合看全部")
                        .font(.system(size: 11))
                        .foregroundStyle(Yueli.secondary)
                        .padding(.bottom, 118)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .trailing) {
                VStack(spacing: 10) {
                    CategoryWheel(categories: store.categories,
                                  selected: store.selectedCategory) { cat in
                        Task { await store.selectCategory(cat) }
                    }
                }
                .padding(.trailing, 8)
            }
            // simultaneous：上滑换书与弹幕胶囊/开始阅读/加入藏书的点按共存，
            // 原 .gesture 会抢走子按钮的点按，弹幕点了不跳。
            // 手势隔离：右侧分类滚轮区（右缘 96pt × 垂直居中 ±140）起始的
            // 拖动只拨滚轮、不翻页——simultaneous 手势不会被滚轮的
            // highPriority 挡住，不隔离则拨滚轮时封面跟着上下滑。
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard !isWheelZone(value.startLocation, geo: geo) else {
                            dragY = 0
                            return
                        }
                        dragY = value.translation.height
                    }
                    .onEnded { value in
                        guard !isWheelZone(value.startLocation, geo: geo) else {
                            dragY = 0
                            return
                        }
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
                        if value < 0.78 && !books.isEmpty { showWall = true }
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            pinchScale = 1
                        }
                    }
            )
        }
        // 封面铺满到状态栏下：顶部不留白，页眉浮在封面上。
        .ignoresSafeArea(edges: [.top, .bottom])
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

    /// 右侧分类滚轮的手势隔离区：滚轮本体约 82 宽贴右缘、垂直居中，
    /// 取右缘 96pt、中心上下各 140pt 为界，区内拖动归滚轮独占。
    private func isWheelZone(_ point: CGPoint, geo: GeometryProxy) -> Bool {
        point.x > geo.size.width - 96
            && abs(point.y - geo.size.height / 2) < 140
    }

    private func page(book: Book, isCurrent: Bool, geo: GeometryProxy) -> some View {
        // 封面按屏幕宽度完整显示：宽 = 屏宽、高 = 宽×4/3（真实封面约 600×800），
        // fit 不拉伸不裁切；不整屏硬撑（会糊且溢出）。
        let video = store.effectiveMediaType(for: book) == .video
        let coverW = video ? geo.size.width - 32 : geo.size.width
        let coverH = video ? coverW * 9 / 16 : geo.size.width * 4 / 3
        return ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Yueli.accent.opacity(0.28), Yueli.background],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            // 下方同封面模糊渐变融合：只占封面下缘以下的延伸区，
            // 同图 fit 按宽显示后模糊，顶部渐入、底部渐出到主题底，
            // 不再整屏 fill 拉伸/裁切铺满。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                CoverArt(book: book, fit: true, showsPlaceholderText: false)
                    .frame(width: geo.size.width, height: coverH)
                    .clipped()
                    .blur(radius: 42)
                    .scaleEffect(1.25)
                    .opacity(0.45)
                    .mask(
                        LinearGradient(
                            stops: [.init(color: .clear, location: 0),
                                    .init(color: .black, location: 0.38),
                                    .init(color: .black, location: 0.78),
                                    .init(color: .clear, location: 1)],
                            startPoint: .top, endPoint: .bottom)
                    )
            }
            // 清晰封面：按宽完整显示、顶部对齐，仅最下缘 16% 渐隐与模糊层融合，
            // 封面主体不被裁切/淡掉（原三段等分渐变会把下三分之一整段淡没）。
            VStack(spacing: 0) {
                if video {
                    // 视频横图：16:9 圆角卡完整显示（fill 裁切填满卡框、
                    // 不拉伸），居中播放徽标；上方给页眉/弹幕开关留位，
                    // 弹幕泳道在卡下方，不再压封面。
                    Spacer().frame(height: 196)
                    ZStack {
                        CoverArt(book: book)
                            .frame(width: coverW, height: coverH)
                            .clipped()
                        Circle().fill(Color.black.opacity(0.38))
                            .frame(width: 56, height: 56)
                        Image(systemName: "play.fill")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: 2)
                    }
                    .frame(width: coverW, height: coverH)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Yueli.border, lineWidth: 0.8))
                    .frame(maxWidth: .infinity)
                } else {
                    CoverArt(book: book, fit: true)
                        .frame(width: geo.size.width, height: coverH, alignment: .top)
                        .clipped()
                        .mask(
                            LinearGradient(
                                stops: [.init(color: .black, location: 0),
                                        .init(color: .black, location: 0.84),
                                        .init(color: .clear, location: 1)],
                                startPoint: .top, endPoint: .bottom)
                        )
                }
                Spacer(minLength: 0)
            }
            // 底部渐隐到主题底色，信息文字用主题字色（与其它三页一致）。
            LinearGradient(
                colors: [Yueli.background.opacity(0.25), Color.clear,
                         Yueli.background.opacity(0.55), Yueli.background.opacity(0.96)],
                startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 6) {
                if let cat = store.selectedCategory {
                    Text("— \(cat.name)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Yueli.accent)
                }
                Text(book.title)
                    .font(.system(size: video ? 28 : 34, weight: .heavy, design: .serif))
                    .foregroundStyle(Yueli.ink)
                    .lineLimit(2)
                let meta = [book.author, book.latestChapter ?? "", book.updateTime ?? ""]
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Yueli.secondary)
                        .lineLimit(1)
                }
                if !book.intro.strippedHTMLText.isEmpty {
                    Text(book.intro.strippedHTMLText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Yueli.secondary)
                        .lineLimit(2)
                        .lineSpacing(4)
                }
                HStack(spacing: 10) {
                    NavigationLink { BookDetailView(book: book) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill").font(.system(size: 13))
                            Text(video ? "开始观看" : "开始阅读").font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Yueli.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button {
                        store.toggleShelf(book)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: store.isOnShelf(book)
                                  ? "bookmark.fill" : "bookmark")
                                .font(.system(size: 13))
                            Text(store.isOnShelf(book) ? "已在藏书" : "加入藏书")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundStyle(Yueli.ink)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Yueli.paper.opacity(0.85), in: Capsule())
                        .overlay(Capsule().stroke(Yueli.border, lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 8)
            }
            .padding(.leading, 20)
            .padding(.trailing, 104) // 给右侧分类滚轮留位
            .padding(.bottom, 150)
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .clipped()
    }

    private var otherBooks: [Book] {
        books.enumerated()
            .filter { $0.offset != index }
            .map { $0.element }
    }
}

/// 捏合进入的三列封面墙：当前分类全部书，当前本主题强调色描边，
/// 点封面或双指张开回一屏一书，加载更多追加。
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
                            Text("\(categoryName) · 双指张开回到一屏一书")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Yueli.ink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Yueli.paper.opacity(0.85), in: Capsule())
                                .overlay(Capsule().stroke(Yueli.border, lineWidth: 0.8))
                            Spacer()
                            Button { dismiss() } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(Yueli.ink)
                                    .frame(width: 36, height: 36)
                                    .background(Yueli.paper.opacity(0.85), in: Circle())
                                    .overlay(Circle().stroke(Yueli.border, lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭")
                        }
                        // 视频横图墙改 2 列 16:9，竖封面仍 3 列 3:4。
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                                                 count: books.first?.mediaType == .video ? 2 : 3),
                                  spacing: 14) {
                            ForEach(0..<books.count, id: \.self) { i in
                                Button {
                                    onPick(i)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        CoverArt(book: books[i])
                                            .aspectRatio(books[i].mediaType == .video ? 16.0 / 9.0 : 3.0 / 4.0, contentMode: .fit)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 8,
                                                                        style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8,
                                                                 style: .continuous)
                                                    .stroke(i == selectedIndex
                                                            ? Yueli.accent
                                                            : Color.clear,
                                                            lineWidth: 2.5))
                                        Text(books[i].title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(Yueli.ink)
                                            .lineLimit(1)
                                    }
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
                    .padding(16)
                    .padding(.bottom, 40)
                }
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        proxy.scrollTo(selectedIndex, anchor: .center)
                    }
                }
            }
        }
        .simultaneousGesture(
            MagnificationGesture()
                .onEnded { value in
                    if value > 1.35 { dismiss() }
                }
        )
    }
}

// MARK: - 源流

/// 源流：深蓝星空底（严格照 Flutter）+ 左侧书源节点，分类是多色
/// 半透明溪流带（内发光、流动粒子），白字标签写在溪流上；
/// 选中溪流最宽最亮（红橙），向右分叉连到 3 个书籍节点，
/// 选中带上飘书名弹幕；上下拨动流带吸附切分类，无面板框。
/// 下方跳过前 3 本的书单。
///
/// 几何对照 Flutter 版 _Stream/_StreamPainter（修重叠错位）：
/// - 流带间距 52（原 Swift 版 44，选中带宽 52 与邻带必然重叠）；
/// - 连续位置 pos：拨动跟手移动整组流带，松手吸附到最近分类后才切分类
///   （原版只把整组偏移 dragY×0.35、松手按预测步数跳切，带与标签错位）；
/// - 流带中心线从源节点 S 形分开到目标高度后轻波浪（原版全程水平波浪线
///   从 x=30 直穿源节点与书卡）；带宽从源节点处渐宽，选中半宽 32；
/// - 分类标签左对齐定位（居中者 left=0.27w、其余 0.40w，宽度封顶不压书卡，
///   原版中心定位 +44 长名直接压到右侧书籍节点上）；
/// - 弹幕按 Flutter 左/上定位沿选中带上缘左→右飘，层级在标签/书卡之下
///   （原版中心定位且在最上层，胶囊横压书卡与分类大字）；
/// - 书籍节点 left=0.575w、行高 68、行距 70，分叉线连到节点左缘光点。
struct StreamLayout: View {
    @EnvironmentObject var store: AppStore

    /// 流带组连续位置：整数 = 该分类居中选中；nil 时取当前选中分类。
    @State private var pos: Double?
    @State private var dragStartPos: Double?
    @State private var danmakuBook: Book?

    private let spacing: CGFloat = 52

    // Flutter _streamPalette 多色流带（蓝/绿/紫/金橙/青/粉），
    // 选中带红橙 _streamSelected；整页深蓝场景，不套系统主题色
    // （套主题单色即与 Flutter 差一大截）。
    private var palette: [Color] {
        [Color(hex: 0x4D6BFF), Color(hex: 0x12C98B), Color(hex: 0x9B4DFF),
         Color(hex: 0xFF9A1F), Color(hex: 0x18B7C9), Color(hex: 0xFF4D8D)]
    }
    private var selectedColor: Color { Color(hex: 0xFF3B1F) }
    /// 拨动方向锁定：纵向占先才拨流带，横滑不串。
    @State private var streamDragging = false
    @State private var streamDragRejected = false

    private var selectedIndex: Int {
        store.categories.firstIndex { $0 == store.selectedCategory } ?? 0
    }
    private var currentPos: Double { pos ?? Double(selectedIndex) }
    private var nearestIndex: Int {
        min(max(Int(currentPos.rounded()), 0), max(store.categories.count - 1, 0))
    }

    /// 流带窗口：居中分类 ±3，几百分类只画邻近几条。
    private var windowIndices: [Int] {
        let count = store.categories.count
        guard count > 0 else { return [] }
        return (nearestIndex - 3...nearestIndex + 3).filter { $0 >= 0 && $0 < count }
    }

    var body: some View {
        ZStack {
            streamBackground
            VStack(spacing: 0) {
                // 页眉是 DiscoverView 的顶部浮层（高约 48），
                // 流带区紧贴页眉下方，不再留一大段空顶。
                Spacer(minLength: 0).frame(height: 54)
                if store.categories.isEmpty {
                    DiscoverEmptyView(onDark: true)
                        .padding(.top, 60)
                    Spacer(minLength: 0)
                } else {
                    // 流带区固定不滚、书单独立滚动（Flutter Column +
                    // Expanded 列表）：上下拨流带只切分类，
                    // 不会把整页/分类一起带滚，手势天然隔离。
                    ribbonArea
                        .frame(height: 312)
                    if store.discoverBooks.isEmpty {
                        DiscoverEmptyView(onDark: true)
                        Spacer(minLength: 0)
                    } else {
                        ScrollView(showsIndicators: false) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(store.discoverBooks.dropFirst(3).enumerated()),
                                        id: \.element.id) { i, book in
                                    DiscoverBookRow(book: book, onDark: true)
                                        .onAppear {
                                            if i >= store.discoverBooks.count - 7 {
                                                Task { await store.loadMoreDiscover() }
                                            }
                                        }
                                    Divider()
                                        .background(Color.white.opacity(0.08))
                                        .padding(.leading, 70)
                                }
                                LoadMoreFooter(onDark: true,
                                               darkMain: Color(hex: 0xFF6B4A),
                                               darkSub: Color(hex: 0x9FB0D0))
                            }
                            .padding(.bottom, 110)
                        }
                    }
                }
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .navigationDestination(
            isPresented: Binding(get: { danmakuBook != nil },
                                 set: { if !$0 { danmakuBook = nil } })
        ) { if let book = danmakuBook { BookDetailView(book: book) } }
        // 换源/分类集变化：流带位置回到当前选中，不停在旧源的拨动位置。
        .onChange(of: store.categories.map(\.id)) { _ in pos = nil }
        .onChange(of: store.selectedCategory?.id) { _ in
            // 外部切分类（全部分类面板等）时同步居中；自己吸附切分类时
            // pos 已等于目标，不重置免得动画跳变。
            if Int(currentPos.rounded()) != selectedIndex { pos = nil }
        }
    }

    /// 深蓝径向底（Flutter _Stream 101A3D→060B1E→030510，
    /// 光心偏左上）。
    private var streamBackground: some View {
        RadialGradient(
            colors: [Color(hex: 0x101A3D), Color(hex: 0x060B1E),
                     Color(hex: 0x030510)],
            center: UnitPoint(x: 0.15, y: 0.4),
            startRadius: 40, endRadius: 620)
            .ignoresSafeArea()
    }

    // MARK: 流带区

    private var ribbonArea: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let centerY = h / 2
            let nodeTop = min(max(centerY - 104, 4), h - 212)
            ZStack {
                // 溪流带 + 分叉线（Canvas 持续流动：流线亮段与粒子左→右）。
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: store.pushedDepth > 0)) { context in
                    let flow = (context.date.timeIntervalSinceReferenceDate / 16)
                        .truncatingRemainder(dividingBy: 1)
                    Canvas { ctx, size in
                        drawStarsOrbits(ctx: ctx, size: size)
                        drawBands(ctx: ctx, size: size, centerY: centerY,
                                  flow: flow)
                        drawForks(ctx: ctx, size: size, centerY: centerY,
                                  nodeTop: nodeTop)
                    }
                }
                // 左侧书源节点（源名只在此与顶部胶囊出现）。
                sourceNode(centerY: centerY)
                // 选中带书名弹幕：层级在标签/书卡之下，飘过时被其遮住不重叠压字。
                danmaku(width: w, centerY: centerY)
                // 分类标签：左对齐写在溪流上，居中者放大，点按吸附切换。
                ForEach(windowIndices, id: \.self) { i in
                    categoryLabel(index: i, width: w, centerY: centerY)
                }
                // 选中溪流分叉出的 3 个书籍节点（无面板）。
                ForEach(0..<min(3, store.discoverBooks.count), id: \.self) { k in
                    bookNode(index: k, width: w, nodeTop: nodeTop)
                }
            }
            .frame(width: w, height: h)
            .clipped()
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        // 方向锁定：首次越过阈值定轴，纵向占先才拨流带；
                        // 横滑整段放行，不把分类拨串。
                        if !streamDragging && !streamDragRejected {
                            if abs(value.translation.height)
                                >= abs(value.translation.width) {
                                streamDragging = true
                                dragStartPos = currentPos
                            } else {
                                streamDragRejected = true
                            }
                        }
                        guard streamDragging, let start = dragStartPos
                        else { return }
                        let maxPos = Double(max(store.categories.count - 1, 0))
                        pos = min(max(start - Double(value.translation.height / spacing),
                                      0), maxPos)
                    }
                    .onEnded { value in
                        let wasDragging = streamDragging
                        streamDragging = false
                        streamDragRejected = false
                        dragStartPos = nil
                        guard wasDragging else { return }
                        var target = Int(currentPos.rounded())
                        // 甩动加一格（预测位移与实际位移差作速度代理）。
                        let fling = value.predictedEndTranslation.height
                            - value.translation.height
                        if fling < -60 { target += 1 }
                        else if fling > 60 { target -= 1 }
                        snapTo(target)
                    }
            )
        }
    }

    /// 吸附到目标分类：先动画居中，完成后才切分类拉书单（对照 Flutter
    /// _snapTo 在动画完成时 onSelectCategory），拨动中途书卡不先换。
    private func snapTo(_ target: Int) {
        let count = store.categories.count
        guard count > 0 else { return }
        let clamped = min(max(target, 0), count - 1)
        withAnimation(.easeOut(duration: 0.28)) {
            pos = Double(clamped)
        }
        guard clamped != selectedIndex else { return }
        let cat = store.categories[clamped]
        Task {
            try? await Task.sleep(nanoseconds: 290_000_000)
            // 期间又拨动离开目标则不切，避免旧吸附覆盖新拨动。
            guard Int(currentPos.rounded()) == clamped,
                  store.selectedCategory != cat else { return }
            await store.selectCategory(cat)
        }
    }

    private func yOf(_ i: Int, centerY: CGFloat) -> CGFloat {
        centerY + CGFloat(Double(i) - currentPos) * spacing
    }

    private func emphasis(_ i: Int) -> Double {
        min(max(1 - abs(Double(i) - currentPos), 0), 1)
    }

    // MARK: Canvas 绘制（对照 Flutter _StreamPainter）

    /// 溪流中心线在 x 处的 y：源节点处汇聚，S 形分开到目标高度，
    /// 之后带轻微波浪流向右缘（不走死直水平线，也不随时间上下抖）。
    private func bandCenterY(size: CGSize, x: CGFloat, targetY: CGFloat,
                             seed: Int) -> CGFloat {
        let originY = size.height / 2
        let splitX = size.width * 0.46
        if x <= splitX {
            let f = min(max((x - 38) / (splitX - 38), 0), 1)
            let s = f * f * (3 - 2 * f)
            return originY + (targetY - originY) * s
        }
        let t = (x - splitX) / (size.width - splitX)
        return targetY + CGFloat(sin(Double(t) * .pi * 1.15 + Double(seed) * 0.7))
            * 5 * t
    }

    /// 带半宽：源节点处 4，渐宽到全宽；居中选中半宽 32，其余 13–19。
    private func bandHalfWidth(size: CGSize, x: CGFloat, index: Int) -> CGFloat {
        let f = min(max((x - 38) / (size.width * 0.46 - 38), 0), 1)
        let base = 13 + CGFloat(index % 3) * 3
        let full = base + (32 - base) * CGFloat(emphasis(index))
        return 4 + (full - 4) * (f * f * (3 - 2 * f))
    }

    private func ribbonPath(size: CGSize, index: Int, targetY: CGFloat,
                            scale: CGFloat) -> Path {
        var path = Path()
        let steps = 28
        for s in 0...steps {
            let x = 38 + (size.width + 10 - 38) * CGFloat(s) / CGFloat(steps)
            let y = bandCenterY(size: size, x: x, targetY: targetY, seed: index)
                - bandHalfWidth(size: size, x: x, index: index) * scale
            if s == 0 { path.move(to: CGPoint(x: x, y: y)) }
            else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        for s in stride(from: steps, through: 0, by: -1) {
            let x = 38 + (size.width + 10 - 38) * CGFloat(s) / CGFloat(steps)
            let y = bandCenterY(size: size, x: x, targetY: targetY, seed: index)
                + bandHalfWidth(size: size, x: x, index: index) * scale
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.closeSubpath()
        return path
    }

    /// 星点 + 源节点外圈轨道弧（Flutter _StreamPainter，确定性种子）。
    private func drawStarsOrbits(ctx: GraphicsContext, size: CGSize) {
        var seed: UInt64 = 11
        func rand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(1 << 31)
        }
        for _ in 0..<150 {
            let x = rand() * Double(size.width)
            let y = rand() * Double(size.height)
            let r = rand() * 1.1 + 0.3
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r,
                                            width: r * 2, height: r * 2)),
                     with: .color(.white.opacity(0.12 + rand() * 0.55)))
        }
        let origin = CGPoint(x: 40, y: size.height / 2)
        for ring in 0..<3 {
            var arc = Path()
            arc.addArc(center: origin, radius: 44 + CGFloat(ring) * 9,
                       startAngle: .radians(.pi * (0.55 + Double(ring) * 0.22)),
                       endAngle: .radians(.pi * (0.55 + Double(ring) * 0.22)
                                           + .pi * 1.25),
                       clockwise: false)
            ctx.stroke(arc,
                       with: .color(Color(hex: 0x8FA8E8)
                           .opacity(0.35 - Double(ring) * 0.09)),
                       lineWidth: 1)
        }
    }

    private func drawBands(ctx: GraphicsContext, size: CGSize,
                           centerY: CGFloat, flow: Double) {
        // 先画非居中溪流，居中最后压在最上层。
        let order = windowIndices.filter { emphasis($0) < 0.5 }
            + windowIndices.filter { emphasis($0) >= 0.5 }
        for i in order {
            let selected = emphasis(i) > 0.5
            let color = selected ? selectedColor : palette[i % palette.count]
            let targetY = yOf(i, centerY: centerY)
            // 外发光层 + 带身 + 内芯（分层透明代替 Flutter 的 blur 遮罩）。
            ctx.fill(ribbonPath(size: size, index: i, targetY: targetY, scale: 1.35),
                     with: .color(color.opacity(selected ? 0.34 : 0.22)))
            ctx.fill(ribbonPath(size: size, index: i, targetY: targetY, scale: 1),
                     with: .linearGradient(
                        Gradient(colors: [
                            color.opacity(selected ? 0.88 : 0.58),
                            color.opacity(selected ? 0.62 : 0.38),
                            color.opacity(selected ? 0.28 : 0.10)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: size.width, y: 0)))
            ctx.fill(ribbonPath(size: size, index: i, targetY: targetY, scale: 0.55),
                     with: .color(Color.white.opacity(selected ? 0.32 : 0.18)))
            drawFlowLines(ctx: ctx, size: size, index: i, targetY: targetY,
                          selected: selected, flow: flow)
            drawParticles(ctx: ctx, size: size, index: i, targetY: targetY,
                          selected: selected, color: color, flow: flow)
        }
    }

    /// 流线：沿中心线偏移的细亮线 + 随 flow 向右流动的短亮段。
    private func drawFlowLines(ctx: GraphicsContext, size: CGSize, index: Int,
                               targetY: CGFloat, selected: Bool, flow: Double) {
        for off in [-0.62, -0.3, 0, 0.3, 0.62] as [CGFloat] {
            var line = Path()
            let steps = 28
            for s in 0...steps {
                let x = 38 + (size.width - 38) * CGFloat(s) / CGFloat(steps)
                let y = bandCenterY(size: size, x: x, targetY: targetY, seed: index)
                    + bandHalfWidth(size: size, x: x, index: index) * off
                if s == 0 { line.move(to: CGPoint(x: x, y: y)) }
                else { line.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.stroke(line,
                       with: .color(Color.white.opacity(
                        (selected ? 0.42 : 0.26) * (1 - Double(abs(off)) * 0.55))),
                       style: StrokeStyle(lineWidth: off == 0 ? 1.4 : 0.9,
                                          lineCap: .round))
            for d in 0..<4 {
                let phase = (flow * (0.55 + Double(abs(off)) * 0.3)
                             + Double(d) * 0.25 + Double(index) * 0.07)
                    .truncatingRemainder(dividingBy: 1)
                let x0 = 60 + CGFloat(phase) * (size.width - 60)
                let x1 = x0 + 26
                if x1 > size.width { continue }
                var seg = Path()
                seg.move(to: CGPoint(
                    x: x0,
                    y: bandCenterY(size: size, x: x0, targetY: targetY, seed: index)
                        + bandHalfWidth(size: size, x: x0, index: index) * off))
                seg.addLine(to: CGPoint(
                    x: x1,
                    y: bandCenterY(size: size, x: x1, targetY: targetY, seed: index)
                        + bandHalfWidth(size: size, x: x1, index: index) * off))
                ctx.stroke(seg,
                           with: .color(Color.white.opacity(
                            (selected ? 0.85 : 0.55) * (1 - Double(abs(off)) * 0.4))),
                           style: StrokeStyle(lineWidth: off == 0 ? 2.2 : 1.6,
                                              lineCap: .round))
            }
        }
    }

    /// 流动粒子光点：沿流向左→右持续移动、循环（确定性种子，不每帧随机）。
    private func drawParticles(ctx: GraphicsContext, size: CGSize, index: Int,
                               targetY: CGFloat, selected: Bool,
                               color: Color, flow: Double) {
        let count = selected ? 40 : 20
        for k in 0..<count {
            let seed = (k + index * 7) % 64
            let p0 = Double((seed * 37) % 97) / 97
            let p1 = (Double((seed * 53) % 89) / 89 - 0.5) * 1.7
            let p2 = 0.5 + Double((seed * 29) % 17) / 10
            let p3 = 0.45 + Double((seed * 41) % 55) / 100
            let p4 = 0.7 + Double((seed * 13) % 10) / 16
            let phase = (p0 + flow * p4).truncatingRemainder(dividingBy: 1)
            let x = 60 + CGFloat(phase) * (size.width - 50)
            let y = bandCenterY(size: size, x: x, targetY: targetY, seed: index)
                + CGFloat(p1) * bandHalfWidth(size: size, x: x, index: index) * 0.85
            let r = CGFloat(p2)
            ctx.fill(Path(ellipseIn: CGRect(x: x - r * 2.6, y: y - r * 2.6,
                                            width: r * 5.2, height: r * 5.2)),
                     with: .color(color.opacity(0.22)))
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r,
                                            width: r * 2, height: r * 2)),
                     with: .color(Color.white.opacity(p3)))
        }
    }

    /// 居中溪流分叉到 3 个书籍节点：细发光连接线 + 节点光点。
    private func drawForks(ctx: GraphicsContext, size: CGSize,
                           centerY: CGFloat, nodeTop: CGFloat) {
        let nodeX = size.width * 0.575
        for k in 0..<min(3, store.discoverBooks.count) {
            let nodeY = nodeTop + 34 + CGFloat(k) * 70
            var fork = Path()
            fork.move(to: CGPoint(x: size.width * 0.47, y: centerY))
            fork.addCurve(to: CGPoint(x: nodeX - 6, y: nodeY),
                          control1: CGPoint(x: size.width * 0.53, y: centerY),
                          control2: CGPoint(x: nodeX - 26, y: nodeY))
            ctx.stroke(fork, with: .color(selectedColor.opacity(0.30)),
                       style: StrokeStyle(lineWidth: 5, lineCap: .round))
            ctx.stroke(fork, with: .color(selectedColor.opacity(0.85)),
                       style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            ctx.fill(Path(ellipseIn: CGRect(x: nodeX - 13, y: nodeY - 7,
                                            width: 14, height: 14)),
                     with: .color(selectedColor.opacity(0.35)))
            ctx.fill(Path(ellipseIn: CGRect(x: nodeX - 8.6, y: nodeY - 2.6,
                                            width: 5.2, height: 5.2)),
                     with: .color(Color.white))
        }
    }

    // MARK: 节点 / 标签 / 弹幕

    private func sourceNode(centerY: CGFloat) -> some View {
        VStack(spacing: 2) {
            Text(store.currentSource?.bookSourceName ?? "书源")
                .font(.system(size: 13, weight: .heavy, design: .serif))
                .foregroundStyle(.white)
                .shadow(color: Color(hex: 0xFF9A6B), radius: 6)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text("当前书源")
                .font(.system(size: 9))
                .foregroundStyle(Color(hex: 0xC6D2EE))
        }
        .padding(.horizontal, 7)
        .frame(width: 76, height: 76)
        .background(
            RadialGradient(colors: [Color(hex: 0x2B3E7E),
                                    Color(hex: 0x0C1430),
                                    Color(hex: 0x05081A)],
                           center: UnitPoint(x: 0.35, y: 0.35),
                           startRadius: 4, endRadius: 60),
            in: Circle())
        .overlay(Circle().stroke(Color(hex: 0xFFC4A3), lineWidth: 1.6))
        .shadow(color: Color(hex: 0xFF6B4A).opacity(0.55), radius: 16)
        .shadow(color: Color(hex: 0x4D6BFF).opacity(0.4), radius: 18,
                x: -8, y: 6)
        .position(x: 40, y: centerY)
    }

    /// 选中带书名弹幕：沿选中流带上缘左→右飘（Flutter _streamDanmaku
    /// 左/上定位），点中进详情；真实书名，不造假。
    private func danmaku(width w: CGFloat, centerY: CGFloat) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: store.pushedDepth > 0)) { context in
            let flow = (context.date.timeIntervalSinceReferenceDate / 16)
                .truncatingRemainder(dividingBy: 1)
            ZStack {
                ForEach(0..<min(3, store.discoverBooks.count), id: \.self) { k in
                    let book = store.discoverBooks[k]
                    let phase = (flow * 0.9 + Double(k) * 0.36)
                        .truncatingRemainder(dividingBy: 1)
                    // Flutter: left = 104 + phase×(w-184)，
                    // top = centerY+20+sin(phase×π×1.15)×2+(k%2)×9。
                    // SwiftUI position 是中心点：按胶囊估算宽/高换算，
                    // 左缘与 Flutter 一致，飘出右缘时被区域裁切。
                    let capsuleW = min(34 + CGFloat(book.title.count) * 12, 168)
                    let left = 104 + CGFloat(phase) * (w - 184)
                    let top = centerY + 20
                        + CGFloat(sin(phase * .pi * 1.15)) * 2
                        + CGFloat(k % 2) * 9
                    Button { danmakuBook = book } label: {
                        Text("《\(book.title)》")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: 0xFFE3D6))
                            .lineLimit(1)
                            .frame(width: capsuleW - 16, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.28), in: Capsule())
                            .overlay(Capsule().stroke(
                                Color(hex: 0xFFB59A).opacity(0.45),
                                lineWidth: 0.8))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .position(x: left + capsuleW / 2, y: top + 11)
                }
            }
        }
    }

    private func categoryLabel(index i: Int, width w: CGFloat,
                               centerY: CGFloat) -> some View {
        let cat = store.categories[i]
        let isNearest = i == nearestIndex
        // 左对齐定位且宽度封顶：居中者 0.27w 起、宽 0.28w（止于书卡 0.575w 前），
        // 其余 0.40w 起、宽 0.16w，长分类名截断不压书籍节点。
        let left = isNearest ? w * 0.27 : w * 0.40
        let labelW = isNearest ? w * 0.28 : w * 0.16
        return Button { snapTo(i) } label: {
            Text(cat.name)
                .font(.system(size: isNearest ? 20 : 13,
                              weight: isNearest ? .heavy : .semibold,
                              design: .serif))
                .foregroundStyle(Color.white.opacity(
                    1 - min(abs(Double(i) - currentPos) * 0.22, 0.66)))
                .shadow(color: palette[i % palette.count].opacity(0.9),
                        radius: isNearest ? 8 : 5)
                .shadow(color: .black.opacity(0.55), radius: 3)
                .lineLimit(1)
                .frame(width: labelW, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: left + labelW / 2, y: yOf(i, centerY: centerY))
    }

    private func bookNode(index k: Int, width w: CGFloat,
                          nodeTop: CGFloat) -> some View {
        let book = store.discoverBooks[k]
        let nodeW = w * 0.425 - 8
        return NavigationLink { BookDetailView(book: book) } label: {
            HStack(spacing: 10) {
                CoverArt(book: book, showsPlaceholderText: false)
                    .frame(width: 38, height: 51)
                    .clipShape(RoundedRectangle(cornerRadius: 6,
                                                style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6,
                                              style: .continuous)
                        .stroke(Color(hex: 0xFFB59A).opacity(0.75),
                                lineWidth: 1))
                    .shadow(color: selectedColor.opacity(0.45), radius: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(book.title)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 4)
                        .lineLimit(2)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: 0xD8DEEE))
                            .lineLimit(1)
                    }
                    let sub = [store.selectedCategory?.name ?? "",
                               discoverStatusLabel(book) ?? ""]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    if !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(hex: 0xFFB59A))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(width: nodeW, height: 68, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: w * 0.575 + nodeW / 2,
                  y: nodeTop + 34 + CGFloat(k) * 70)
    }
}


// MARK: - 源塔罗

/// 源塔罗配色：严格照 Flutter 版（深紫丝绒 + 鎏金），不随现主题走——
/// 塔罗是整页深色场景，套系统主题色（蓝强调/浅底）即跑偏。
enum TarotPalette {
    static let gold = Color(hex: 0xE8C476)
    static let goldDim = Color(hex: 0xC9A24E)
    static let cream = Color(hex: 0xE4D3AC)
    static let plaqueAuthor = Color(hex: 0xD8C49A)
    static let sub = Color(hex: 0xB9C4DE)
    static let rowSub = Color(hex: 0x9FB0D0)
    static let cardTop = Color(hex: 0x341A63)
    static let cardBottom = Color(hex: 0x1D0C3E)
    static let backCenter = Color(hex: 0x4A2380)
    static let backMid = Color(hex: 0x30165C)
    static let backEdge = Color(hex: 0x1E0B40)
    static let bgTop = Color(hex: 0x2C1052)
    static let bgMid = Color(hex: 0x200A42)
    static let bgBottom = Color(hex: 0x15062E)
}

/// 源塔罗：严格对照 Flutter 版 _Tarot/_TarotFan 重做（骨架+配色）。
/// 骨架与 Flutter 一致：分类名细线星芒标题、七张牌扇（选中牌 132×244
/// 居中翻开、侧牌 106×220 牌背、间距 46、转角 offset×0.085rad）、
/// 分类名在扇面下方沿弧标注（邻近 5 个）、「塔罗 ✦ 揭示」分隔、
/// 第 2/3 本揭示书牌（II/VII、微倾）、跳过前 3 本的书单。
/// 牌扇左右滑连续跟手（pos 浮点位置），松手吸附居中后才切分类；
/// 点侧牌滑到中央。配色严格照 Flutter：深紫丝绒星空底、鎏金纹样、
/// 牌面深紫渐变、铭牌白字；不套系统主题色。
/// 版式内不设全部分类/搜分类入口（与右上角分类按钮重复，已去掉）。
struct TarotLayout: View {
    @EnvironmentObject var store: AppStore

    /// 牌扇连续位置（分类下标浮点值），nil 时取当前选中分类。
    @State private var pos: Double?
    @State private var dragStartPos: Double?
    /// 牌扇横滑已锁定：期间禁用页面纵向滚动，横滑只转牌不滚页。
    @State private var fanDragging = false
    /// 本次拖动纵向占先：放行滚页，牌扇整段不跟手。
    @State private var fanDragRejected = false
    @State private var detailBook: Book?

    private let spacing: CGFloat = 46

    private var categories: [DiscoverCategory] { store.categories }
    private var books: [Book] { store.discoverBooks }

    /// 视频源适配：封面是横图（约 16:9），不能套小说竖封面的
    /// 宽×4/3 高框（会大面积留白、弹幕压封面）。
    private var isVideo: Bool {
        books.first.map { store.effectiveMediaType(for: $0) == .video } ?? false

    }
    private func coverHeight(_ width: CGFloat) -> CGFloat {
        isVideo ? (width - 32) * 9 / 16 : width * 4 / 3
    }
    private var selectedIndex: Int {
        categories.firstIndex { $0 == store.selectedCategory } ?? 0
    }
    private var currentPos: Double { pos ?? Double(selectedIndex) }
    private var frontIndex: Int {
        min(max(Int(currentPos.rounded()), 0), max(categories.count - 1, 0))
    }
    /// 只渲染选中附近窗口（前后各 4 张），几百分类也不卡。
    private var windowIndices: [Int] {
        guard !categories.isEmpty else { return [] }
        return (frontIndex - 4...frontIndex + 4)
            .filter { $0 >= 0 && $0 < categories.count }
            .sorted { abs(Double($0) - currentPos) > abs(Double($1) - currentPos) }
    }

    var body: some View {
        ZStack {
            tarotBackground
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    if categories.isEmpty {
                        Spacer(minLength: 120)
                        DiscoverEmptyView(onDark: true)
                    } else {
                        categoryTitle
                            .padding(.top, 92)
                        cardFan
                            .frame(height: 312)
                        if books.isEmpty {
                            DiscoverEmptyView(onDark: true)
                        } else {
                            revealDivider
                            revealCards
                            bookList
                            LoadMoreFooter(onDark: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 104)
            }
            // 牌扇横滑锁定时页面不滚：否则横滑的纵向分量会把整页
            // （含分类标注）一起带上移。
            .scrollDisabled(fanDragging)
        }
        .ignoresSafeArea(edges: .bottom)
        .navigationDestination(
            isPresented: Binding(get: { detailBook != nil },
                                 set: { if !$0 { detailBook = nil } })
        ) { if let book = detailBook { BookDetailView(book: book) } }
        // 换源/分类集变化：牌扇位置回到当前选中。
        .onChange(of: categories.map(\.id)) { _ in pos = nil }
        // 外部切分类（右上角全部分类面板等）：远距离直接居中，近距离平滑滑过去；
        // 自己吸附切分类时 pos 已等于目标，不重置免动画跳变。
        .onChange(of: store.selectedCategory?.id) { _ in
            guard dragStartPos == nil else { return }
            if abs(Double(selectedIndex) - currentPos) > 7 {
                pos = nil
            } else if Int(currentPos.rounded()) != selectedIndex {
                withAnimation(.easeOut(duration: 0.3)) {
                    pos = Double(selectedIndex)
                }
            }
        }
    }

    // MARK: 标题与分隔

    /// 牌扇上方分类名，两侧细线星芒（Flutter 同款排布，主题强调色）。
    private var categoryTitle: some View {
        HStack(spacing: 8) {
            tarotRule(width: 34)
            Text(store.selectedCategory?.name ?? "")
                .font(.system(size: 13, weight: .bold, design: .serif))
                .tracking(2)
                .foregroundStyle(TarotPalette.gold)
                .lineLimit(1)
            tarotRule(width: 34)
        }
        .padding(.horizontal, 36)
        .padding(.bottom, 4)
    }

    private func tarotRule(width: CGFloat?) -> some View {
        let line = LinearGradient(
            colors: [TarotPalette.gold.opacity(0), TarotPalette.gold.opacity(0.75),
                     TarotPalette.gold.opacity(0)],
            startPoint: .leading, endPoint: .trailing)
        return Group {
            if let width {
                Rectangle().fill(line).frame(width: width, height: 1)
            } else {
                Rectangle().fill(line).frame(height: 1)
            }
        }
    }

    /// 塔罗揭示分隔：细线 + 「塔 罗 ✦ 揭 示」。
    private var revealDivider: some View {
        HStack(spacing: 12) {
            tarotRule(width: nil)
            HStack(spacing: 7) {
                Text("塔 罗")
                    .font(.system(size: 12.5, weight: .bold, design: .serif))
                    .tracking(3)
                Image(systemName: "sparkles").font(.system(size: 13))
                Text("揭 示")
                    .font(.system(size: 12.5, weight: .bold, design: .serif))
                    .tracking(3)
            }
            .foregroundStyle(TarotPalette.gold)
            tarotRule(width: nil)
        }
        .padding(.horizontal, 28)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    // MARK: 牌扇

    private var cardFan: some View {
        GeometryReader { geo in
            let cx = geo.size.width / 2
            ZStack {
                ForEach(windowIndices, id: \.self) { i in
                    fanCard(index: i, cx: cx)
                }
                // 分类扇面标注：邻近 5 个，选中大字居中，沿弧下沉。
                ForEach(windowIndices.filter { abs($0 - frontIndex) <= 2 },
                        id: \.self) { i in
                    fanLabel(index: i, cx: cx)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        // 方向锁定：首次越过阈值时定轴。横向占优才转牌
                        // 并锁死页面滚动；纵向占先则整段放行滚页，
                        // 之后再横移也不抢，避免两边一起动。
                        if !fanDragging && !fanDragRejected {
                            if abs(value.translation.width)
                                >= abs(value.translation.height) {
                                fanDragging = true
                                dragStartPos = currentPos
                            } else {
                                fanDragRejected = true
                            }
                        }
                        guard fanDragging, let start = dragStartPos else { return }
                        let maxPos = Double(max(categories.count - 1, 0))
                        pos = min(max(start - Double(value.translation.width / spacing),
                                      0), maxPos)
                    }
                    .onEnded { value in
                        let wasDragging = fanDragging
                        fanDragging = false
                        fanDragRejected = false
                        dragStartPos = nil
                        guard wasDragging else { return }
                        var target = Int(currentPos.rounded())
                        // 甩动加一格（预测位移与实际位移差作速度代理）。
                        let fling = value.predictedEndTranslation.width
                            - value.translation.width
                        if fling < -120 { target += 1 }
                        else if fling > 120 { target -= 1 }
                        snapTo(target)
                    }
            )
        }
    }

    /// 吸附居中后才切分类拉书单，滑动中途正牌不先换书。
    private func snapTo(_ target: Int) {
        guard !categories.isEmpty else { return }
        let clamped = min(max(target, 0), categories.count - 1)
        withAnimation(.easeOut(duration: 0.28)) {
            pos = Double(clamped)
        }
        guard clamped != selectedIndex else { return }
        let cat = categories[clamped]
        Task {
            try? await Task.sleep(nanoseconds: 290_000_000)
            guard Int(currentPos.rounded()) == clamped,
                  store.selectedCategory != cat else { return }
            await store.selectCategory(cat)
        }
    }

    @ViewBuilder
    private func fanCard(index i: Int, cx: CGFloat) -> some View {
        let offset = Double(i) - currentPos
        let dist = abs(offset)
        let isFront = i == frontIndex
        // 靠近中心时牌放大、转正、上移，连续过渡不跳变（Flutter 同款公式）。
        let t = min(max(1 - dist, 0), 1)
        let scale = isFront ? 0.86 + 0.14 * t : 1.0
        let height: CGFloat = isFront ? 244 : 220
        Button {
            if isFront {
                if let first = books.first { detailBook = first }
            } else {
                snapTo(i)
            }
        } label: {
            if isFront {
                frontCard
            } else {
                backCard
            }
        }
        .buttonStyle(.plain)
        .scaleEffect(scale)
        .rotationEffect(.radians(min(max(offset, -4), 4) * 0.085))
        .position(x: cx + CGFloat(offset) * spacing,
                  y: 2 + CGFloat(1 - t) * 24 + CGFloat(min(dist, 4)) * 7 + height / 2)
        .zIndex(10 - dist)
        .accessibilityLabel(isFront
                            ? (books.first.map { "当前分类第一本书《\($0.title)》" } ?? categories[i].name)
                            : categories[i].name)
    }

    private func fanLabel(index i: Int, cx: CGFloat) -> some View {
        let offset = Double(i) - currentPos
        let isFront = i == frontIndex
        return Button {
            if !isFront { snapTo(i) }
        } label: {
            VStack(spacing: 2) {
                Text(categories[i].name)
                    .font(.system(size: isFront ? 16.5 : 11.5,
                                  weight: isFront ? .heavy : .semibold,
                                  design: .serif))
                    .foregroundStyle(isFront ? TarotPalette.gold : TarotPalette.cream)
                    .shadow(color: .black.opacity(0.85), radius: 6)
                    .lineLimit(1)
                Rectangle()
                    .fill(TarotPalette.gold.opacity(isFront ? 0.9 : 0.45))
                    .frame(width: isFront ? 44 : 22, height: 1)
            }
            .frame(width: isFront ? 150 : 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rotationEffect(.radians(min(max(offset, -4), 4) * 0.06))
        .position(x: cx + CGFloat(offset) * spacing,
                  y: 252 + CGFloat(min(abs(offset), 2)) * 15 + 14)
        .zIndex(20)
    }

    // MARK: 正牌 / 牌背 / 揭示牌

    /// 中间翻开的牌：III 罗马数字、封面内嵌牌框、底部铭牌书名作者。
    private var frontCard: some View {
        tarotCardFace(numeral: "III", book: books.first,
                      emptyTitle: store.selectedCategory?.name ?? "",
                      emptyAuthor: store.currentSource?.bookSourceName ?? "",
                      titleSize: 14.5)
            .frame(width: 132, height: 244)
            .shadow(color: TarotPalette.gold.opacity(0.45), radius: 26, y: 0)
            .shadow(color: Color.black.opacity(0.55), radius: 18, y: 10)
    }

    /// 揭示书牌：第 2、3 本，II/VII，微倾对照（Flutter ±0.018rad）。
    private var revealCards: some View {
        let reveal = Array(books.dropFirst().prefix(2))
        return Group {
            if !reveal.isEmpty {
                HStack(alignment: .top, spacing: 22) {
                    ForEach(Array(reveal.enumerated()), id: \.element.id) { i, book in
                        Button { detailBook = book } label: {
                            tarotCardFace(numeral: i == 0 ? "II" : "VII",
                                          book: book, emptyTitle: "", emptyAuthor: "",
                                          titleSize: 13)
                                .aspectRatio(0.68, contentMode: .fit)
                        }
                        .buttonStyle(.plain)
                        .rotationEffect(.radians(i == 0 ? -0.018 : 0.018))
                    }
                    if reveal.count == 1 { Spacer(minLength: 0) }
                }
                .padding(.horizontal, 34)
                .padding(.bottom, 14)
            }
        }
    }

    /// 塔罗牌面共用：主题卡面渐变 + 双线牌框四角菱形 + 罗马数字 +
    /// 内嵌封面（描边圆角）+ 铭牌。无书时月亮空牌面。
    private func tarotCardFace(numeral: String, book: Book?,
                               emptyTitle: String, emptyAuthor: String,
                               titleSize: CGFloat) -> some View {
        ZStack {
            LinearGradient(colors: [TarotPalette.cardTop, TarotPalette.cardBottom],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 4) {
                romanNumeral(numeral)
                Group {
                    if let book {
                        CoverArt(book: book, maxPixel: 480)
                    } else {
                        ZStack {
                            RadialGradient(colors: [TarotPalette.backCenter,
                                                    TarotPalette.cardBottom],
                                           center: UnitPoint(x: 0.5, y: 0.35),
                                           startRadius: 4, endRadius: 130)
                            Image(systemName: "moon.fill")
                                .font(.system(size: 42))
                                .foregroundStyle(TarotPalette.gold)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(TarotPalette.gold.opacity(0.75), lineWidth: 0.9))
                plaque(title: book.map { "《\($0.title)》" } ?? emptyTitle,
                       author: book?.author ?? emptyAuthor,
                       titleSize: titleSize)
            }
            .padding(.horizontal, 7)
            .padding(.top, 5)
            .padding(.bottom, 7)
            tarotFrame(alpha: 0.5)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
            .stroke(TarotPalette.gold, lineWidth: 1.6))
    }

    private func romanNumeral(_ numeral: String) -> some View {
        HStack(spacing: 6) {
            Rectangle().fill(TarotPalette.gold.opacity(0.6)).frame(width: 16, height: 0.7)
            Text(numeral)
                .font(.system(size: 9.5, weight: .bold, design: .serif))
                .tracking(1.5)
                .foregroundStyle(TarotPalette.gold)
            Rectangle().fill(TarotPalette.gold.opacity(0.6)).frame(width: 16, height: 0.7)
        }
    }

    private func plaque(title: String, author: String,
                        titleSize: CGFloat) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: titleSize, weight: .heavy, design: .serif))
                .foregroundStyle(Color.white)
                .lineLimit(1)
            if !author.isEmpty {
                HStack(spacing: 6) {
                    Rectangle().fill(TarotPalette.gold.opacity(0.55))
                        .frame(width: 14, height: 0.7)
                    Text(author)
                        .font(.system(size: 10.5))
                        .foregroundStyle(TarotPalette.plaqueAuthor)
                        .lineLimit(1)
                    Rectangle().fill(TarotPalette.gold.opacity(0.55))
                        .frame(width: 14, height: 0.7)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// 双线牌框 + 四角菱形（Flutter _TarotFramePainter，主题强调色）。
    private func tarotFrame(alpha: Double) -> some View {
        Canvas { ctx, size in
            let outer = Path(roundedRect: CGRect(x: 4.5, y: 4.5,
                                                 width: size.width - 9,
                                                 height: size.height - 9),
                             cornerRadius: 9)
            ctx.stroke(outer, with: .color(TarotPalette.gold.opacity(alpha)),
                       lineWidth: 0.8)
            let inner = Path(roundedRect: CGRect(x: 8, y: 8,
                                                 width: size.width - 16,
                                                 height: size.height - 16),
                             cornerRadius: 7)
            ctx.stroke(inner, with: .color(TarotPalette.gold.opacity(alpha * 0.6)),
                       lineWidth: 0.5)
            for c in [CGPoint(x: 4.5, y: 4.5),
                      CGPoint(x: size.width - 4.5, y: 4.5),
                      CGPoint(x: 4.5, y: size.height - 4.5),
                      CGPoint(x: size.width - 4.5, y: size.height - 4.5)] {
                ctx.fill(Self.diamond(center: c, rx: 3.2, ry: 3.2),
                         with: .color(TarotPalette.gold.opacity(alpha + 0.2)))
            }
        }
    }

    /// 牌背：主题卡面 + 双线框 + 角部圆点 + 两侧菱形列 +
    /// 日月纹章（上）/ 眼睛纹章（中）/ 小月纹章（下）+ 星点，无字。
    private var backCard: some View {
        ZStack {
            RadialGradient(colors: [TarotPalette.backCenter,
                                    TarotPalette.backMid,
                                    TarotPalette.backEdge],
                           center: UnitPoint(x: 0.5, y: 0.45),
                           startRadius: 6, endRadius: 150)
            Canvas { ctx, size in
                Self.drawBackPattern(ctx: &ctx, size: size)
            }
        }
        .frame(width: 106, height: 220)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(TarotPalette.goldDim, lineWidth: 1.2))
        .shadow(color: Color.black.opacity(0.55), radius: 16, y: 8)
    }

    private static func diamond(center c: CGPoint, rx: CGFloat, ry: CGFloat) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: c.x, y: c.y - ry))
        p.addLine(to: CGPoint(x: c.x + rx, y: c.y))
        p.addLine(to: CGPoint(x: c.x, y: c.y + ry))
        p.addLine(to: CGPoint(x: c.x - rx, y: c.y))
        p.closeSubpath()
        return p
    }

    private static func sparkle(center c: CGPoint, r: CGFloat) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: c.x, y: c.y - r))
        p.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: c)
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: c)
        p.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: c)
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: c)
        p.closeSubpath()
        return p
    }

    private static func hash(_ i: Int) -> Double {
        let v = sin(Double(i) * 127.1 + 311.7) * 43758.5453
        return v - floor(v)
    }

    private static func drawBackPattern(ctx: inout GraphicsContext, size: CGSize) {
        let accent = TarotPalette.gold
        // 双线框
        ctx.stroke(Path(roundedRect: CGRect(x: 5, y: 5, width: size.width - 10,
                                            height: size.height - 10),
                        cornerRadius: 9),
                   with: .color(accent.opacity(0.85)), lineWidth: 1.1)
        ctx.stroke(Path(roundedRect: CGRect(x: 9, y: 9, width: size.width - 18,
                                            height: size.height - 18),
                        cornerRadius: 7),
                   with: .color(accent.opacity(0.4)), lineWidth: 0.6)
        // 角部圆点
        for c in [CGPoint(x: 13, y: 13),
                  CGPoint(x: size.width - 13, y: 13),
                  CGPoint(x: 13, y: size.height - 13),
                  CGPoint(x: size.width - 13, y: size.height - 13)] {
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 4.6, y: c.y - 4.6,
                                              width: 9.2, height: 9.2)),
                       with: .color(accent.opacity(0.4)), lineWidth: 0.7)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 1.4, y: c.y - 1.4,
                                            width: 2.8, height: 2.8)),
                     with: .color(accent.opacity(0.9)))
        }
        // 两侧竖排小菱形
        var y: CGFloat = 34
        while y < size.height - 26 {
            for x in [CGFloat(13), size.width - 13] {
                ctx.fill(diamond(center: CGPoint(x: x, y: y), rx: 2.4, ry: 3),
                         with: .color(accent.opacity(0.9)))
            }
            y += 22
        }
        let cx = size.width / 2
        medallion(ctx: &ctx, center: CGPoint(x: cx, y: size.height * 0.205),
                  r: size.width * 0.27)
        eyeMedallion(ctx: &ctx, center: CGPoint(x: cx, y: size.height * 0.52),
                     r: size.width * 0.35)
        medallion(ctx: &ctx, center: CGPoint(x: cx, y: size.height * 0.835),
                  r: size.width * 0.2)
        // 散布小星点
        for i in 0..<46 {
            let x = hash(i * 3 + 1) * size.width
            let yy = hash(i * 7 + 2) * size.height
            let r = 0.7 + hash(i) * 0.9
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: yy - r,
                                            width: r * 2, height: r * 2)),
                     with: .color(accent.opacity(0.25 + hash(i + 9) * 0.4)))
        }
    }

    /// 太阳/月亮纹章：放射线（长短交替）+ 同心圆 + 新月 + 小星。
    private static func medallion(ctx: inout GraphicsContext,
                                  center: CGPoint, r: CGFloat) {
        let accent = TarotPalette.gold
        for i in 0..<24 {
            let a = Double(i) * .pi / 12
            let r1 = r * 1.08
            let r2 = r * (i % 2 == 0 ? 1.42 : 1.24)
            var line = Path()
            line.move(to: CGPoint(x: center.x + CGFloat(cos(a)) * r1,
                                  y: center.y + CGFloat(sin(a)) * r1))
            line.addLine(to: CGPoint(x: center.x + CGFloat(cos(a)) * r2,
                                     y: center.y + CGFloat(sin(a)) * r2))
            ctx.stroke(line, with: .color(accent.opacity(0.9)),
                       lineWidth: i % 2 == 0 ? 1.0 : 0.6)
        }
        ctx.stroke(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r,
                                          width: r * 2, height: r * 2)),
                   with: .color(accent.opacity(0.9)), lineWidth: 1.1)
        let r82 = r * 0.82
        ctx.stroke(Path(ellipseIn: CGRect(x: center.x - r82, y: center.y - r82,
                                          width: r82 * 2, height: r82 * 2)),
                   with: .color(accent.opacity(0.9)), lineWidth: 0.6)
        // 新月：外圆弧 + 内弧回切
        let mr = r * 0.52
        var moon = Path()
        moon.addArc(center: center, radius: mr,
                    startAngle: .degrees(-115), endAngle: .degrees(115),
                    clockwise: false)
        moon.addArc(center: CGPoint(x: center.x + mr * 0.55, y: center.y),
                    radius: mr * 0.88,
                    startAngle: .degrees(115), endAngle: .degrees(-115),
                    clockwise: true)
        moon.closeSubpath()
        ctx.fill(moon, with: .color(accent.opacity(0.95)))
        ctx.fill(sparkle(center: CGPoint(x: center.x + r * 0.42,
                                         y: center.y + r * 0.3), r: r * 0.16),
                 with: .color(accent.opacity(0.95)))
    }

    /// 眼睛纹章：放射同心圆 + 眼形 + 虹膜瞳孔 + 上下星芒。
    private static func eyeMedallion(ctx: inout GraphicsContext,
                                     center: CGPoint, r: CGFloat) {
        let accent = TarotPalette.gold
        for i in 0..<36 {
            let a = Double(i) * .pi / 18
            let r1 = r * 1.04
            let r2 = r * (i % 3 == 0 ? 1.3 : 1.16)
            var line = Path()
            line.move(to: CGPoint(x: center.x + CGFloat(cos(a)) * r1,
                                  y: center.y + CGFloat(sin(a)) * r1))
            line.addLine(to: CGPoint(x: center.x + CGFloat(cos(a)) * r2,
                                     y: center.y + CGFloat(sin(a)) * r2))
            ctx.stroke(line, with: .color(accent.opacity(0.9)),
                       lineWidth: i % 3 == 0 ? 1.0 : 0.55)
        }
        for (radius, alpha, width) in [(r, 0.9, 1.2), (r * 0.86, 0.9, 0.6),
                                       (r * 0.72, 0.45, 0.5)] {
            ctx.stroke(Path(ellipseIn: CGRect(x: center.x - radius,
                                              y: center.y - radius,
                                              width: radius * 2, height: radius * 2)),
                       with: .color(accent.opacity(alpha)), lineWidth: width)
        }
        let ew = r * 0.62, eh = r * 0.34
        var eye = Path()
        eye.move(to: CGPoint(x: center.x - ew, y: center.y))
        eye.addQuadCurve(to: CGPoint(x: center.x + ew, y: center.y),
                         control: CGPoint(x: center.x, y: center.y - eh * 1.7))
        eye.addQuadCurve(to: CGPoint(x: center.x - ew, y: center.y),
                         control: CGPoint(x: center.x, y: center.y + eh * 1.7))
        eye.closeSubpath()
        ctx.stroke(eye, with: .color(accent.opacity(0.9)), lineWidth: 1.1)
        let iris = r * 0.3
        ctx.stroke(Path(ellipseIn: CGRect(x: center.x - iris, y: center.y - iris,
                                          width: iris * 2, height: iris * 2)),
                   with: .color(accent.opacity(0.9)), lineWidth: 1.0)
        let pupil = r * 0.15
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - pupil, y: center.y - pupil,
                                        width: pupil * 2, height: pupil * 2)),
                 with: .color(accent.opacity(0.95)))
        ctx.fill(sparkle(center: CGPoint(x: center.x, y: center.y - r * 0.58),
                         r: r * 0.13),
                 with: .color(accent.opacity(0.95)))
        ctx.fill(sparkle(center: CGPoint(x: center.x, y: center.y + r * 0.58),
                         r: r * 0.13),
                 with: .color(accent.opacity(0.95)))
    }

    // MARK: 书单与背景

    /// 书单：跳过牌扇正牌 + 揭示已露的前 3 本（Flutter _BookRow 深色行）。
    private var bookList: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(books.dropFirst(3).enumerated()),
                    id: \.element.id) { i, book in
                tarotBookRow(book)
                    .onAppear {
                        if i >= books.count - 7 {
                            Task { await store.loadMoreDiscover() }
                        }
                    }
                Divider().background(Color.white.opacity(0.14))
                    .padding(.leading, 70)
            }
        }
    }

    private func tarotBookRow(_ book: Book) -> some View {
        NavigationLink { BookDetailView(book: book) } label: {
            HStack(spacing: 12) {
                CoverArt(book: book, showsPlaceholderText: false, maxPixel: 240)
                    .frame(width: 42, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 5,
                                                style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(book.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    let meta = [book.author, book.latestChapter ?? "",
                                book.wordCount ?? ""]
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 11.5))
                            .foregroundStyle(TarotPalette.rowSub)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if let status = discoverStatusLabel(book) {
                    Text(status)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(TarotPalette.gold)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .overlay(Capsule().stroke(
                            TarotPalette.gold.opacity(0.65), lineWidth: 0.8))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 背景（Flutter _TarotBackdropPainter 原样）：深紫丝绒渐变 +
    /// 中央紫光晕 + 丝绒褶皱 + 月牙双弧 + 点线星轨 + 星点星芒 +
    /// 两侧烛光 + 紫水晶簇 + 暗角。
    private var tarotBackground: some View {
        Canvas { ctx, size in
            Self.drawBackdrop(ctx: &ctx, size: size)
        }
        .ignoresSafeArea()
    }

    private static func drawBackdrop(ctx: inout GraphicsContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        let gold = TarotPalette.gold
        // 丝绒底色
        ctx.fill(Path(rect), with: .linearGradient(
            Gradient(stops: [
                .init(color: TarotPalette.bgTop, location: 0),
                .init(color: TarotPalette.bgMid, location: 0.5),
                .init(color: TarotPalette.bgBottom, location: 1),
            ]),
            startPoint: CGPoint(x: size.width / 2, y: 0),
            endPoint: CGPoint(x: size.width / 2, y: size.height)))
        // 中央紫光晕
        ctx.fill(Path(rect), with: .radialGradient(
            Gradient(colors: [Color(hex: 0x5B2EA6).opacity(0.35), .clear]),
            center: CGPoint(x: size.width / 2, y: size.height * 0.25),
            startRadius: 0, endRadius: size.width * 0.95))
        // 丝绒褶皱：斜向明暗带
        for i in 0..<7 {
            let x0 = size.width * (CGFloat(i) / 6 - 0.25)
            var fold = Path()
            fold.move(to: CGPoint(x: x0, y: 0))
            fold.addQuadCurve(
                to: CGPoint(x: x0 + size.width * 0.05, y: size.height),
                control: CGPoint(x: x0 + size.width * 0.16,
                                 y: size.height * 0.5))
            fold.addLine(to: CGPoint(x: x0 + size.width * 0.17, y: size.height))
            fold.addQuadCurve(
                to: CGPoint(x: x0 + size.width * 0.12, y: 0),
                control: CGPoint(x: x0 + size.width * 0.28,
                                 y: size.height * 0.5))
            fold.closeSubpath()
            ctx.fill(fold, with: .color(
                (i % 2 == 0 ? Color.white : Color.black).opacity(0.035)))
        }
        // 顶部大月牙双弧
        let moonC = CGPoint(x: size.width * 0.54, y: -size.height * 0.015)
        let moonR = size.width * 0.34
        ctx.stroke(Path(ellipseIn: CGRect(x: moonC.x - moonR, y: moonC.y - moonR,
                                          width: moonR * 2, height: moonR * 2)),
                   with: .color(gold.opacity(0.5)), lineWidth: 0.9)
        let moonR2 = size.width * 0.3
        let moonC2 = CGPoint(x: moonC.x + size.width * 0.045,
                             y: moonC.y + size.height * 0.008)
        ctx.stroke(Path(ellipseIn: CGRect(x: moonC2.x - moonR2, y: moonC2.y - moonR2,
                                          width: moonR2 * 2, height: moonR2 * 2)),
                   with: .color(gold.opacity(0.35)), lineWidth: 0.7)
        // 点线星轨三条
        dottedArc(ctx: &ctx, center: CGPoint(x: size.width * 0.5,
                                             y: size.height * 0.52),
                  radius: size.width * 0.72, start: .pi * 1.12, end: .pi * 1.88)
        dottedArc(ctx: &ctx, center: CGPoint(x: size.width * 1.02,
                                             y: size.height * 0.3),
                  radius: size.width * 0.3, start: .pi * 0.6, end: .pi * 1.5)
        dottedArc(ctx: &ctx, center: CGPoint(x: -size.width * 0.05,
                                             y: size.height * 0.78),
                  radius: size.width * 0.34, start: -.pi * 0.45, end: .pi * 0.35)
        // 星点与星芒（每 5 颗一颗金色，其余白）
        for i in 0..<170 {
            let x = hash(i * 3 + 1) * size.width
            let y = hash(i * 7 + 2) * size.height
            let r = 0.5 + hash(i + 20) * 1.3
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r,
                                            width: r * 2, height: r * 2)),
                     with: .color((i % 5 == 0 ? gold : Color.white)
                        .opacity(0.25 + hash(i + 40) * 0.6)))
        }
        for i in 0..<14 {
            let c = CGPoint(x: hash(i * 17 + 5) * size.width,
                            y: hash(i * 23 + 8) * size.height)
            ctx.fill(sparkle(center: c, r: 3 + hash(i + 60) * 4),
                     with: .color(gold.opacity(0.8)))
        }
        // 两侧烛光
        candle(ctx: &ctx, base: CGPoint(x: 4, y: size.height * 0.245), dir: 1)
        candle(ctx: &ctx, base: CGPoint(x: size.width - 4,
                                        y: size.height * 0.6), dir: -1)
        candle(ctx: &ctx, base: CGPoint(x: size.width - 6,
                                        y: size.height * 0.93), dir: -1)
        // 紫水晶簇（左中、右下）
        crystals(ctx: &ctx, base: CGPoint(x: 2, y: size.height * 0.7), dir: 1)
        crystals(ctx: &ctx, base: CGPoint(x: size.width - 2,
                                          y: size.height * 0.985), dir: -1)
        // 暗角
        ctx.fill(Path(rect), with: .radialGradient(
            Gradient(stops: [
                .init(color: .clear, location: 0.55),
                .init(color: Color.black.opacity(0.45), location: 1),
            ]),
            center: CGPoint(x: size.width / 2, y: size.height / 2),
            startRadius: 0, endRadius: max(size.width, size.height) * 0.72))
    }

    /// 烛光：暖色光晕 + 贴边半露烛身 + 烛台 + 火焰（Flutter _candle）。
    private static func candle(ctx: inout GraphicsContext,
                               base: CGPoint, dir: CGFloat) {
        ctx.fill(Path(ellipseIn: CGRect(x: base.x - 86, y: base.y - 86,
                                        width: 172, height: 172)),
                 with: .radialGradient(
                    Gradient(colors: [Color(hex: 0xFFB347).opacity(0.4), .clear]),
                    center: base, startRadius: 0, endRadius: 86))
        let body = CGRect(x: base.x - 11, y: base.y + 8, width: 22, height: 44)
        ctx.fill(Path(roundedRect: body, cornerRadius: 5),
                 with: .linearGradient(
                    Gradient(colors: [Color(hex: 0xF7E8C8), Color(hex: 0xD9BE8C)]),
                    startPoint: CGPoint(x: body.minX, y: body.minY),
                    endPoint: CGPoint(x: body.maxX, y: body.minY)))
        ctx.fill(Path(ellipseIn: CGRect(x: base.x - 20, y: base.y + 48.5,
                                        width: 40, height: 11)),
                 with: .color(Color(hex: 0x8A6A2F)))
        var flame = Path()
        flame.move(to: CGPoint(x: base.x, y: base.y - 20))
        flame.addQuadCurve(to: CGPoint(x: base.x, y: base.y + 6),
                           control: CGPoint(x: base.x + 7 * dir, y: base.y - 6))
        flame.addQuadCurve(to: CGPoint(x: base.x, y: base.y - 20),
                           control: CGPoint(x: base.x - 7 * dir, y: base.y - 6))
        flame.closeSubpath()
        ctx.fill(flame, with: .linearGradient(
            Gradient(colors: [Color(hex: 0xFFE9A8), Color(hex: 0xFF9A3C)]),
            startPoint: CGPoint(x: base.x, y: base.y - 20),
            endPoint: CGPoint(x: base.x, y: base.y + 6)))
        ctx.fill(Path(ellipseIn: CGRect(x: base.x - 3, y: base.y - 5,
                                        width: 6, height: 6)),
                 with: .color(Color(hex: 0xFFF6D8)))
    }

    private static func dottedArc(ctx: inout GraphicsContext, center: CGPoint,
                                  radius: CGFloat, start: Double, end: Double) {
        let steps = max(Int(radius / 7), 1)
        for i in 0...steps {
            let a = start + (end - start) * Double(i) / Double(steps)
            let c = CGPoint(x: center.x + CGFloat(cos(a)) * radius,
                            y: center.y + CGFloat(sin(a)) * radius)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 1, y: c.y - 1,
                                            width: 2, height: 2)),
                     with: .color(TarotPalette.gold.opacity(0.5)))
        }
    }

    private static func crystals(ctx: inout GraphicsContext,
                                 base: CGPoint, dir: CGFloat) {
        let shards: [(dx: CGFloat, h: CGFloat, w: CGFloat)] =
            [(0, 52, 15), (20, 38, 12), (38, 26, 10), (12, 30, 9)]
        for shard in shards {
            let x = base.x + shard.dx * dir
            var p = Path()
            p.move(to: CGPoint(x: x - shard.w / 2, y: base.y))
            p.addLine(to: CGPoint(x: x - shard.w * 0.18, y: base.y - shard.h * 0.72))
            p.addLine(to: CGPoint(x: x + shard.w * 0.22 * dir, y: base.y - shard.h))
            p.addLine(to: CGPoint(x: x + shard.w / 2, y: base.y - shard.h * 0.6))
            p.addLine(to: CGPoint(x: x + shard.w / 2, y: base.y))
            p.closeSubpath()
            ctx.fill(p, with: .linearGradient(
                Gradient(colors: [Color(hex: 0x8B5CF6).opacity(0.7),
                                  Color(hex: 0x4A2380).opacity(0.4)]),
                startPoint: CGPoint(x: x, y: base.y - shard.h),
                endPoint: CGPoint(x: x, y: base.y)))
            ctx.stroke(p, with: .color(Color(hex: 0xC4A6FF).opacity(0.65)), lineWidth: 0.8)
            var facet = Path()
            facet.move(to: CGPoint(x: x + shard.w * 0.22 * dir, y: base.y - shard.h))
            facet.addLine(to: CGPoint(x: x, y: base.y))
            ctx.stroke(facet, with: .color(Color.white.opacity(0.4)),
                       lineWidth: 0.7)
        }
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
