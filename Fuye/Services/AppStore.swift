import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
@Published var sources: [BookSource] = [] { didSet { Persistence.save(sources, name: "sources")}}
@Published var currentSourceUrl: String? { didSet { Persistence.save(currentSourceUrl.map { [$0] } ?? [], name: "currentSource")}}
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
/// 加载中又收到换源/切分类/重试：记待重拉，当前轮结束立刻按最新状态再拉，
/// 不让并发 loadDiscover 互相覆盖分类与书单（旧书单盖新分类、整页空白）。
private var discoverReloadPending = false
private var discoverReloadReportError = false
/// 发现缓存（内存）：分类按源、第一页书单按源+分类。命中先秒显，
/// 后台再拉新数据替换（stale-while-revalidate），切分类/换源不白等。
private var discoverCategoryCache: [String: [DiscoverCategory]] = [:]
private var discoverBookCache: [String: [Book]] = [:]
@Published var isLoadingMoreDiscover: Bool = false
/// 推入二级页（详情/阅读/书源管理等）的深度：>0 时根视图隐藏底部胶囊，避免与页面底栏叠成两条。
@Published var pushedDepth: Int = 0
/// 每本书手动改的类型（bookId -> MediaType.rawValue），记住：
/// 不在藏书里的书改了也生效，优先于内容判定与源类型默认。
@Published var mediaOverrides: [String: String] = [:] {
    didSet { Persistence.save(mediaOverrides, name: "mediaOverrides") }
}
/// 阅读进度历史（bookId -> 条目）：点开阅读只记进度，不自动进藏书；
/// 只有手动「加入藏书」才进 shelf。之后手动加入时把历史进度带上。
/// 不 @Published：阅读中逐页记录不能触发全树失效。
private var progressHistory: [String: ShelfEntry] = [:]

let engine: SourceEngine = SwiftSuiteEngineAdapter.shared

init() {
sources = Persistence.load([BookSource].self, name: "sources", fallback: [])
currentSourceUrl = Persistence.load([String].self, name: "currentSource", fallback: []).first
shelf = Persistence.load([ShelfEntry].self, name: "shelf", fallback: [])
readerSettings = Persistence.load(ReaderSettings.self, name: "readerSettings", fallback: ReaderSettings())
checkConfig = Persistence.load(SourceCheckConfig.self, name: "sourceCheck", fallback: SourceCheckConfig())
discoverLayout = DiscoverLayout(rawValue: Persistence.load(String.self, name: "discoverLayout", fallback: DiscoverLayout.plain.rawValue)) ?? .plain
mediaOverrides = Persistence.load([String: String].self, name: "mediaOverrides", fallback: [:])
progressHistory = Persistence.load([String: ShelfEntry].self, name: "readingProgressHistory", fallback: [:])
repairSourceMediaTypes()
migrateReaderV18()
}

/// 启动时用当前类型识别逻辑重算书源类型缓存，并同步修正藏书里
/// 已存的书类型：旧逻辑把未声明类型的小说源误判成漫画并缓存下来，
/// 不重算的话误判会一直留着、正文一直按漫画加载。只在有变化时落盘。
private func repairSourceMediaTypes() {
    var sourcesChanged = false
    for i in sources.indices {
        let kind = BookSource.inferMediaType(
            type: sources[i].bookSourceType,
            declared: sources[i].bookSourceTypeDeclared,
            name: sources[i].bookSourceName,
            group: sources[i].group,
            rawJSON: sources[i].rawJSON)
        if sources[i].mediaKindRaw != kind.rawValue {
            sources[i].mediaKindRaw = kind.rawValue
            sourcesChanged = true
        }
        // 旧存档没存 declared 标记：rawJSON 里有这个键就回填，
        // 之后启动走快速路径，不再为判类型解析整份 rawJSON。
        // 值是字符串（如 "2"）时旧解析读成 0，一并按判定结果归一化。
        if !sources[i].bookSourceTypeDeclared,
           sources[i].rawJSON.contains("\"bookSourceType\"") {
            sources[i].bookSourceTypeDeclared = true
            let code: Int
            switch kind {
            case .audio: code = 1
            case .comic: code = 2
            case .ebook: code = 3
            case .video: code = 4
            case .novel: code = 0
            }
            sources[i].bookSourceType = code
            sourcesChanged = true
        }
    }
    if sourcesChanged { Persistence.save(sources, name: "sources") }
    var shelfChanged = false
    for i in shelf.indices where !shelf[i].book.sourceUrl.hasPrefix("local://") {
        guard let source = sources.first(where: {
            $0.bookSourceUrl == shelf[i].book.sourceUrl
        }) else { continue }
        // 书类型按每本书内容判定/手动改，源类型只作默认：
        // 不再拿源类型回写覆盖藏书里的书（混合源会串类型）。
        _ = source
        let cleanIntro = shelf[i].book.intro.strippedHTMLText
        if shelf[i].book.intro != cleanIntro {
            shelf[i].book.intro = cleanIntro
            shelfChanged = true
        }
    }
    if shelfChanged { Persistence.save(shelf, name: "shelf") }
}

