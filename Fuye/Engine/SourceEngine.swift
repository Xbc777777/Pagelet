import Foundation

/// 书源引擎协议（自研接口，借鉴聚合引擎的动作划分思路，不含第三方代码）。
/// 当前实现：SwiftSuiteEngineAdapter —— Swift 书源引擎套件
/// （Fuye/Engine/Suite，BookSourceFetcher 真跑书源规则）。
/// LegadoJvmEngineAdapter（JVM xcframework）保留未启用。
protocol SourceEngine {
    func search(source: BookSource, keyword: String, page: Int) async throws -> [Book]
    func discoverCategories(source: BookSource) async throws -> [DiscoverCategory]
    func discoverBooks(source: BookSource, category: DiscoverCategory, page: Int) async throws -> [Book]
    func bookInfo(source: BookSource, book: Book) async throws -> Book
    func toc(source: BookSource, book: Book) async throws -> [Chapter]
    func content(source: BookSource, book: Book, chapter: Chapter) async throws -> String

    /// 视频集正文：流地址多带时效签名，不能走章节缓存复用旧地址；
    /// 内容脚本 java.openVideoPlayer/startBrowser 的交接也只在此模式捕获。
    func content(source: BookSource, book: Book, chapter: Chapter,
                 isVideoEpisode: Bool) async throws -> String

    /// 播放流时要带的请求头（书源 header + cookie）：CDN 查 Referer/UA，
    /// 裸 AVPlayer(url:) 不带头会被拒、黑屏播不了。
    func playbackHeaders(source: BookSource, streamUrl: URL,
                         referer: String) async -> [String: String]

    /// 章节评论：段评（段落序号 + 真实计数 + 条目）/ 本章说 / 作者说 / 热评。
    ///
    /// 硬规则：
    /// - 只返回书源真实解析出的评论，不模拟、不造假；计数必须是书源给的真实总数。
    /// - 段落序号对齐契约：正文按 "\n" 切分、trim、去空段后的 0 起序号（见 ParagraphComments）。
    /// - 作者说只在书源明确返回作者留言时才有条目，绝不拿章节正文冒充。
    /// - 书源无评论规则、解析不出、或引擎未接入时返回 ChapterComments.empty，
    ///   不抛错——评论缺失不能挡正文阅读。实现方应吞掉评论侧错误并返回空。
    func chapterComments(source: BookSource, book: Book, chapter: Chapter) async throws -> ChapterComments

    /// 单段段评条目：点开气泡时按书源动作/链接加载真实条目；
    /// 加载不到返回原段（entries 为空），UI 不开面板、不留占位。
    func paragraphComments(
        source: BookSource, book: Book, chapter: Chapter,
        paragraph: ParagraphComments) async throws -> ParagraphComments

    /// 预取章节正文进缓存（翻到时秒开）；失败静默，不挡阅读。
    func prefetchContent(source: BookSource, book: Book, chapter: Chapter)
}

extension SourceEngine {
    /// 默认实现：未接入评论的引擎返回空，UI 整块不显示段评气泡与章末卡，不留占位。
    func chapterComments(source: BookSource, book: Book, chapter: Chapter) async throws -> ChapterComments {
        .empty
    }

    func paragraphComments(
        source: BookSource, book: Book, chapter: Chapter,
        paragraph: ParagraphComments) async throws -> ParagraphComments {
        paragraph
    }

    func prefetchContent(source: BookSource, book: Book, chapter: Chapter) {}

    func content(source: BookSource, book: Book, chapter: Chapter,
                 isVideoEpisode: Bool) async throws -> String {
        try await content(source: source, book: book, chapter: chapter)
    }

    func playbackHeaders(source: BookSource, streamUrl: URL,
                         referer: String) async -> [String: String] { [:] }
}

enum EngineError: LocalizedError {
    case unavailable(String)
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .unavailable(let m), .failed(let m): return m
        }
    }
}
