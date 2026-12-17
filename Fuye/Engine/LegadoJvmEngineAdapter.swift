import Foundation

/// JVM 引擎适配层（占位实现）。
///
/// 接入点：
/// 1. 把 CI 编好的 `LegadoCoreEngine.xcframework` 放到 `Frameworks/` 并在 project.yml 里链接；
/// 2. 在此文件里用该 framework 暴露的 C/ObjC 接口实现下面的动作映射：
///    book.search / book.explore / book.info / book.toc / book.content / book.comments / source.login；
/// 3. 动作入参为书源原始 JSON + 关键词/URL，出参为 JSON，解码为 Models 里的结构。
///
/// 注意：引擎核心为 GPL-3.0，接入后分发需履行对应源码义务（见 README）。
final class LegadoJvmEngineAdapter: SourceEngine {
    static let shared = LegadoJvmEngineAdapter()

    /// xcframework 是否已链接进包。接入后改为真实探活。
    var isAvailable: Bool { false }

    private func unavailable() -> EngineError {
        .unavailable("JVM 书源引擎尚未接入本包（xcframework 待 CI 构建后链接）")
    }

    func search(source: BookSource, keyword: String, page: Int) async throws -> [Book] { throw unavailable() }
    func discoverCategories(source: BookSource) async throws -> [DiscoverCategory] { throw unavailable() }
    func discoverBooks(source: BookSource, category: DiscoverCategory, page: Int) async throws -> [Book] { throw unavailable() }
    func bookInfo(source: BookSource, book: Book) async throws -> Book { throw unavailable() }
    func toc(source: BookSource, book: Book) async throws -> [Chapter] { throw unavailable() }
    func content(source: BookSource, book: Book, chapter: Chapter) async throws -> String { throw unavailable() }

    /// 评论占位：引擎未接入时返回空（不抛 unavailable），阅读页整块不显示段评/本章说，
    /// 不模拟数据、不挡正文。接入 xcframework 后在此映射 book.comments：
    /// 入参书源 JSON + 书/章 URL，出参 JSON 解码为 ChapterComments；
    /// 段落序号须按正文切分契约对齐（见 ParagraphComments），解析失败同样返回空。
    func chapterComments(source: BookSource, book: Book, chapter: Chapter) async throws -> ChapterComments {
        .empty
    }
}