/// v18 阅读界面迁移（只跑一次）：底部常驻「本章剩余 N 页」后，
/// 旧默认的页脚页码关掉避免两行页码叠在一起；用户之后可在
/// 设置「页眉页脚」里重新打开，不再被迁移覆盖。
private func migrateReaderV18() {
    let key = "fuye.readerV18Migrated"
    guard !UserDefaults.standard.bool(forKey: key) else { return }
    UserDefaults.standard.set(true, forKey: key)
    if readerSettings.footerPage {
        readerSettings.footerPage = false
    }
}

var currentSource: BookSource? {
// 存档源须启用且有发现规则才优先：无发现规则的源被引擎静默返回空分类，
// 发现页整页空白且该源不在选源抽屉里，用户看不出问题。
if let stored = sources.first(where: { $0.bookSourceUrl == currentSourceUrl }),
   stored.enabled, stored.hasExplore {
return stored
}
return sources.first(where: { $0.enabled && $0.hasExplore })
    ?? sources.first { $0.bookSourceUrl == currentSourceUrl }
    ?? sources.first(where: \.enabled)
}

func source(for book: Book) -> BookSource? {
sources.first { $0.bookSourceUrl == book.sourceUrl} ?? currentSource
}

/// 打开界面用的最终类型：手动改（记住）> 按书内容判定 > 源类型默认。
func effectiveMediaType(for book: Book, chapters: [Chapter] = []) -> MediaType {
    if let raw = mediaOverrides[book.id],
       let type = MediaType(rawValue: raw) { return type }
    var copy = book
    copy.mediaOverrideRaw = mediaOverrides[book.id]
    return copy.effectiveMediaType(chapters: chapters)
}

/// 手动改类型并记住；传 nil 回到自动判定。藏书里的同一本同步。
func setMediaOverride(_ type: MediaType?, for book: Book) {
    if let type {
        mediaOverrides[book.id] = type.rawValue
    } else {
        mediaOverrides.removeValue(forKey: book.id)
    }
    for i in shelf.indices where shelf[i].book.id == book.id {
        shelf[i].book.mediaOverrideRaw = type?.rawValue
    }
}

// MARK: - 藏书 / 接着读

func isOnShelf(_ book: Book) -> Bool { shelf.contains { $0.id == book.id}}

func toggleShelf(_ book: Book) {
if isOnShelf(book) {
shelf.removeAll { $0.id == book.id}
} else {
// 手动加入才进藏书；此前读过的进度从历史带上，不丢。
shelf.insert(ShelfEntry(book: book, progress: progressHistory[book.id]?.progress), at: 0)
}
}

/// 这本书的进度：藏书里有以藏书为准，没有看阅读历史。
func progress(for book: Book) -> ReadingProgress? {
shelf.first { $0.id == book.id }?.progress ?? progressHistory[book.id]?.progress
}

