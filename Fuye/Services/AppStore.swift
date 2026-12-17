import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
@Published var sources: [BookSource] = [] { didSet { Persistence.save(sources, name: "sources")}}
@Published var currentSourceUrl: String? { didSet { Persistence.save(currentSourceUrl, name: "currentSource")}}
@Published var shelf: [ShelfEntry] = [] { didSet { Persistence.save(shelf, name: "shelf")}}
@Published var readerSettings = ReaderSettings() { didSet { Persistence.save(readerSettings, name: "readerSettings")}}
@Published var checkConfig = SourceCheckConfig() { didSet { Persistence.save(checkConfig, name: "sourceCheck")}}
@Published var discoverBooks: [Book] = []
@Published var categories: [DiscoverCategory] = []
@Published var selectedCategory: DiscoverCategory?
@Published var lastError: String?
/// 发现页版式：切换只换版式，不动当前书源/分类/书单；选择持久化记住。
@Published var discoverLayout: DiscoverLayout = .plain { didSet { Persistence.save(discoverLayout.rawValue, name: "discoverLayout")}}
/// 发现页当前页码（loadDiscover 回到第 1 页，loadMoreDiscover 在下方追加）。
@Published var discoverPage: Int = 1
@Published var discoverHasMore: Bool = true
@Published var isLoadingDiscover: Bool = false
@Published var isLoadingMoreDiscover: Bool = false
/// 推入二级页（详情/阅读/书源管理等）的深度：>0 时根视图隐藏底部胶囊，避免与页面底栏叠成两条。
@Published var pushedDepth: Int = 0

let engine: SourceEngine = LegadoJvmEngineAdapter.shared

init() {
sources = Persistence.load([BookSource].self, name: "sources", fallback: [])
currentSourceUrl = Persistence.load([String].self, name: "currentSource", fallback: []).first
shelf = Persistence.load([ShelfEntry].self, name: "shelf", fallback: [])
readerSettings = Persistence.load(ReaderSettings.self, name: "readerSettings", fallback: ReaderSettings())
checkConfig = Persistence.load(SourceCheckConfig.self, name: "sourceCheck", fallback: SourceCheckConfig())
discoverLayout = DiscoverLayout(rawValue: Persistence.load(String.self, name: "discoverLayout", fallback: DiscoverLayout.plain.rawValue)) ?? .plain
}

var currentSource: BookSource? {
sources.first { $0.bookSourceUrl == currentSourceUrl} ?? sources.first(where: \.enabled)
}

func source(for book: Book) -> BookSource? {
sources.first { $0.bookSourceUrl == book.sourceUrl} ?? currentSource
}

// MARK: - 藏书 / 接着读

func isOnShelf(_ book: Book) -> Bool { shelf.contains { $0.id == book.id}}

func toggleShelf(_ book: Book) {
if isOnShelf(book) {
shelf.removeAll { $0.id == book.id}
} else {
shelf.insert(ShelfEntry(book: book), at: 0)
}
}

/// 打开过就记进度进接着读；不在架上也记（以书为条目补进藏书）。
func recordProgress(book: Book, progress: ReadingProgress) {
if let i = shelf.firstIndex(where: { $0.id == book.id}) {
shelf[i].progress = progress
shelf[i].book = book
} else {
shelf.insert(ShelfEntry(book: book, progress: progress), at: 0)
}
}

var continueReading: ShelfEntry? {
shelf.filter { $0.progress != nil}
.max { ($0.progress?.lastReadAt ?? Date.distantPast) < ($1.progress?.lastReadAt ?? Date.distantPast) }
}

// MARK: - 书源导入识别

struct ParsedSources {
    var sources: [BookSource] = []
    /// 缺书源名/地址被跳过的条目数，识别页如实报，不静默吞。
    var invalidCount: Int = 0
    /// 文件内同地址重复数（保留第一条）。
    var duplicateCount: Int = 0
}

