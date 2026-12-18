import Foundation

/// JVM 引擎适配层：把 SourceEngine 动作映射到 LegadoCoreEngine 的
/// 动作协议（book.search / book.explore / book.info / book.toc /
/// book.content / source.login），与 Flutter 基线 Dart 侧
/// LegadoPlatformEngine 的 payload/结果字段保持一致。
///
/// 未链接 LegadoCoreEngine.xcframework 时 LegadoRuntime.execute 抛
/// EngineError.unavailable，UI 如实提示，不假装可用、不造假数据。
///
/// 引擎核心为 GPL-3.0，接入后分发需履行对应源码义务
/// （见仓库 native/legado_engine/README.md 与根 LICENSE）。
final class LegadoJvmEngineAdapter: SourceEngine {
    static let shared = LegadoJvmEngineAdapter()

    private let runtime = LegadoRuntime.shared

    /// xcframework 是否已链接进包（真探活见 LegadoRuntime.probe）。
    var isAvailable: Bool { runtime.isEngineLinked }

    // MARK: 字段小工具（容错：引擎 JSON 缺字段不整批失败）

    private func str(_ dict: [String: Any], _ keys: String...) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let value = dict[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    private func list(_ dict: [String: Any], _ key: String) -> [[String: Any]] {
        (dict[key] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    /// 书源原始 JSON（导入时保存的 rawJSON）；为空时用最小字段兜底，
    /// 引擎多半会如实报错，不在此编造规则。
    private func sourceJson(_ source: BookSource) -> String {
        if !source.rawJSON.isEmpty { return source.rawJSON }
        return MoyueJSON.stringify([
            "bookSourceName": source.bookSourceName,
            "bookSourceUrl": source.bookSourceUrl,
            "bookSourceType": source.bookSourceType,
        ]) ?? "{}"
    }

    private func bookJson(source: BookSource, book: Book) -> String {
        MoyueJSON.stringify([
            "bookUrl": book.bookUrl,
            "tocUrl": book.bookUrl,
            "name": book.title,
            "author": book.author,
            "origin": source.bookSourceUrl,
            "originName": source.bookSourceName,
        ]) ?? "{}"
    }

    private func mapBook(_ raw: [String: Any], source: BookSource) -> Book? {
        guard let bookUrl = str(raw, "bookUrl"),
              let title = str(raw, "name", "bookName") else { return nil }
        return Book(
            title: title.strippedHTMLText,
            author: (str(raw, "author") ?? "").strippedHTMLText,
            coverUrl: str(raw, "coverUrl"),
            intro: (str(raw, "intro") ?? "").strippedHTMLText,
            bookUrl: bookUrl,
            sourceUrl: source.bookSourceUrl,
            sourceName: source.bookSourceName,
            latestChapter: str(raw, "latestChapterTitle", "lastChapter", "latestChapter")?.strippedHTMLText,
            updateTime: str(raw, "updateTime", "lastUpdateTime"),
            kind: str(raw, "kind")?.strippedHTMLText,
            wordCount: str(raw, "wordCount"),
            mediaType: source.mediaType)
    }

    // MARK: SourceEngine

    func search(source: BookSource, keyword: String, page: Int) async throws -> [Book] {
        let result = try await runtime.execute(
            action: "book.search",
            payload: ["sourceJson": sourceJson(source), "key": keyword, "page": page])
        return list(result, "books").compactMap { mapBook($0, source: source) }
    }

    func discoverCategories(source: BookSource) async throws -> [DiscoverCategory] {
        let result = try await runtime.execute(
            action: "book.explore",
            payload: ["mode": "kinds", "sourceJson": sourceJson(source)])
        return list(result, "kinds").compactMap { raw in
            guard let name = str(raw, "title", "name") else { return nil }
            return DiscoverCategory(name: name, url: str(raw, "url") ?? "")
        }
    }

    func discoverBooks(
        source: BookSource, category: DiscoverCategory, page: Int
    ) async throws -> [Book] {
        let result = try await runtime.execute(
            action: "book.explore",
            payload: [
                "mode": "books",
                "sourceJson": sourceJson(source),
                "url": category.url,
                "page": page,
            ])
        return list(result, "books").compactMap { mapBook($0, source: source) }
    }

    func bookInfo(source: BookSource, book: Book) async throws -> Book {
        let result = try await runtime.execute(
            action: "book.info",
            payload: [
                "sourceJson": sourceJson(source),
                "bookJson": bookJson(source: source, book: book),
                "canReName": true,
            ])
        guard let raw = result["book"] as? [String: Any],
              var info = mapBook(raw, source: source) else {
            throw EngineError.failed("Legado 没有返回书籍详情")
        }
        // 详情空封面不冲掉列表封面（Flutter 版真机教训）。
        if info.coverUrl == nil { info.coverUrl = book.coverUrl }
        if info.intro.isEmpty { info.intro = book.intro }
        if info.author.isEmpty { info.author = book.author }
        return info
    }

    func toc(source: BookSource, book: Book) async throws -> [Chapter] {
        let result = try await runtime.execute(
            action: "book.toc",
            payload: [
                "sourceJson": sourceJson(source),
                "bookJson": bookJson(source: source, book: book),
            ])
        return list(result, "chapters").enumerated().compactMap { index, raw in
            guard let url = str(raw, "url") else { return nil }
            return Chapter(title: str(raw, "title") ?? "", url: url, index: index)
        }
    }

    func content(source: BookSource, book: Book, chapter: Chapter) async throws -> String {
        let chapterJson = MoyueJSON.stringify([
            "url": chapter.url,
            "title": chapter.title,
            "bookUrl": book.bookUrl,
            "baseUrl": book.bookUrl,
            "index": chapter.index,
        ]) ?? "{}"
        let result = try await runtime.execute(
            action: "book.content",
            payload: [
                "sourceJson": sourceJson(source),
                "bookJson": bookJson(source: source, book: book),
                "chapterJson": chapterJson,
            ])
        let content = str(result, "content") ?? ""
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EngineError.failed("Legado 没有返回正文")
        }
        return content
    }

    /// 评论：引擎有 book.reviews 动作，但其 payload/结果结构尚未核实
    /// （Flutter 版段评走 Dart 侧解析，未走 JVM）。核实前返回空，
    /// 阅读页整块不显示段评/本章说，不模拟数据、不挡正文。
    /// TODO：核对 WebBookService.handleReviews 的入参出参后在此映射，
    /// 段落序号须按正文切分契约对齐（见 ParagraphComments）。
    func chapterComments(
        source: BookSource, book: Book, chapter: Chapter
    ) async throws -> ChapterComments {
        .empty
    }

    // MARK: 书源登录（source.login，与 Dart 侧一致）

    /// 登录表单行（引擎返回的 rows 原样透传给 UI 渲染）。
    func loginRows(source: BookSource) async throws -> [[String: Any]] {
        let result = try await runtime.execute(
            action: "source.login",
            payload: ["mode": "init", "sourceJson": sourceJson(source)])
        return list(result, "rows")
    }

    func loginAction(
        source: BookSource, action: String, values: [String: String]
    ) async throws {
        _ = try await runtime.execute(
            action: "source.login",
            payload: [
                "mode": "action",
                "sourceJson": sourceJson(source),
                "action": action,
                "formDataJson": MoyueJSON.stringify(values) ?? "{}",
            ])
    }
}
