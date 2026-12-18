import Foundation
import os
import UIKit

/// 引擎套件原本依赖宿主 App 提供的符号（日志/全局设置/搜索缓存等），
/// 套件 zip 内未包含。这里给出浮页侧的真实最小实现：
/// 日志走 os.Logger，设置走 UserDefaults，搜索缓存落盘 Application Support。
/// 不造假数据：缓存只存书源真实返回的搜索结果，按天数过期。

enum AppLogger {
    enum Level {
        case debug, info, notice, warning, error, anomaly
    }

    private static let logger = Logger(subsystem: "com.moyue.app", category: "engine")

    private static func emit(_ category: String, _ message: String,
                             error: Error?, context: [String: Any]?, level: Level) {
        var line = "[\(category)] \(message)"
        if let error { line += " error=\(error.localizedDescription)" }
        if let context, !context.isEmpty {
            line += " " + context.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        }
        switch level {
        case .debug: logger.debug("\(line, privacy: .public)")
        case .info, .notice: logger.info("\(line, privacy: .public)")
        case .warning: logger.warning("\(line, privacy: .public)")
        case .error, .anomaly: logger.error("\(line, privacy: .public)")
        }
    }

    static func error(_ message: String, error: Error? = nil,
                      context: [String: Any]? = nil, level: Level = .error) {
        emit("error", message, error: error, context: context, level: level)
    }
    static func parse(_ message: String, error: Error? = nil,
                      context: [String: Any]? = nil, level: Level = .debug) {
        emit("parse", message, error: error, context: context, level: level)
    }
    static func network(_ message: String, error: Error? = nil,
                        context: [String: Any]? = nil, level: Level = .info) {
        emit("network", message, error: error, context: context, level: level)
    }
    static func cache(_ message: String, error: Error? = nil,
                      context: [String: Any]? = nil, level: Level = .debug) {
        emit("cache", message, error: error, context: context, level: level)
    }
    static func info(_ message: String, error: Error? = nil,
                     context: [String: Any]? = nil, level: Level = .info) {
        emit("info", message, error: error, context: context, level: level)
    }
    static func render(_ message: String, error: Error? = nil,
                       context: [String: Any]? = nil, level: Level = .debug) {
        emit("render", message, error: error, context: context, level: level)
    }
    static func security(_ message: String, error: Error? = nil,
                         context: [String: Any]? = nil, level: Level = .warning) {
        emit("security", message, error: error, context: context, level: level)
    }
    static func sync(_ message: String, error: Error? = nil,
                     context: [String: Any]? = nil, level: Level = .info) {
        emit("sync", message, error: error, context: context, level: level)
    }
}

/// 套件读取的全局设置。默认值与 Legado 常见默认一致，用户侧暂无设置入口时
/// 保持默认；持久化走 UserDefaults，后续接设置页只需写同名 key。
final class GlobalSettings: @unchecked Sendable {
    static let shared = GlobalSettings()

    struct Snapshot {
        var searchCacheDays: Int
        var searchConcurrency: Int
    }

    static var snapshot: Snapshot {
        Snapshot(searchCacheDays: shared.searchCacheDays,
                 searchConcurrency: shared.searchConcurrency)
    }

    var searchCacheDays: Int {
        let value = UserDefaults.standard.integer(forKey: "suite.searchCacheDays")
        return value > 0 ? value : 7
    }

    var searchConcurrency: Int {
        let value = UserDefaults.standard.integer(forKey: "suite.searchConcurrency")
        return value > 0 ? value : 8
    }

    /// 阅读页文字颜色覆盖（套件 JS 桥读取）。浮页暂无此设置，返回空字典
    /// 表示无覆盖，书源 JS 拿到的是真实的「未设置」。
    static func persistedReaderTextColorOverrides() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: "suite.readerTextColorOverrides")
            as? [String: String] ?? [:]
    }
}

enum NetworkSearchSettings {
    static func clampedConcurrency(_ value: Int) -> Int {
        min(max(value, 1), 32)
    }
    static func clampedDownloadConcurrency(_ value: Int) -> Int {
        min(max(value, 1), 16)
    }
}

enum AppConfig {
    /// Legado AppConfig.userAgent 的桌面 Chrome 串，书源规则按此预期编写。
    static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    static let allowedURLSchemes: Set<String> = ["http", "https"]
    static let webViewJSRenderWait: TimeInterval = 3
    static let webViewExplicitJSWait: TimeInterval = 5
    static let jsRuleEngineExecutionTimeout: TimeInterval = 30
    /// 目录缓存有效期（秒）：串载小说要能拿到新章，不能永久缓存。
    static let tocCacheTTL: TimeInterval = 6 * 3600
}