/// 解析 Legado 3.0 书源 JSON（单个对象或数组），只解析不入库。
static func parseSourcesDetailed(fromJSON text: String) -> ParsedSources {
    var result = ParsedSources()
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\u{FEFF}", with: "")
    guard let data = trimmed.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) else { return result }
    let items: [[String: Any]]
    if let array = object as? [[String: Any]] { items = array }
    else if let single = object as? [String: Any] { items = [single] }
    else { return result }
    var seen = Set<String>()
    for item in items {
        guard let name = item["bookSourceName"] as? String, !name.isEmpty,
              let url = item["bookSourceUrl"] as? String, !url.isEmpty else {
            result.invalidCount += 1
            continue
        }
        if seen.contains(url) { result.duplicateCount += 1; continue }
        seen.insert(url)
        let raw = (try? JSONSerialization.data(withJSONObject: item))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        result.sources.append(BookSource(
            bookSourceName: name,
            bookSourceUrl: url,
            bookSourceType: (item["bookSourceType"] as? NSNumber)?.intValue ?? 0,
            enabled: (item["enabled"] as? NSNumber)?.boolValue ?? true,
            rawJSON: raw,
            group: (item["bookSourceGroup"] as? String) ?? "",
            loginUrl: (item["loginUrl"] as? String) ?? "",
            searchUrl: (item["searchUrl"] as? String) ?? "",
            exploreUrl: (item["exploreUrl"] as? String) ?? "",
            enabledExplore: (item["enabledExplore"] as? NSNumber)?.boolValue ?? true,
            customOrder: (item["customOrder"] as? NSNumber)?.intValue ?? 0))
    }
    return result
}

static func parseSources(fromJSON text: String) -> [BookSource] {
    parseSourcesDetailed(fromJSON: text).sources
}

/// 添加识别页勾选的书源。updateExisting 时同地址覆盖更新（保留启用状态与检测结果），
/// 否则跳过。返回 (added, updated, skipped)。
@discardableResult
func addSources(_ selected: [BookSource], updateExisting: Bool = false)
    -> (added: Int, updated: Int, skipped: Int) {
    var added = 0, updated = 0, skipped = 0
    for source in selected {
        if let i = sources.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
            if updateExisting {
                var merged = source
                merged.enabled = sources[i].enabled
                merged.lastCheckStatus = sources[i].lastCheckStatus
                merged.lastCheckLatencyMs = sources[i].lastCheckLatencyMs
                merged.lastCheckMessage = sources[i].lastCheckMessage
                merged.lastCheckAt = sources[i].lastCheckAt
                sources[i] = merged
                updated += 1
            } else {
                skipped += 1
            }
        } else {
            sources.append(source)
            added += 1
        }
    }
    if currentSourceUrl == nil { currentSourceUrl = sources.first(where: \.enabled)?.bookSourceUrl }
    return (added, updated, skipped)
}

// MARK: - 书源管理操作

func setSourceEnabled(_ source: BookSource, _ on: Bool) {
    guard let i = sources.firstIndex(where: { $0.id == source.id }) else { return }
    sources[i].enabled = on
    // 当前源被停用/删除后自动切到下一个启用源，不留悬空当前源。
    if !on, currentSourceUrl == source.bookSourceUrl {
        currentSourceUrl = sources.first(where: \.enabled)?.bookSourceUrl
        selectedCategory = nil
        categories = []
        discoverBooks = []
    }
}

func deleteSource(_ source: BookSource) {
    sources.removeAll { $0.id == source.id }
    if currentSourceUrl == source.bookSourceUrl {
        currentSourceUrl = sources.first(where: \.enabled)?.bookSourceUrl
        selectedCategory = nil
        categories = []
        discoverBooks = []
    }
}

func setAllSourcesEnabled(_ on: Bool) {
    for i in sources.indices { sources[i].enabled = on }
    if !on {
        currentSourceUrl = nil
        selectedCategory = nil
        categories = []
        discoverBooks = []
    } else if currentSourceUrl == nil {
        currentSourceUrl = sources.first?.bookSourceUrl
    }
}

/// 导出全部书源为 Legado JSON 数组（用导入时保存的原始 JSON，不丢规则字段）。
func exportSourcesJSON() -> String {
    let raws = sources.compactMap { source -> String? in
        source.rawJSON.isEmpty ? nil : source.rawJSON
    }
    return "[\n" + raws.joined(separator: ",\n") + "\n]"
}

