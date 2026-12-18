import CryptoKit
import Foundation

/// 套件依赖的宿主包类型与缓存仓库（zip 未包含），浮页侧真实实现：
/// 详情/目录/章节包均为可落盘的 Codable 载体，只存书源真实返回数据；
/// ChapterFetcher 负责正文多页拼接与清洗，ChapterCacheRepository 落盘。

enum StorageLocations {
    private static var base: URL {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("SuiteEngine", isDirectory: true)
    }
    static func directory(_ name: String) -> URL {
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var support: URL { directory("Support") }
    static var bookSourcesFile: URL { support.appendingPathComponent("book_sources.json") }
    static var tocCache: URL { directory("TOCCache") }
    static var bookInfoCache: URL { directory("BookInfoCache") }
    static var chapterCache: URL { directory("ChapterCache") }
}

enum DiskWriteTally {
    static func record(_ name: String, reason: String, bytes: Int) {
        AppLogger.cache("disk write", context: ["tally": name, "reason": reason, "bytes": bytes])
    }
}

final class CacheAutoCleaner: @unchecked Sendable {
    static let shared = CacheAutoCleaner()
    func noteWrite(bytes: Int) {}
}

// MARK: - 包类型

struct BookInfoPackage: Codable {
    var sourceId: UUID
    var sourceName: String
    var bookURL: String
    var name: String
    var author: String
    var intro: String
    var coverUrl: String
    var tocUrl: String
    var wordCount: String
    var lastChapter: String
    var kind: String
    var runtimeVariables: [String: String]?
    var rawHTMLFilename: String?
    var savedAt: Date
    var tocHtml: String? = nil

    var onlineBook: OnlineBook {
        OnlineBook(
            name: name, author: author, intro: intro, coverUrl: coverUrl,
            bookUrl: bookURL, tocUrl: tocUrl, wordCount: wordCount,
            lastChapter: lastChapter, kind: kind, sourceId: sourceId,
            sourceName: sourceName, runtimeVariables: runtimeVariables,
            tocHtml: tocHtml)
    }

    /// 详情空字段用搜索/发现阶段已知值补齐（Legado analyzeBookInfo 语义）；
    /// canReName 为真时详情书名优先，否则保留已知书名。
    func merging(searchResult known: OnlineBook?, canReName: Bool) -> BookInfoPackage {
        guard let known else { return self }
        var merged = self
        if !canReName, !known.name.isEmpty { merged.name = known.name }
        if merged.name.isEmpty { merged.name = known.name }
        if merged.author.isEmpty { merged.author = known.author }
        if merged.intro.isEmpty { merged.intro = known.intro }
        if merged.coverUrl.isEmpty { merged.coverUrl = known.coverUrl }
        if merged.tocUrl.isEmpty { merged.tocUrl = known.tocUrl }
        if merged.wordCount.isEmpty { merged.wordCount = known.wordCount }
        if merged.lastChapter.isEmpty { merged.lastChapter = known.lastChapter }
        if merged.kind.isEmpty { merged.kind = known.kind }
        if merged.runtimeVariables == nil { merged.runtimeVariables = known.runtimeVariables }
        if merged.tocHtml == nil { merged.tocHtml = known.tocHtml }
        return merged
    }
}

struct TOCPackage: Codable {
    var sourceId: UUID
    var sourceName: String
    var tocURL: String
    var runtimeVariables: [String: String]?
    var chapters: [OnlineChapterRef]
    var rawHTMLFilename: String?
    var savedAt: Date
}

enum ChapterPackageState: String, Codable {
    case cached, failed, pending
}

struct ChapterPackage: Codable {
    var bookId: UUID
    var chapterIndex: Int
    var sourceURL: String
    var tocTitle: String
    var canonicalTitle: String?
    var content: String
    var contentChecksum: String
    var rawHTMLFilename: String?
    var normalizedHTMLFilename: String?
    var savedAt: Date
    var state: ChapterPackageState
    var failureReason: String?
}

struct ChapterParsePayload {
    var content: String
    var title: String
    var sourceMatched: Bool
    var isPay: Bool
    var runtimeVariables: [String: String]? = nil
}

struct ChapterBuildResult {
    var package: ChapterPackage
    var rawHTML: String?
    var normalizedHTML: String?
}

enum ChapterCacheWriteError: LocalizedError {
    case verificationFailed
    var errorDescription: String? { "章节缓存写入校验失败" }
}

extension ReaderHTMLUtilities.LegadoReviewContext {
    var runtimeVariables: [String: String]? { nil }
    func withRuntimeVariables(_ variables: [String: String]?)
        -> ReaderHTMLUtilities.LegadoReviewContext { self }
    func withChapter(_ ref: OnlineChapterRef)
        -> ReaderHTMLUtilities.LegadoReviewContext { self }
}

// MARK: - 章节缓存仓库

final class ChapterCacheRepository: @unchecked Sendable {
    private let lock = NSLock()