/// 搜索结果缓存：按 (书源地址, 关键词) 落盘，days 天内视为新鲜。
/// 只缓存书源真实返回结果；days<=0 时不读不写。
final class SearchResultCache: @unchecked Sendable {
    static let shared = SearchResultCache()

    private struct Entry: Codable {
        var storedAt: Date
        var books: [OnlineBook]
    }

    private let lock = NSLock()

    private var directory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("SuiteSearchCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileURL(query: String, source: SuiteBookSource) -> URL {
        let key = source.bookSourceUrl + "|" + query
        var hash: UInt64 = 1469598103934665603
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return directory.appendingPathComponent(String(hash, radix: 16) + ".json")
    }

    func freshBooks(query: String, source: SuiteBookSource, days: Int) -> [OnlineBook]? {
        guard days > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(query: query, source: source)
        guard let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              Date().timeIntervalSince(entry.storedAt) < Double(days) * 86400,
              !entry.books.isEmpty else { return nil }
        return entry.books
    }

    func store(books: [OnlineBook], query: String, source: SuiteBookSource, days: Int) {
        guard days > 0, !books.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let entry = Entry(storedAt: Date(), books: books)
        if let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: fileURL(query: query, source: source), options: .atomic)
        }
    }
}

/// 宿主阅读页 HTML 工具（套件未包含）。这里实现套件实际调用的四个入口：
/// 标题压缩、HTML 片段转纯文本、图片 click 配置解析、段评/动作上下文载体。
/// 段评上下文只携带书源标识，不生成任何评论数据。
enum ReaderHTMLUtilities {
    struct LegadoReviewContext {
        var sourceName: String
        var sourceURL: String
        var sourceVariableJSON: String?
    }

    struct LegadoSourceActionContext {
        static let currentVersion = 1
        var version: Int = currentVersion
        var sourceURL: String = ""
        var runtimeVariables: [String: String] = [:]
        var script: String = ""
        var result: String = ""
        var baseURL: String = ""

        struct BookSnapshot {
            var durChapterIndex: Int = 0
            var durChapterTitle: String = ""
            var order: Int = 0
            var type: Int = 0
            var imageStyle: String = ""
            var name: String = ""
            var author: String = ""
            var coverURL: String = ""
            var bookURL: String = ""
            var tocURL: String = ""
            var abstract: String = ""
        }
        struct ChapterSnapshot {
            var index: Int = 0
            var title: String = ""
            var order: Int = 0
            var url: String = ""
            var isVip: Bool = false
        }
        var book = BookSnapshot()
        var chapter = ChapterSnapshot()
    }