/// 用编辑后的 JSON 覆盖单个书源（地址变更视为换源，当前源指针跟随）。
@discardableResult
func updateSource(_ source: BookSource, withJSON text: String) -> Bool {
    guard let parsed = Self.parseSourcesDetailed(fromJSON: text).sources.first,
          let i = sources.firstIndex(where: { $0.id == source.id }) else { return false }
    var merged = parsed
    merged.enabled = sources[i].enabled
    merged.lastCheckStatus = sources[i].lastCheckStatus
    merged.lastCheckLatencyMs = sources[i].lastCheckLatencyMs
    merged.lastCheckMessage = sources[i].lastCheckMessage
    merged.lastCheckAt = sources[i].lastCheckAt
    let wasCurrent = currentSourceUrl == source.bookSourceUrl
    sources[i] = merged
    if wasCurrent { currentSourceUrl = merged.bookSourceUrl }
    return true
}

// MARK: - 书源检测

struct ProbeStep: Identifiable {
    var id: String { name }
    var name: String
    var ok: Bool
    var message: String
}

struct ProbeResult {
    var status: SourceCheckStatus
    var latencyMs: Int
    var steps: [ProbeStep] = []
    var ok: Bool { status == .ok }
    var summary: String {
        let failed = steps.filter { !$0.ok }
        if failed.isEmpty { return "可用 · \(latencyMs)ms" }
        return "\(status.label) · " + failed.map { "\($0.name)：\($0.message)" }.joined(separator: "；")
    }
}

/// 单源检测：按检测配置跑开启的六项（域名/搜索/发现/详情/目录/正文），
/// 每步独立记录；全过=可用，部分过=部分可用，全挂=不可用。
/// 依赖链：详情/目录/正文需要搜索先拿到种子书，种子断了后续步记失败原因不假装跑过。
func probeDetailed(_ source: BookSource) async -> ProbeResult {
    let start = Date()
    let config = checkConfig
    var steps: [ProbeStep] = []
    func record(_ name: String, _ ok: Bool, _ message: String = "") {
        steps.append(ProbeStep(name: name, ok: ok, message: message))
    }
    func finish() -> ProbeResult {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let passed = steps.filter(\.ok).count
        let status: SourceCheckStatus = steps.isEmpty ? .failed
            : passed == steps.count ? .ok
            : passed == 0 ? .failed : .partial
        return ProbeResult(status: status, latencyMs: ms, steps: steps)
    }

    if config.checkDomain {
        if let url = URL(string: source.bookSourceUrl), url.host != nil {
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "HEAD"
                request.timeoutInterval = config.timeoutSeconds
                let (_, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                // 403/405 多为防爬或不支持 HEAD，域名本身通了，不判死。
                record("域名", code > 0 && code < 500, code > 0 ? "HTTP \(code)" : "无响应")
            } catch {
                record("域名", false, Self.classify(error))
            }
        } else {
            record("域名", false, "书源地址不是合法 URL")
        }
    }

    var seed: Book?
    let needsSeed = config.checkInfo || config.checkToc || config.checkContent
    if config.checkSearch || needsSeed {
        if !source.hasSearch && config.checkSearch {
            record("搜索", false, "书源没有搜索规则")
        } else {
            do {
                let results = try await withTimeout(config.timeoutSeconds) {
                    try await self.engine.search(source: source, keyword: config.keyword, page: 1)
                }
                if results.isEmpty {
                    record("搜索", false, source.needsLogin ? "搜索无结果，可能需要先登录" : "搜索无结果，规则可能已失效")
                } else {
                    record("搜索", true, "搜到 \(results.count) 本")
                    seed = results.first
                }
            } catch {
                record("搜索", false, Self.classify(error))
            }
        }
    }

    if config.checkDiscover {
        if !source.hasExplore {
            record("发现", false, "书源没有发现规则或已关闭发现")
        } else {
            do {
                let cats = try await withTimeout(config.timeoutSeconds) {
                    try await self.engine.discoverCategories(source: source)
                }
                record("发现", !cats.isEmpty, cats.isEmpty ? "发现无分类" : "\(cats.count) 个分类")
            } catch {
                record("发现", false, Self.classify(error))
            }
        }
    }

    if config.checkInfo {
        if let book = seed {
            do {
                seed = try await withTimeout(config.timeoutSeconds) {
                    try await self.engine.bookInfo(source: source, book: book)
                }
                record("详情", true)
            } catch {
                record("详情", false, Self.classify(error))
            }
        } else {
            record("详情", false, "搜索没拿到书，无法测详情")
        }
    }

    var chapters: [Chapter] = []
    if config.checkToc || config.checkContent {
        if let book = seed {
            do {
                chapters = try await withTimeout(config.timeoutSeconds) {
                    try await self.engine.toc(source: source, book: book)
                }
                if config.checkToc {
                    record("目录", !chapters.isEmpty, chapters.isEmpty ? "目录为空，规则可能已失效" : "\(chapters.count) 章")
                }
            } catch {
                if config.checkToc { record("目录", false, Self.classify(error)) }
            }
        } else if config.checkToc {
            record("目录", false, "搜索没拿到书，无法测目录")
        }
    }

    if config.checkContent {
        if let book = seed, let chapter = chapters.first {
            do {
                let text = try await withTimeout(config.timeoutSeconds) {
                    try await self.engine.content(source: source, book: book, chapter: chapter)
                }
                let count = text.trimmingCharacters(in: .whitespacesAndNewlines).count
                record("正文", count >= 50,
                       count >= 50 ? "\(count) 字" : "正文过短（\(count) 字），可能需要登录")
            } catch {
                record("正文", false, Self.classify(error))
            }
        } else {
            record("正文", false, "没拿到目录，无法测正文")
        }
    }

    if steps.isEmpty {
        record("检测", false, "检测配置里一项都没开")
    }
    return finish()
}