/// 记阅读进度：只写历史；已在藏书的同步更新藏书条目。
/// 不在藏书绝不自动补进——进藏书只有手动加入一条路。
func recordProgress(book: Book, progress: ReadingProgress) {
if let old = progressHistory[book.id]?.progress,
   old.chapterIndex == progress.chapterIndex,
   old.pageIndex == progress.pageIndex,
   progressHistory[book.id]?.book == book {
    progressHistory[book.id]?.progress = progress
    return
}
progressHistory[book.id] = ShelfEntry(book: book, progress: progress)
if progressHistory.count > 300 {
    let keep = progressHistory.values
        .sorted { ($0.progress?.lastReadAt ?? $0.addedAt) > ($1.progress?.lastReadAt ?? $1.addedAt) }
        .prefix(300)
    progressHistory = Dictionary(uniqueKeysWithValues: keep.map { ($0.id, $0) })
}
Persistence.save(progressHistory, name: "readingProgressHistory")
if let i = shelf.firstIndex(where: { $0.id == book.id}) {
// 同章同页不重复发布：单体 store 任一发布全树失效，
// 阅读首帧后连发会把主线程拖饱和。合并为一次赋值只发一次。
if let old = shelf[i].progress,
   old.chapterIndex == progress.chapterIndex,
   old.pageIndex == progress.pageIndex,
   shelf[i].book == book { return }
var entry = shelf[i]
entry.progress = progress
entry.book = book
shelf[i] = entry
}
}

/// 清理本地数据时连阅读历史一起清，不留残进度。
func clearProgressHistory() {
progressHistory = [:]
Persistence.save(progressHistory, name: "readingProgressHistory")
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
nonisolated static func parseSourcesDetailed(fromJSON text: String) -> ParsedSources {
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
        // bookSourceType 明确写了（含 0=文本）就无条件信任，不再按
        // 规则特征猜（小说源曾因封面规则含 img 被误判漫画）。
        // 值可能是数字也可能是字符串，两种都认。
        let declaredType = item["bookSourceType"] != nil
        let type = (item["bookSourceType"] as? NSNumber)?.intValue
            ?? Int((item["bookSourceType"] as? String)?
                .trimmingCharacters(in: .whitespaces) ?? "") ?? 0
        let group = (item["bookSourceGroup"] as? String) ?? ""
        var source = BookSource(
            bookSourceName: name,
            bookSourceUrl: url,
            bookSourceType: type,
            bookSourceTypeDeclared: declaredType,
            enabled: (item["enabled"] as? NSNumber)?.boolValue ?? true,
            rawJSON: raw,
            group: group,
            loginUrl: (item["loginUrl"] as? String) ?? "",
            searchUrl: (item["searchUrl"] as? String) ?? "",
            exploreUrl: (item["exploreUrl"] as? String) ?? "",
            enabledExplore: (item["enabledExplore"] as? NSNumber)?.boolValue ?? true,
            customOrder: (item["customOrder"] as? NSNumber)?.intValue ?? 0)
        // 类型在解析时算一次并缓存，列表渲染不再扫描 rawJSON。
        source.mediaKindRaw = BookSource.inferMediaType(
            type: type, declared: declaredType,
            name: name, group: group, rawJSON: raw).rawValue
        result.sources.append(source)
    }
    return result
}

static func parseSources(fromJSON text: String) -> [BookSource] {
    parseSourcesDetailed(fromJSON: text).sources
}

/// 后台解析几百书源 JSON（每源还要回序列化 rawJSON），不堵主线程；
/// 识别页/藏书误选书源等大文本入口走这里。
nonisolated static func parseSourcesAsync(fromJSON text: String) async -> ParsedSources {
    await Task.detached(priority: .userInitiated) {
        parseSourcesDetailed(fromJSON: text)
    }.value
}

