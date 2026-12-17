import Foundation

/// 书源引擎协议（自研接口，借鉴聚合引擎的动作划分思路，不含第三方代码）。
/// 实现分两层：
/// 1. LegadoJvmEngineAdapter —— 接入 LegadoCoreEngine.xcframework（JVM/Rhino），兼容优先；
/// 2. 未接入 xcframework 时抛 EngineError.unavailable，UI 如实提示，不假装可用。
protocol SourceEngine {
    func search(source: BookSource, keyword: String, page: Int) async throws -> [Book]
    func discoverCategories(source: BookSource) async throws -> [DiscoverCategory]
    func discoverBooks(source: BookSource, category: DiscoverCategory, page: Int) async throws -> [Book]
    func bookInfo(source: BookSource, book: Book) async throws -> Book
    func toc(source: BookSource, book: Book) async throws -> [Chapter]
    func content(source: BookSource, book: Book, chapter: Chapter) async throws -> String

    /// 章节评论：段评（段落序号 + 真实计数 + 条目）/ 本章说 / 作者说 / 热评。
    ///
    /// 硬规则：
    /// - 只返回书源真实解析出的评论，不模拟、不造假；计数必须是书源给的真实总数。
    /// - 段落序号对齐契约：正文按 "\n" 切分、trim、去空段后的 0 起序号（见 ParagraphComments）。
    /// - 作者说只在书源明确返回作者留言时才有条目，绝不拿章节正文冒充。
    /// - 书源无评论规则、解析不出、或引擎未接入时返回 ChapterComments.empty，
    ///   不抛错——评论缺失不能挡正文阅读。实现方应吞掉评论侧错误并返回空。
    func chapterComments(source: BookSource, book: Book, chapter: Chapter) async throws -> ChapterComments
}

extension SourceEngine {
    /// 默认实现：未接入评论的引擎返回空，UI 整块不显示段评气泡与章末卡，不留占位。
    func chapterComments(source: BookSource, book: Book, chapter: Chapter) async throws -> ChapterComments {
        .empty
    }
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