/// 错误分类：超时/连不上/HTTP/引擎未接入分开说，不再一律「连接失败」。
nonisolated static func classify(_ error: Error) -> String {
    let text = error.localizedDescription
    if text.contains("尚未接入") || text.contains("未接入") { return "引擎尚未接入" }
    if let urlError = error as? URLError {
        switch urlError.code {
        case .timedOut: return "超时"
        case .notConnectedToInternet, .networkConnectionLost: return "网络连不上"
        case .cannotFindHost, .dnsLookupFailed: return "域名解析失败"
        case .cannotConnectToHost: return "连不上服务器"
        default: break
        }
    }
    if text.contains("超时") { return text }
    return text
}

/// 兼容旧调用点的简版检测。
func probe(_ source: BookSource) async -> (ok: Bool, latencyMs: Int, error: String?) {
    let result = await probeDetailed(source)
    return (result.ok, result.latencyMs, result.ok ? nil : result.summary)
}

/// 检测并把结果写回书源（管理页/抽屉状态点的数据来源）。
@discardableResult
func probeAndRecord(_ source: BookSource) async -> ProbeResult {
    let result = await probeDetailed(source)
    if let i = sources.firstIndex(where: { $0.id == source.id }) {
        sources[i].lastCheckStatus = result.status
        sources[i].lastCheckLatencyMs = result.latencyMs
        sources[i].lastCheckMessage = result.summary
        sources[i].lastCheckAt = Date()
    }
    return result
}

@Published var batchCheckDone: Int = 0
@Published var batchCheckTotal: Int = 0
var isBatchChecking: Bool { batchCheckTotal > 0 && batchCheckDone < batchCheckTotal }