    private func directory(bookId: UUID) -> URL {
        let dir = StorageLocations.chapterCache
            .appendingPathComponent(bookId.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func packageURL(bookId: UUID, chapterIndex: Int) -> URL {
        directory(bookId: bookId).appendingPathComponent("\(chapterIndex).json")
    }

    @discardableResult
    func saveChapterPackageToCache(
        _ package: ChapterPackage, rawHTML: String?, normalizedHTML: String?
    ) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let url = packageURL(bookId: package.bookId, chapterIndex: package.chapterIndex)
        let data = try JSONEncoder().encode(package)
        try data.write(to: url, options: .atomic)
        if let rawHTML {
            try? rawHTML.write(
                to: directory(bookId: package.bookId)
                    .appendingPathComponent("\(package.chapterIndex).raw.html"),
                atomically: true, encoding: .utf8)
        }
        if let normalizedHTML {
            try? normalizedHTML.write(
                to: directory(bookId: package.bookId)
                    .appendingPathComponent("\(package.chapterIndex).normalized.xhtml"),
                atomically: true, encoding: .utf8)
        }
        return url.path
    }

    @discardableResult
    func saveToCache(
        content: String, bookId: UUID, chapterIndex: Int,
        sourceURL: String?, tocTitle: String?, extractedTitle: String?,
        rawHTML: String?, storeNormalizedHTML: Bool
    ) throws -> String {
        let checksum = SHA256.hash(data: Data(content.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let package = ChapterPackage(
            bookId: bookId, chapterIndex: chapterIndex,
            sourceURL: sourceURL ?? "", tocTitle: tocTitle ?? "",
            canonicalTitle: extractedTitle, content: content,
            contentChecksum: checksum,
            rawHTMLFilename: rawHTML == nil ? nil : "\(chapterIndex).raw.html",
            normalizedHTMLFilename: storeNormalizedHTML
                ? "\(chapterIndex).normalized.xhtml" : nil,
            savedAt: Date(), state: .cached, failureReason: nil)
        return try saveChapterPackageToCache(
            package, rawHTML: rawHTML,
            normalizedHTML: storeNormalizedHTML ? content : nil)
    }

    func loadChapterPackageSync(
        bookId: UUID, chapterIndex: Int,
        expectedSourceURL: String?, expectedTOCTitle: String?
    ) -> ChapterPackage? {
        lock.lock()
        defer { lock.unlock() }
        let url = packageURL(bookId: bookId, chapterIndex: chapterIndex)
        guard let data = try? Data(contentsOf: url),
              let package = try? JSONDecoder().decode(ChapterPackage.self, from: data)
        else { return nil }
        if let expectedSourceURL, !expectedSourceURL.isEmpty,
           package.sourceURL != expectedSourceURL { return nil }
        if let expectedTOCTitle, !expectedTOCTitle.isEmpty,
           package.tocTitle != expectedTOCTitle { return nil }
        return package
    }

    func loadNormalizedChapterHTMLSync(
        bookId: UUID, chapterIndex: Int,
        expectedSourceURL: String?, expectedTOCTitle: String?
    ) -> String? {
        guard loadChapterPackageSync(
            bookId: bookId, chapterIndex: chapterIndex,
            expectedSourceURL: expectedSourceURL,
            expectedTOCTitle: expectedTOCTitle) != nil else { return nil }
        let url = directory(bookId: bookId)
            .appendingPathComponent("\(chapterIndex).normalized.xhtml")
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func isChapterCached(
        bookId: UUID, chapterIndex: Int,
        expectedSourceURL: String?, expectedTOCTitle: String?
    ) -> Bool {
        loadChapterPackageSync(
            bookId: bookId, chapterIndex: chapterIndex,
            expectedSourceURL: expectedSourceURL,
            expectedTOCTitle: expectedTOCTitle)?.state == .cached
    }

    func cachedChapterIndices(bookId: UUID, refs: [OnlineChapterRef]) -> Set<Int> {
        Set(refs.filter {
            isChapterCached(bookId: bookId, chapterIndex: $0.index,
                            expectedSourceURL: $0.url, expectedTOCTitle: $0.title)
        }.map(\.index))
    }

    func clearChapterCache(bookId: UUID, chapterIndex: Int) {
        lock.lock()
        defer { lock.unlock() }
        for suffix in ["json", "raw.html", "normalized.xhtml"] {
            try? FileManager.default.removeItem(
                at: directory(bookId: bookId)
                    .appendingPathComponent("\(chapterIndex).\(suffix)"))
        }
    }

    func clearAllChapterCache(bookId: UUID) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: directory(bookId: bookId))
    }

    func loadCachedChapterMetadataSync(
        bookId: UUID, chapterIndex: Int
    ) -> CachedChapterMetadata? {
        guard let package = loadChapterPackageSync(
            bookId: bookId, chapterIndex: chapterIndex,
            expectedSourceURL: nil, expectedTOCTitle: nil) else { return nil }
        return CachedChapterMetadata(
            sourceURL: package.sourceURL, tocTitle: package.tocTitle,
            extractedTitle: package.canonicalTitle,
            contentChecksum: package.contentChecksum,
            savedAt: package.savedAt, state: package.state,
            failureReason: package.failureReason)
    }
}

// MARK: - 正文构建

final class ChapterFetcher: @unchecked Sendable {
    static let shared = ChapterFetcher()

    struct ChapterRequestSpec {
        var url: String
        var method: String = "GET"
        var body: String?
        var headers: [String: String] = [:]
        var referer: String?
        var charset: String?
        var useWebView: Bool = false
        var webViewDelayMs: Int = 0
    }

    /// 解析章节 URL 后缀 `,{json}` 选项（method/body/headers/webView 等），
    /// 与 Legado AnalyzeUrl 的选项语义对齐；无选项时原样返回。
    func parseChapterRequest(_ raw: String) -> ChapterRequestSpec {
        var spec = ChapterRequestSpec(url: raw)
        guard let brace = raw.range(of: ",{") else { return spec }
        let suffix = String(raw[brace.lowerBound...])
        guard let object = ReaderHTMLUtilities.legadoClickConfigObject(
            fromConfigSuffix: suffix) else { return spec }
        spec.url = String(raw[..<brace.lowerBound])
        if let method = object["method"] as? String { spec.method = method.uppercased() }
        if let body = object["body"] as? String { spec.body = body }
        if let headers = object["headers"] as? [String: Any] {
            spec.headers = headers.compactMapValues { $0 as? String }
        }
        if let charset = object["charset"] as? String { spec.charset = charset }
        if let webView = object["webView"] as? Bool { spec.useWebView = webView }
        if let delay = object["webViewDelayTime"] as? Int { spec.webViewDelayMs = delay }
        if let delay = object["webViewDelay"] as? Int { spec.webViewDelayMs = delay }
        spec.referer = spec.headers["Referer"] ?? spec.headers["referer"]
        return spec
    }

    /// 正文清洗：统一换行、去行首尾空白、折叠连续空行。
    /// 不删内容行，不改写文字。
    func cleanChapterContent(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        var lines: [String] = []
        var lastWasBlank = true
        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !lastWasBlank { lines.append("") }
                lastWasBlank = true
            } else {
                lines.append(line)
                lastWasBlank = false
            }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// 无正文规则时的启发式单页提取（套件 WebNovelParser）。
    func extractWebContentSinglePage(html: String, pageURL: String) async -> String {
        WebNovelParser.extractContent(html: html, pageURL: pageURL)
    }

    func extractNextPageURL(html: String, currentURL: String, baseURL: String) -> String {
        WebNovelParser.extractNextPageURL(html: html, currentURL: currentURL)
    }

    /// 多页正文构建：解析首屏 → 按 nextContentUrl 逐页抓取拼接，
    /// 直到无下一页、回到已见 URL、或达到页数上限。拼接只用书源真实返回文本。
    func buildChapterPackage(
        bookId: UUID,
        chapterIndex: Int,
        sourceURL: String,
        tocTitle: String,
        initialHTML: String,
        initialURL: URL,
        initialBaseURL: String,
        reviewContext: ReaderHTMLUtilities.LegadoReviewContext?,
        nextChapterURL: String?,
        parsePage: @Sendable (String, String, String) async throws -> ChapterParsePayload,
        extractNextURLs: @Sendable (String, String, String) async -> [String],
        fetchNextPageHTML: @Sendable (String) async throws -> String
    ) async throws -> ChapterBuildResult {
        var contents: [String] = []
        var canonicalTitle: String?
        var html = initialHTML
        var baseURL = initialBaseURL
        var ruleURL = sourceURL
        var seen = Set<String>([initialURL.absoluteString, sourceURL])
        if let nextChapterURL { seen.insert(nextChapterURL) }

        for _ in 0..<50 {
            let payload = try await parsePage(html, baseURL, ruleURL)
            let cleaned = cleanChapterContent(payload.content)
            if !cleaned.isEmpty { contents.append(cleaned) }
            if canonicalTitle == nil, !payload.title.isEmpty {
                canonicalTitle = payload.title
            }
            let nextURLs = await extractNextURLs(html, baseURL, ruleURL)
            guard let next = nextURLs.first(where: { !seen.contains($0) }) else { break }
            seen.insert(next)
            html = try await fetchNextPageHTML(next)
            baseURL = next
            ruleURL = next
        }

        let content = contents.joined(separator: "\n")
        let checksum = SHA256.hash(data: Data(content.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let package = ChapterPackage(
            bookId: bookId, chapterIndex: chapterIndex, sourceURL: sourceURL,
            tocTitle: tocTitle, canonicalTitle: canonicalTitle, content: content,
            contentChecksum: checksum,
            rawHTMLFilename: "\(chapterIndex).raw.html",
            normalizedHTMLFilename: "\(chapterIndex).normalized.xhtml",
            savedAt: Date(), state: .cached, failureReason: nil)
        return ChapterBuildResult(
            package: package, rawHTML: initialHTML, normalizedHTML: content)
    }
}
