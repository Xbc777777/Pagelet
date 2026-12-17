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

/// 解析 Legado 3.0 书源 JSON（单个对象或数组），只解析不入库。
static func parseSources(fromJSON text: String) -> [BookSource] {
let trimmed = text.trimmingCharacters(in:.whitespacesAndNewlines)
.replacingOccurrences(of: "\u{FEFF}", with: "")
guard let data = trimmed.data(using:.utf8),
let object = try? JSONSerialization.jsonObject(with: data) else { return []}
let items: [[String: Any]]
if let array = object as? [[String: Any]] { items = array}
else if let single = object as? [String: Any] { items = [single]}
else { return []}
return items.compactMap { item in
guard let name = item["bookSourceName"] as? String,
let url = item["bookSourceUrl"] as? String,!url.isEmpty else { return nil}
let raw = (try? JSONSerialization.data(withJSONObject: item))
.flatMap { String(data: $0, encoding:.utf8)} ?? ""
return BookSource(
bookSourceName: name,
bookSourceUrl: url,
bookSourceType: (item["bookSourceType"] as? NSNumber)?.intValue ?? 0,
enabled: (item["enabled"] as? NSNumber)?.boolValue ?? true,
rawJSON: raw)
}
}

/// 添加识别页勾选的书源，已存在的跳过。返回 (added, skipped)。
@discardableResult
func addSources(_ selected: [BookSource]) -> (added: Int, skipped: Int) {
var added = 0, skipped = 0
for source in selected {
if sources.contains(where: { $0.bookSourceUrl == source.bookSourceUrl}) {
skipped += 1
} else {
sources.append(source)
added += 1
}
}
if currentSourceUrl == nil { currentSourceUrl = sources.first(where: \.enabled)?.bookSourceUrl}
return (added, skipped)
}

/// 单源检测：按检测配置跑开启项，任一步断如实报原因。
func probe(_ source: BookSource) async -> (ok: Bool, latencyMs: Int, error: String?) {
let start = Date()
func done(_ ok: Bool, _ error: String?) -> (Bool, Int, String?) {
(ok, Int(Date().timeIntervalSince(start) * 1000), error)
}
let config = checkConfig
var seed: Book?
if config.checkSearch || config.checkInfo || config.checkToc || config.checkContent {
do {
let results = try await withTimeout(config.timeoutSeconds) {
try await self.engine.search(source: source, keyword: config.keyword, page: 1)
}
if results.isEmpty {
return done(false, "搜索无结果，可能需要登录或规则已失效")
}
seed = results.first
} catch {
return done(false, "搜索失败：\(error.localizedDescription)")
}
}
if config.checkDiscover {
do {
let cats = try await withTimeout(config.timeoutSeconds) {
try await self.engine.discoverCategories(source: source)
}
if cats.isEmpty { return done(false, "发现无分类")}
} catch {
return done(false, "发现失败：\(error.localizedDescription)")
}
}
if config.checkInfo, let book = seed {
do {
seed = try await withTimeout(config.timeoutSeconds) {
try await self.engine.bookInfo(source: source, book: book)
}
} catch {
return done(false, "详情失败：\(error.localizedDescription)")
}
}
var chapters: [Chapter] = []
if config.checkToc || config.checkContent, let book = seed {
do {
chapters = try await withTimeout(config.timeoutSeconds) {
try await self.engine.toc(source: source, book: book)
}
if chapters.isEmpty { return done(false, "目录为空，目录规则可能已失效")}
} catch {
return done(false, "目录失败：\(error.localizedDescription)")
}
}
if config.checkContent, let book = seed, let chapter = chapters.first {
do {
let text = try await withTimeout(config.timeoutSeconds) {
try await self.engine.content(source: source, book: book, chapter: chapter)
}
if text.trimmingCharacters(in:.whitespacesAndNewlines).count < 50 {
return done(false, "正文过短，可能需要登录")
}
} catch {
return done(false, "正文失败：\(error.localizedDescription)")
}
}
return done(true, nil)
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
categories = try await engine.discoverCategories(source: source)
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

private static func normalize(_ s: String) -> String {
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