/// 批量检测全部启用源（并发取检测配置），结果逐个写回，可取消。
func batchCheckSources() async {
    let targets = sources.filter(\.enabled)
    batchCheckTotal = targets.count
    batchCheckDone = 0
    defer { batchCheckTotal = 0; batchCheckDone = 0 }
    let concurrency = max(1, min(checkConfig.concurrency, 16))
    var index = 0
    await withTaskGroup(of: Void.self) { group in
        func enqueueNext() {
            guard index < targets.count else { return }
            let source = targets[index]
            index += 1
            group.addTask { [weak self] in
                _ = await self?.probeAndRecord(source)
            }
        }
        for _ in 0..<min(concurrency, targets.count) { enqueueNext() }
        for await _ in group {
            if Task.isCancelled { break }
            batchCheckDone += 1
            enqueueNext()
        }
    }
}

// MARK: - 换源匹配

struct SourceMatch: Identifiable {
    var id: String { book.id }
    var source: BookSource
    var book: Book
}

/// 换源：用书名在全部启用源里流式搜索，只回真正搜到这本书的源
/// （书名规范化精确匹配；作者都非空时再要求作者一致），先到先显。
func matchingSources(for book: Book) -> AsyncStream<[SourceMatch]> {
    let enabled = sources.filter { $0.enabled && $0.id != book.sourceUrl }
    let concurrency = max(1, min(checkConfig.concurrency, 16))
    let engine = self.engine
    let targetTitle = Self.normalize(book.title)
    let targetAuthor = Self.normalize(book.author)
    return AsyncStream { continuation in
        let task = Task {
            var matches: [SourceMatch] = []
            continuation.yield(matches)
            var index = 0
            await withTaskGroup(of: SourceMatch?.self) { group in
                func enqueueNext() {
                    guard index < enabled.count else { return }
                    let source = enabled[index]
                    index += 1
                    group.addTask {
                        guard let results = try? await engine.search(
                            source: source, keyword: book.title, page: 1) else { return nil }
                        let hit = results.first { candidate in
                            guard Self.normalize(candidate.title) == targetTitle else { return false }
                            let author = Self.normalize(candidate.author)
                            return targetAuthor.isEmpty || author.isEmpty || author == targetAuthor
                        }
                        return hit.map { SourceMatch(source: source, book: $0) }
                    }
                }
                for _ in 0..<min(concurrency, enabled.count) { enqueueNext() }
                for await match in group {
                    if Task.isCancelled { break }
                    if let match {
                        matches.append(match)
                        continuation.yield(matches)
                    }
                    enqueueNext()
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

// MARK: - 发现

/// 拉当前源的分类与选中分类第 1 页书单。换源时分类整套跟着换：
/// 旧分类不在新源分类里就落到新源第一个分类，书单随之刷新。
func loadDiscover() async {
guard let source = currentSource else {
categories = []
selectedCategory = nil
discoverBooks = []
discoverPage = 1
discoverHasMore = false
return
}
isLoadingDiscover = true
defer { isLoadingDiscover = false }
do {
categories = Self.organizeCategories(try await engine.discoverCategories(source: source))
if selectedCategory == nil || !categories.contains(selectedCategory!) {
selectedCategory = categories.first
}
discoverPage = 1
discoverHasMore = true
if let cat = selectedCategory {
discoverBooks = try await engine.discoverBooks(source: source, category: cat, page: 1)
discoverHasMore = !discoverBooks.isEmpty
} else {
discoverBooks = []
discoverHasMore = false
}
lastError = nil
} catch {
lastError = error.localizedDescription
}
}

/// 切分类：只换分类与书单，版式与书源不变。
func selectCategory(_ category: DiscoverCategory) async {
if selectedCategory == category && !discoverBooks.isEmpty { return }
selectedCategory = category
recordCategoryUse(category)
await loadDiscover()
}

/// 换源：清掉旧源分类/书单后整套重拉，避免旧分类残留。
func switchSource(_ source: BookSource) async {
if currentSource?.id == source.id && !categories.isEmpty { return }
currentSourceUrl = source.bookSourceUrl
selectedCategory = nil
categories = []
discoverBooks = []
discoverPage = 1
discoverHasMore = true
await loadDiscover()
}

/// 加载更多：在现有书单下方追加下一页（按 id 去重），不刷新、不跳顶。
/// 引擎未接入/请求失败时如实写入 lastError，页码不前进，可重试。
func loadMoreDiscover() async {
guard let source = currentSource, let cat = selectedCategory else { return }
guard discoverHasMore, !isLoadingMoreDiscover, !isLoadingDiscover else { return }
isLoadingMoreDiscover = true
defer { isLoadingMoreDiscover = false }
let nextPage = discoverPage + 1
do {
let more = try await engine.discoverBooks(source: source, category: cat, page: nextPage)
if more.isEmpty {
discoverHasMore = false
return
}
let existing = Set(discoverBooks.map(\.id))
let fresh = more.filter { !existing.contains($0.id) }
discoverBooks.append(contentsOf: fresh)
discoverPage = nextPage
// 整页都是已见过的书，说明源在重复返回，停掉避免无限加载。
if fresh.isEmpty { discoverHasMore = false }
lastError = nil
} catch {
lastError = error.localizedDescription
}
}


// MARK: - 聚合分类整理

/// 功能项关键词：个人中心/登录等不是书单分类，不进各版式分类列表。
nonisolated private static let functionalKeywords = [
    "个人中心", "我的", "登录", "登陆", "注册", "签到", "书架", "收藏",
    "历史记录", "阅读记录", "设置", "会员", "充值", "客服", "反馈",
    "消息", "通知", "账号", "账户", "退出", "帮助", "关于",
]
nonisolated private static let channelKeywords = [
    "频道", "男生", "女生", "男频", "女频", "出版", "听书", "漫画",
    "免费", "完本", "连载", "新书", "推荐", "精选", "专题", "活动",
]
nonisolated private static let rankingKeywords = [
    "榜", "排行", "热门", "热销", "畅销", "点击", "收藏榜", "推荐榜",
    "月票", "打赏", "人气", "飙升", "top", "TOP",
]

/// 聚合源分类整理：滤掉功能项，按 频道与功能 / 榜单 / 题材 分组，
/// 组内保持书源原顺序。普通源分类少时全归题材，版式行为不变。
nonisolated static func organizeCategories(_ raw: [DiscoverCategory]) -> [DiscoverCategory] {
    var seen = Set<String>()
    var result: [DiscoverCategory] = []
    for var cat in raw {
        let name = cat.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !cat.url.isEmpty else { continue }
        if functionalKeywords.contains(where: { name.contains($0) }) { continue }
        let key = name + "|" + cat.url
        if seen.contains(key) { continue }
        seen.insert(key)
        cat.name = name
        if rankingKeywords.contains(where: { name.contains($0) }) {
            cat.group = "榜单"
        } else if channelKeywords.contains(where: { name.contains($0) }) {
            cat.group = "频道与功能"
        } else {
            cat.group = "题材"
        }
        result.append(cat)
    }
    return result
}

/// 常用分类（按使用次数，持久化）：分类面板 ★常用 行的数据来源。
var frequentCategories: [DiscoverCategory] {
    let usage = Persistence.load([String: Int].self, name: "categoryUsage", fallback: [:])
    return categories
        .filter { (usage[$0.name] ?? 0) > 0 }
        .sorted { (usage[$0.name] ?? 0) > (usage[$1.name] ?? 0) }
        .prefix(8)
        .map { $0 }
}

func recordCategoryUse(_ category: DiscoverCategory) {
    var usage = Persistence.load([String: Int].self, name: "categoryUsage", fallback: [:])
    usage[category.name, default: 0] += 1
    Persistence.save(usage, name: "categoryUsage")
}

// MARK: - 首页推荐 / 书签漂流（真随机跨源）

/// 从全部启用源随机抽书：随机挑源、随机挑分类、随机取书，排除藏书已有。
/// 抽不到就如实返回已抽到的，不拿藏书/榜单池冒充。
func randomBooks(count: Int, excludingShelf: Bool = true) async -> [Book] {
    let enabled = sources.filter { $0.enabled && $0.hasExplore }
    guard !enabled.isEmpty else { return [] }
    let shelfIds = Set(shelf.map(\.id))
    var picked: [Book] = []
    var pickedIds = Set<String>()
    // 最多试 3 轮，每轮随机换一批源，避免单源挂了整批没结果。
    for _ in 0..<3 where picked.count < count {
        let batch = Array(enabled.shuffled().prefix(max(count, 6)))
        await withTaskGroup(of: [Book].self) { group in
            for source in batch {
                group.addTask { [engine] in
                    guard let cats = try? await engine.discoverCategories(source: source),
                          let cat = Self.organizeCategories(cats).randomElement(),
                          let books = try? await engine.discoverBooks(
                              source: source, category: cat, page: 1)
                    else { return [] }
                    return Array(books.shuffled().prefix(3))
                }
            }
            for await books in group {
                for book in books.shuffled() {
                    if excludingShelf && shelfIds.contains(book.id) { continue }
                    if pickedIds.contains(book.id) { continue }
                    pickedIds.insert(book.id)
                    picked.append(book)
                }
            }
        }
    }
    return Array(picked.shuffled().prefix(count))
}

// MARK: - 搜索流式聚合

struct SearchGroup: Identifiable {
var id: String { title + "|" + author}
var title: String
var author: String
var books: [Book] // 同书多源版本
}

struct SearchUpdate {
var groups: [SearchGroup] = []
var doneSources = 0
var totalSources = 0
var failedSources = 0
var finished = false
}

/// 流式搜索：启用源并发（上限取检测配置），先回先显，同书多源合并，书名精确匹配置顶。
func searchStream(keyword: String) -> AsyncStream<SearchUpdate> {
let enabled = sources.filter(\.enabled)
let concurrency = max(1, min(checkConfig.concurrency, 16))
let engine = self.engine
return AsyncStream { continuation in
let task = Task {
var update = SearchUpdate(totalSources: enabled.count)
if enabled.isEmpty {
update.finished = true
continuation.yield(update)
continuation.finish()
return
}
var index = 0
await withTaskGroup(of: [Book]?.self) { group in
func enqueueNext() {
guard index < enabled.count else { return}
let source = enabled[index]
index += 1
group.addTask {
try? await engine.search(source: source, keyword: keyword, page: 1)
}
}
for _ in 0..<min(concurrency, enabled.count) { enqueueNext()}
for await result in group {
update.doneSources += 1
if let books = result {
update.groups = Self.merge(groups: update.groups, books: books, keyword: keyword)
} else {
update.failedSources += 1
}
continuation.yield(update)
enqueueNext()
}
}
update.finished = true
continuation.yield(update)
continuation.finish()
}
continuation.onTermination = { _ in task.cancel()}
}
}

nonisolated private static func normalize(_ s: String) -> String {
s.lowercased().filter {!$0.isWhitespace && !"《》〈〉[]()（）·・-—_".contains($0)}
}

private static func merge(groups: [SearchGroup], books: [Book], keyword: String) -> [SearchGroup] {
var groups = groups
for book in books {
let key = normalize(book.title) + "|" + normalize(book.author)
if let i = groups.firstIndex(where: { normalize($0.title) + "|" + normalize($0.author) == key}) {
if !groups[i].books.contains(where: { $0.sourceUrl == book.sourceUrl}) {
groups[i].books.append(book)
}
} else {
groups.append(SearchGroup(title: book.title, author: book.author, books: [book]))
}
}
let kw = normalize(keyword)
return groups.sorted { a, b in
let aExact = normalize(a.title) == kw, bExact = normalize(b.title) == kw
if aExact != bExact { return aExact}
let aPrefix = normalize(a.title).hasPrefix(kw), bPrefix = normalize(b.title).hasPrefix(kw)
if aPrefix != bPrefix { return aPrefix}
return a.books.count > b.books.count
}
}
}

/// 单步超时：超时抛 EngineError.failed，不挂死检测。
func withTimeout<T>(_ seconds: Double, _ operation: @escaping () async throws -> T) async throws -> T {
try await withThrowingTaskGroup(of: T.self) { group in
group.addTask { try await operation()}
group.addTask {
try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
throw EngineError.failed("超时（\(Int(seconds)) 秒）")
}
guard let result = try await group.next() else {
throw EngineError.failed("无结果")
}
group.cancelAll()
return result
}
}