    /// 标题压缩：去首尾空白、内部连续空白折一格。
    static func compactTitle(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// HTML 片段转展示纯文本：去标签、解常见实体、折空白。
    static func displayText(fromHTMLFragment fragment: String) -> String {
        var text = fragment
        if let regex = try? NSRegularExpression(pattern: "<[^>]+>") {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        return compactTitle(text)
    }

    /// 解析图片 URL 后缀 `,{json}` click 配置（GSON 宽容：单引号键）。
    /// suffix 形如 `,{"js":"..."}`；解析不出返回 nil，不猜。
    static func legadoClickConfigObject(fromConfigSuffix suffix: String) -> [String: Any]? {
        var text = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(",") { text.removeFirst() }
        guard text.hasPrefix("{") else { return nil }
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        // 单引号宽容：把 'key': 与 :'value' 的单引号换成双引号再试。
        let normalized = text.replacingOccurrences(of: "'", with: "\"")
        if let data = normalized.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        return nil
    }
}


/// 宿主本地化入口：查 Bundle 本地化表，缺失时原样返回 key
/// （套件文案多为繁中原文，浮页无对应表时如实显示原文，不编造译文）。
func localized(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// 崩溃面包屑（宿主原为 Crashlytics）：浮页无崩溃上报 SDK，
/// 只写本地日志，不外发。
enum CrashContext {
    static func breadcrumb(_ message: String) {
        AppLogger.info(message, context: ["breadcrumb": "true"])
    }
}

/// 发布节流门：至多每 minimumInterval 发布一次，尾随一次保证终态落地。
struct SearchResultPublicationGate {
    enum Decision {
        case publishNow
        case schedule(TimeInterval)
        case suppress
    }
    let minimumInterval: TimeInterval
    private var lastPublishedAt: TimeInterval?
    private var trailingScheduled = false

    init(minimumInterval: TimeInterval) {
        self.minimumInterval = minimumInterval
    }

    mutating func request(now: TimeInterval, force: Bool) -> Decision {
        if force { return .publishNow }
        guard let lastPublishedAt else { return .publishNow }
        let elapsed = now - lastPublishedAt
        if elapsed >= minimumInterval { return .publishNow }
        if trailingScheduled { return .suppress }
        trailingScheduled = true
        return .schedule(minimumInterval - elapsed)
    }

    mutating func didPublish(at now: TimeInterval) {
        lastPublishedAt = now
        trailingScheduled = false
    }
}


/// 可诊断错误：宿主日志系统读取 diagnosticDescription。
protocol DiagnosableError: Error {
    var diagnosticDescription: String { get }
}

extension DiagnosableError {
    var diagnosticDescription: String { String(describing: self) }
}

/// 后台任务持有：写盘期间申请系统后台时间，release 时结束。
final class BackgroundTaskHold: @unchecked Sendable {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private let lock = NSLock()

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.release()
        }
    }

    func release() {
        lock.lock()
        let id = identifier
        identifier = .invalid
        lock.unlock()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}

/// 主线程活动栈（宿主卡顿监控用）：浮页保留栈本身，不做卡顿上报。
enum MainThreadActivity {
    private static var stack: [String] = []
    static func push(_ stage: String) { stack.append(stage) }
    static func pop() { _ = stack.popLast() }
    static var current: String? { stack.last }
}

/// 繁简转换模式（宿主阅读设置枚举）：rawValue 即显示名键。
enum TextConversion: String, Codable, CaseIterable {
    case original = "原文"
    case toTraditional = "繁體"
    case toSimplified = "简体"
}

/// 锁保护的可变值（宿主并发工具）。
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

/// 同步等待异步结果（JS 桥阻塞语义）：deliver 一次，wait 超时返回 nil。
final class BlockingResult<Value>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: Value?
    private var delivered = false

    func deliver(_ value: Value) {
        lock.lock()
        guard !delivered else { lock.unlock(); return }
        delivered = true
        stored = value
        lock.unlock()
        semaphore.signal()
    }

    func wait(timeout: DispatchTime) -> Value? {
        guard semaphore.wait(timeout: timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// 发现分类缓存（宿主）：按源 URL 存解析后的分类，refreshExplore 时清除。
final class DiscoverKindsCache: @unchecked Sendable {
    static let shared = DiscoverKindsCache()
    private let lock = NSLock()
    private var storage: [String: [ModernParserBridge.DiscoverItem]] = [:]

    func items(sourceUrl: String) -> [ModernParserBridge.DiscoverItem]? {
        lock.lock(); defer { lock.unlock() }
        return storage[sourceUrl]
    }

    func store(_ items: [ModernParserBridge.DiscoverItem], sourceUrl: String) {
        lock.lock(); defer { lock.unlock() }
        storage[sourceUrl] = items
    }

    func removeAll(sourceUrl: String) {
        lock.lock(); defer { lock.unlock() }
        storage[sourceUrl] = nil
    }
}


extension String {
    func countMarkers(_ marker: String, ignoringCase: Bool = false) -> Int {
        guard !marker.isEmpty else { return 0 }
        let options: String.CompareOptions = ignoringCase ? [.caseInsensitive] : []
        var count = 0
        var searchRange = startIndex..<endIndex
        while let found = range(of: marker, options: options, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<endIndex
        }
        return count
    }

    func containsMarker(_ marker: String, ignoringCase: Bool = false) -> Bool {
        range(of: marker, options: ignoringCase ? [.caseInsensitive] : []) != nil
    }
}

/// 段评卡片全文恢复（宿主阅读器功能，zip 未包含）：浮页无段评卡片，
/// 正文原样返回，不拼接任何评论内容。
enum ReviewCardFullText {
    static func restoringCutComments(
        in content: String,
        responses: [String],
        sourceTransform: ([String]) -> [String]
    ) -> String { content }
}

extension LegadoJSBridge.VideoEpisodeHandover {
    var episodeContent: String? { stream ?? page }
}

/// 线程安全缓存（套件 RuleEngine 正则缓存用，zip 内未含实现）。
final class ConcurrentCache<T: AnyObject> {
    private let cache = NSCache<NSString, T>()
    func object(forKey key: String) -> T? { cache.object(forKey: key as NSString) }
    func setObject(_ obj: T, forKey key: String) { cache.setObject(obj, forKey: key as NSString) }
}


extension String {
    /// 去 HTML 标签取纯文本（套件 WebNovelParser 兜底用）。
    var strippedHTML: String {
        var text = replacingOccurrences(of: "<br[^>]*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "</p>", with: "\n")
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }
}