/// 添加识别页勾选的书源。updateExisting 时同地址覆盖更新（保留启用状态与检测结果），
/// 否则跳过。返回 (added, updated, skipped)。
@discardableResult
func addSources(_ selected: [BookSource], updateExisting: Bool = false)
    -> (added: Int, updated: Int, skipped: Int) {
    // 本地副本 + 地址索引一次算完、整表只赋值一次：
    // 逐条 append/下标赋值会连发 @Published 重绘与整份 sources 落盘，
    // 几百源一次性添加时是 O(n) 次全量刷新。
    var next = sources
    var indexByUrl: [String: Int] = [:]
    indexByUrl.reserveCapacity(next.count + selected.count)
    for (i, source) in next.enumerated() { indexByUrl[source.bookSourceUrl] = i }
    var added = 0, updated = 0, skipped = 0
    for source in selected {
        if let i = indexByUrl[source.bookSourceUrl] {
            if updateExisting {
                var merged = source
                merged.enabled = next[i].enabled
                // 识别页刚测出的结果优先；没测过（unknown）才保留旧结果。
                if merged.lastCheckStatus == .unknown {
                    merged.lastCheckStatus = next[i].lastCheckStatus
                    merged.lastCheckLatencyMs = next[i].lastCheckLatencyMs
                    merged.lastCheckMessage = next[i].lastCheckMessage
                    merged.lastCheckAt = next[i].lastCheckAt
                }
                next[i] = merged
                updated += 1
            } else {
                skipped += 1
            }
        } else {
            indexByUrl[source.bookSourceUrl] = next.count
            next.append(source)
            added += 1
        }
    }
    if added > 0 || updated > 0 { sources = next }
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
    var next = sources
    for i in next.indices { next[i].enabled = on }
    sources = next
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
                let (_, response) = try await URLSession.sourceSites.sourceData(for: request)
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

/// 批量检测全部启用源（并发取检测配置），可取消。
/// 结果攒批写回（每 16 个或结束时整表赋值一次），进度也随批更新：
/// 逐个写回会连发整表重绘 + 整份 sources 编码落盘，几百源时明显卡顿。
func batchCheckSources() async {
    let targets = sources.filter(\.enabled)
    batchCheckTotal = targets.count
    batchCheckDone = 0
    defer { batchCheckTotal = 0; batchCheckDone = 0 }
    let concurrency = max(1, min(checkConfig.concurrency, 16))
    var pending: [(String, ProbeResult)] = []
    var done = 0
    func flush() {
        guard !pending.isEmpty else { return }
        var next = sources
        var indexById: [String: Int] = [:]
        for (i, source) in next.enumerated() { indexById[source.id] = i }
        for (id, result) in pending {
            guard let i = indexById[id] else { continue }
            next[i].lastCheckStatus = result.status
            next[i].lastCheckLatencyMs = result.latencyMs
            next[i].lastCheckMessage = result.summary
            next[i].lastCheckAt = Date()
        }
        pending.removeAll(keepingCapacity: true)
        sources = next
        batchCheckDone = done
    }
    var index = 0
    await withTaskGroup(of: (String, ProbeResult).self) { group in
        func enqueueNext() {
            guard index < targets.count else { return }
            let source = targets[index]
            index += 1
            group.addTask { [weak self] in
                guard let self else {
                    return (source.id, ProbeResult(status: .failed, latencyMs: 0))
                }
                return (source.id, await self.probeDetailed(source))
            }
        }
        for _ in 0..<min(concurrency, targets.count) { enqueueNext() }
        for await result in group {
            if Task.isCancelled { break }
            pending.append(result)
            done += 1
            if pending.count >= 16 { flush() }
            enqueueNext()
        }
    }
    flush()
    batchCheckDone = done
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
/// 登录/书源设置后：清该源发现缓存并重拉。旧逻辑登录完不失效不重拉，
/// 发现页仍停在未登录的空分类/空书单，看起来像登录没生效。
func invalidateDiscoverAndReload(source: BookSource) async {
discoverCategoryCache[source.id] = nil
discoverBookCache = discoverBookCache.filter { !$0.key.hasPrefix(source.id + "|") }
guard currentSource?.id == source.id else { return }
categories = []
selectedCategory = nil
discoverBooks = []
discoverPage = 1
discoverHasMore = true
lastError = nil
await loadDiscover(reportErrorIfStale: true)
}

func loadDiscover(reportErrorIfStale: Bool = false) async {
if isLoadingDiscover {
discoverReloadPending = true
discoverReloadReportError = discoverReloadReportError || reportErrorIfStale
return
}
isLoadingDiscover = true
defer { isLoadingDiscover = false }
var reportError = reportErrorIfStale
repeat {
discoverReloadPending = false
await loadDiscoverOnce(reportErrorIfStale: reportError)
reportError = discoverReloadReportError
discoverReloadReportError = false
} while discoverReloadPending && !Task.isCancelled
}

private func loadDiscoverOnce(reportErrorIfStale: Bool) async {
guard let source = currentSource else {
categories = []
selectedCategory = nil
discoverBooks = []
discoverPage = 1
discoverHasMore = false
return
}
let hadBooks = !discoverBooks.isEmpty
// 缓存秒显：分类/书单先上屏，网络回来再替换，不整页转圈等。
if categories.isEmpty, let cached = discoverCategoryCache[source.id] {
categories = cached
if selectedCategory == nil || !categories.contains(selectedCategory!) {
selectedCategory = categories.first
}
}
if discoverBooks.isEmpty, let cat = selectedCategory,
   let cached = discoverBookCache[source.id + "|" + cat.id] {
discoverBooks = cached
}
do {
let loadedCategories = Self.organizeCategories(
    try await engine.discoverCategories(source: source))
// 加载途中已换源：这轮结果作废，待重拉按新源再拉，不覆盖新源状态。
guard currentSource?.id == source.id else {
discoverReloadPending = true
return
}
categories = loadedCategories
discoverCategoryCache[source.id] = loadedCategories
if selectedCategory == nil || !categories.contains(selectedCategory!) {
selectedCategory = categories.first
}
discoverPage = 1
discoverHasMore = true
if let cat = selectedCategory {
var books = try await engine.discoverBooks(source: source, category: cat, page: 1)
if books.isEmpty {
for next in categories.drop(while: { $0 != cat }).dropFirst().prefix(3) {
let nextBooks = try await engine.discoverBooks(source: source, category: next, page: 1)
if !nextBooks.isEmpty {
guard currentSource?.id == source.id else {
discoverReloadPending = true
return
}
selectedCategory = next; books = nextBooks; break
}
}
}
guard currentSource?.id == source.id else {
discoverReloadPending = true
return
}
discoverBooks = books
if let cat = selectedCategory, !books.isEmpty {
discoverBookCache[source.id + "|" + cat.id] = books
}
discoverHasMore = !discoverBooks.isEmpty
} else {
discoverBooks = []
discoverHasMore = false
}
// 分类/书单为空不是成功：如实报错给重试入口，不再 lastError=nil
// 假装「这个分类暂时没有书」整页空白无从恢复。
if categories.isEmpty {
lastError = "当前书源没有返回发现分类，可重试或换源"
} else if discoverBooks.isEmpty {
lastError = "当前书源没有返回书籍，可重试或换源"
} else {
lastError = nil
}
} catch {
if Self.isCancellation(error) {
// 取消且无书：记待重拉，页面回来/下一轮触发时能恢复，
// 不把取消当成功留整页空白。
if discoverBooks.isEmpty { discoverReloadPending = true }
return
}
// 同分类已有书单时刷新失败不弹横幅（书还在看，TLS 等瞬时错误
// 已在网络层自动重试）；无书或刚切分类才如实报错。
if hadBooks && !reportErrorIfStale { return }
lastError = Self.discoverErrorMessage(error)
}
}

/// 发现页错误文案：TLS 类给可行动提示，不把系统原文甩给用户。
nonisolated static func discoverErrorMessage(_ error: Error) -> String {
if BoundedResponseLoader.isTLSFailure(error) {
return "书源安全连接失败（已自动重试），可稍后再试或换源"
}
return error.localizedDescription
}

/// 取消不是失败：切源/切分类/页面消失取消在途请求时，
/// CancellationError 不弹给用户（曾显示「Swift.CancellationError 错误1」）。
nonisolated static func isCancellation(_ error: Error) -> Bool {
error is CancellationError
|| (error as? URLError)?.code == .cancelled
|| error.localizedDescription.contains("CancellationError")
}

/// 切分类：只换分类与书单，版式与书源不变。分类已在手时不重拉分类，
/// 只拉该分类书单；缓存命中先秒显再后台刷新。
func selectCategory(_ category: DiscoverCategory) async {
if selectedCategory == category && !discoverBooks.isEmpty { return }
selectedCategory = category
recordCategoryUse(category)
guard let source = currentSource, categories.contains(category) else {
await loadDiscover(reportErrorIfStale: true)
return
}
if let cached = discoverBookCache[source.id + "|" + category.id] {
discoverBooks = cached
discoverPage = 1
discoverHasMore = true
}
do {
let books = try await engine.discoverBooks(
    source: source, category: category, page: 1)
guard currentSource?.id == source.id, selectedCategory == category else { return }
if !books.isEmpty {
discoverBooks = books
discoverBookCache[source.id + "|" + category.id] = books
discoverPage = 1
discoverHasMore = true
lastError = nil
} else if discoverBooks.isEmpty {
lastError = "当前书源没有返回书籍，可重试或换源"
}
} catch {
if Self.isCancellation(error) { return }
if discoverBooks.isEmpty {
lastError = Self.discoverErrorMessage(error)
}
}
}

/// 换源：清掉旧源分类/书单后整套重拉，避免旧分类残留。
func switchSource(_ source: BookSource) async {
// 同源但书单为空也要重拉：旧逻辑只看分类非空，分类在、书没了时
// 点当前源毫无反应，整页空白恢复不了。
if currentSource?.id == source.id && !discoverBooks.isEmpty { return }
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
guard pushedDepth == 0 else { return } // 被详情/阅读覆盖时不后台翻页自喂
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
if Self.isCancellation(error) { return }
// 加载更多失败不弹横幅：现有书单还在，页码不前进，下滑会再试。
if !discoverBooks.isEmpty { return }
lastError = Self.discoverErrorMessage(error)
}
}


// MARK: - 聚合分类整理

/// 功能项关键词：个人中心/登录等不是书单分类，不进各版式分类列表。
nonisolated private static let functionalKeywords = [
    "个人中心", "我的", "登录", "登陆", "注册", "签到", "书架",
    "历史记录", "阅读记录", "设置", "会员", "充值", "客服", "反馈", "我的收藏", "收藏夹",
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
        // 榜单分类先行：「收藏榜」等含功能词的榜单不能被功能过滤误杀。
        let isRanking = rankingKeywords.contains(where: { name.contains($0) })
        if !isRanking,
           functionalKeywords.contains(where: { name.contains($0) }) { continue }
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

struct SearchGroup: Identifiable, Equatable {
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
let currentGroups = update.groups
update.groups = await Task.detached(priority: .userInitiated) {
Self.merge(groups: currentGroups, books: books, keyword: keyword)
}.value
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

/// 合并同书多源并排序：字典索引 O(n)，归一化键/排名只算一次；
/// nonisolated + 调用方 detached 执行，不占主线程（原版每本书线性扫全组、
/// 排序比较里反复 normalize，且在 MainActor 上跑，搜索滚动卡顿来源之一）。
nonisolated private static func merge(groups: [SearchGroup], books: [Book], keyword: String) -> [SearchGroup] {
var groups = groups
var indexByKey: [String: Int] = [:]
indexByKey.reserveCapacity(groups.count + books.count)
for (i, group) in groups.enumerated() {
indexByKey[normalize(group.title) + "|" + normalize(group.author)] = i
}
for book in books {
let key = normalize(book.title) + "|" + normalize(book.author)
if let i = indexByKey[key] {
if !groups[i].books.contains(where: { $0.sourceUrl == book.sourceUrl}) {
groups[i].books.append(book)
}
} else {
indexByKey[key] = groups.count
groups.append(SearchGroup(title: book.title, author: book.author, books: [book]))
}
}
let kw = normalize(keyword)
// 排名预计算：精确 > 前缀 > 来源数，排序比较只读整数。
let ranked = groups.map { group -> (rank: Int, count: Int, group: SearchGroup) in
let title = normalize(group.title)
let rank = title == kw ? 0 : (title.hasPrefix(kw) ? 1 : 2)
return (rank, group.books.count, group)
}
return ranked.sorted {
$0.rank != $1.rank ? $0.rank < $1.rank : $0.count > $1.count
}.map(\.group)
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
