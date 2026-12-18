import Foundation

/// Swift 书源引擎套件适配层：把 SourceEngine 动作映射到套件的
/// BookSourceFetcher（搜索/发现/详情/目录/正文均跑书源真实规则）。
///
/// 模型映射原则：只填书源真实返回的字段，缺失留空/nil，不造假；
/// 详情空字段不冲掉列表已有值。套件侧模型已改名为 SuiteBookSource
/// 以避开浮页 BookSource；OnlineBook 的 tocUrl/runtimeVariables/infoHtml
/// 与 OnlineChapterRef 的 runtimeVariables 等浮页模型装不下的字段，
/// 存在适配层 side-cache 里按书/章 id 回查，进程重启后缺失时按
/// bookUrl/chapter.url 兜底重拉，不编造。
final class SwiftSuiteEngineAdapter: SourceEngine {
    static let shared = SwiftSuiteEngineAdapter()

    private let fetcher = BookSourceFetcher.shared
    private let lock = NSLock()
    private var sourceCache: [String: SuiteBookSource] = [:]
    private var onlineBookCache: [String: OnlineBook] = [:]
    private var chapterRefCache: [String: OnlineChapterRef] = [:]
    /// 正文标记解析出的评论（段评计数/链接、本章说计数），按书+章缓存。
    private var commentsCache: [String: ChapterComments] = [:]
    /// 正文缓存 + 在途去重：评论加载与正文并行时不再重复拉同一章
    /// 抢书源会话；预取的下一章翻到直接命中。
    private var contentCache: [String: String] = [:]
    private var contentCacheOrder: [String] = []
    private var contentInflight: [String: Task<String, Error>] = [:]

    // MARK: 套件书源解码

    /// 浮页 BookSource.rawJSON 是导入时保存的原始书源 JSON，
    /// 直接用套件的容错解码还原完整规则；rawJSON 缺失时如实报错。
    private func suiteSource(_ source: BookSource) throws -> SuiteBookSource {
        let key = source.bookSourceUrl + "|" + String(source.rawJSON.hashValue)
        lock.lock()
        if let cached = sourceCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard !source.rawJSON.isEmpty,
              let data = source.rawJSON.data(using: .utf8),
              var decoded = try? JSONDecoder().decode(SuiteBookSource.self, from: data),
              !decoded.bookSourceUrl.isEmpty else {
            throw EngineError.failed("书源「\(source.bookSourceName)」缺少原始规则 JSON，无法执行")
        }
        // 稳定 id：原始 JSON 多半没 id，解码给随机 UUID，落盘的
        // 目录/详情缓存按 sourceId 校验，重启后永远对不上、每次
        // 全量重拉（聚合源目录慢的主因）。按书源 URL 派生稳定 id。
        decoded.id = Self.stableBookUUID(decoded.bookSourceUrl)
        lock.lock()
        sourceCache[key] = decoded
        lock.unlock()
        return decoded
    }

    // MARK: 模型映射

    private func mapBook(_ online: OnlineBook, source: BookSource) -> Book {
        // 简介/作者/分类/最新章节去 HTML 标签（有的源简介是整段
        // HTML 带 <br>，不清洗详情页会把标签原样显示出来）。
        let kind = online.kind.strippedHTMLText
        let latest = online.lastChapter.strippedHTMLText
        let book = Book(
            title: online.name.strippedHTMLText,
            author: online.author.strippedHTMLText,
            coverUrl: online.coverUrl.isEmpty ? nil : online.coverUrl,
            intro: online.intro.strippedHTMLText,
            bookUrl: online.bookUrl,
            sourceUrl: source.bookSourceUrl,
            sourceName: source.bookSourceName,
            latestChapter: latest.isEmpty ? nil : latest,
            updateTime: nil,
            kind: kind.isEmpty ? nil : kind,
            wordCount: online.wordCount.isEmpty ? nil : online.wordCount,
            mediaType: source.mediaType)
        lock.lock()
        onlineBookCache[book.id] = online
        lock.unlock()
        return book
    }

    private func knownOnlineBook(source: BookSource, book: Book) -> OnlineBook {
        lock.lock()
        let cached = onlineBookCache[book.id]
        lock.unlock()
        if let cached { return cached }
        return OnlineBook(
            name: book.title,
            author: book.author,
            intro: book.intro,
            coverUrl: book.coverUrl ?? "",
            bookUrl: book.bookUrl,
            tocUrl: book.bookUrl,
            wordCount: book.wordCount ?? "",
            lastChapter: book.latestChapter ?? "",
            kind: book.kind ?? "",
            sourceId: UUID(),
            sourceName: source.bookSourceName)
    }

    // MARK: SourceEngine

    func search(source: BookSource, keyword: String, page: Int) async throws -> [Book] {
        let suite = try suiteSource(source)
        let outcome = try await fetcher.searchOutcome(
            query: keyword, in: suite, page: max(1, page), failureMode: .propagateTransportError)
        if let failure = outcome.failure {
            throw EngineError.failed(failure.logReason)
        }
        return outcome.books
            .filter { !$0.name.isEmpty && !$0.bookUrl.isEmpty }
            .map { mapBook($0, source: source) }
    }

    /// 控件型发现项（select/button，无 url）的动作分类编码前缀：
    /// 聚合源 exploreUrl 先返回频道/筛选控件，点选后 java.refreshExplore
    /// 重求值才出带 url 的分类。旧逻辑把控件全丢，分类整页为空。
    private static let exploreActionPrefix = "fuye-explore-action://"

    private func navigableCategories(
        _ items: [ModernParserBridge.DiscoverItem]
    ) -> [DiscoverCategory] {
        items.compactMap { item in
            guard let title = item.title?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty,
                  let url = item.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty else { return nil }
            return DiscoverCategory(name: title, url: url)
        }
    }

    private func exploreActionCategory(
        name: String, action: String, result: String?
    ) -> DiscoverCategory? {
        let payload: [String: String] = [
            "action": action, "result": result ?? "",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload)
        else { return nil }
        return DiscoverCategory(
            name: name,
            url: Self.exploreActionPrefix + data.base64EncodedString())
    }

    /// 跑一个发现控件动作（select 选中值以 result 传入，Legado 语义），
    /// 不跑会打开浏览器的动作，避免分类加载时弹页。
    private func runExploreAction(
        suite: SuiteBookSource, action: String, result: String?
    ) async {
        guard !action.contains("startBrowser"),
              !action.contains("showBrowser") else { return }
        _ = await BookSourceSession.session(for: suite).withTurn { bridge in
            bridge.evaluateExploreKindScript(action, result: result)
        }
    }

    func discoverCategories(source: BookSource) async throws -> [DiscoverCategory] {
        let suite = try suiteSource(source)
        // cookie 预热与分类解析并行，不串行等一轮网络。
        async let primed: Void = fetcher.primeDiscoverCookies(in: suite)
        var items = try await fetcher.discoverItems(in: suite)
        _ = await primed
        var categories = navigableCategories(items)
        if categories.isEmpty {
            // 控件型发现：先按 select 默认值各跑一遍动作再重求值，
            // 配置落定后带 url 的分类通常这时才出现。
            for item in items where item.type == "select" {
                if let action = item.action, !action.isEmpty {
                    await runExploreAction(
                        suite: suite, action: action,
                        result: item.default ?? item.chars?.first)
                }
            }
            items = try await fetcher.discoverItems(in: suite)
            categories = navigableCategories(items)
        }
        if categories.isEmpty {
            // 仍无 url 分类：把 select 选项 / button 做成可点分类，
            // 点选时跑动作后重拉分类书单，不整页空白无从下手。
            var controls: [DiscoverCategory] = []
            for item in items {
                guard let title = item.title?.trimmingCharacters(in: .whitespaces),
                      !title.isEmpty,
                      let action = item.action, !action.isEmpty,
                      !action.contains("startBrowser"),
                      !action.contains("showBrowser") else { continue }
                if item.type == "select", let chars = item.chars, !chars.isEmpty {
                    for char in chars {
                        if let cat = exploreActionCategory(
                            name: char, action: action, result: char) {
                            controls.append(cat)
                        }
                    }
                } else if item.type == "button" {
                    if let cat = exploreActionCategory(
                        name: title, action: action, result: nil) {
                        controls.append(cat)
                    }
                }
            }
            categories = controls
        }
        return categories
    }

    func discoverBooks(
        source: BookSource, category: DiscoverCategory, page: Int
    ) async throws -> [Book] {
        let suite = try suiteSource(source)
        var categoryURL = category.url
        if categoryURL.hasPrefix(Self.exploreActionPrefix) {
            // 控件分类：跑动作 → 重求值分类 → 取第一个带 url 的分类拉书单。
            let encoded = String(categoryURL.dropFirst(Self.exploreActionPrefix.count))
            if let data = Data(base64Encoded: encoded),
               let payload = try? JSONSerialization.jsonObject(with: data)
                   as? [String: String],
               let action = payload["action"] {
                await runExploreAction(
                    suite: suite, action: action,
                    result: payload["result"]?.isEmpty == true
                        ? nil : payload["result"])
            }
            let items = try await fetcher.discoverItems(in: suite)
            guard let first = navigableCategories(items).first else {
                throw EngineError.failed(
                    "书源未返回书单分类，请确认已登录并完成书源设置后重试")
            }
            categoryURL = first.url
        }
        let item = ModernParserBridge.DiscoverItem(title: category.name, url: categoryURL)
        let books = try await fetcher.discoverBooks(from: item, page: max(1, page), in: suite)
        return books
            .filter { !$0.name.isEmpty && !$0.bookUrl.isEmpty }
            .map { mapBook($0, source: source) }
    }

    func bookInfo(source: BookSource, book: Book) async throws -> Book {
        let suite = try suiteSource(source)
        let known = knownOnlineBook(source: source, book: book)
        let info = try await fetcher.fetchBookInfo(
            url: book.bookUrl, source: suite, knownBook: known)
        var mapped = mapBook(info, source: source)
        // 详情空封面/简介/作者不冲掉列表已有值。
        if mapped.coverUrl == nil { mapped.coverUrl = book.coverUrl }
        if mapped.intro.isEmpty { mapped.intro = book.intro }
        if mapped.author.isEmpty { mapped.author = book.author }
        if mapped.title.isEmpty { mapped.title = book.title }
        return mapped
    }

    /// 落盘目录缓存（过期也返回）：详情页先秒显旧目录，
    /// 后台再拉新目录替换，不等聚合源慢慢跑完才出画面。
    func cachedToc(source: BookSource, book: Book) -> [Chapter] {
        guard let suite = try? suiteSource(source) else { return [] }
        let known = knownOnlineBook(source: source, book: book)
        let tocUrl = known.tocUrl.isEmpty ? book.bookUrl : known.tocUrl
        guard let package = fetcher.staleCachedTOCPackage(
            tocUrl: tocUrl, source: suite) else { return [] }
        return package.chapters.enumerated().map { index, ref in
            let chapter = Chapter(title: ref.title, url: ref.url, index: index)
            lock.lock()
            chapterRefCache[book.id + "|" + chapter.url + "|" + String(index)] = ref
            lock.unlock()
            return chapter
        }
    }

    func toc(source: BookSource, book: Book) async throws -> [Chapter] {
        try await toc(source: source, book: book, onFirstPage: nil)
    }

    /// 目录增量：第一页章节先回调上屏，后续分页在后台补齐。
    func toc(
        source: BookSource, book: Book,
        onFirstPage: (([Chapter]) -> Void)?
    ) async throws -> [Chapter] {
        let suite = try suiteSource(source)
        let known = knownOnlineBook(source: source, book: book)
        let tocUrl = known.tocUrl.isEmpty ? book.bookUrl : known.tocUrl
        let package = try await fetcher.fetchTOCPackage(
            tocUrl: tocUrl, source: suite,
            runtimeVariables: known.runtimeVariables,
            onFirstPageReady: onFirstPage.map { callback in
                { refs in
                    callback(refs.enumerated().map { index, ref in
                        Chapter(title: ref.title, url: ref.url, index: index)
                    })
                }
            },
            detailPage: known.detailPage)
        return package.chapters.enumerated().map { index, ref in
            let chapter = Chapter(title: ref.title, url: ref.url, index: index)
            lock.lock()
            chapterRefCache[book.id + "|" + chapter.url + "|" + String(index)] = ref
            lock.unlock()
            return chapter
        }
    }

    func content(source: BookSource, book: Book, chapter: Chapter) async throws -> String {
        try await content(source: source, book: book, chapter: chapter,
                          isVideoEpisode: book.effectiveMediaType() == .video
                              || source.mediaType == .video)
    }

    func content(source: BookSource, book: Book, chapter: Chapter,
                 isVideoEpisode: Bool) async throws -> String {
        let key = book.id + "|" + chapter.url
        lock.lock()
        // 视频流地址带时效签名：不读不写正文缓存，每次现拉现播。
        if !isVideoEpisode, let cached = contentCache[key] {
            lock.unlock()
            return cached
        }
        if let inflight = contentInflight[key] {
            lock.unlock()
            return try await inflight.value
        }
        let task = Task<String, Error> { [weak self] in
            guard let self else { throw EngineError.failed("引擎已释放") }
            return try await self.fetchContentUncached(
                source: source, book: book, chapter: chapter,
                isVideoEpisode: isVideoEpisode)
        }
        contentInflight[key] = task
        lock.unlock()
        do {
            let text = try await task.value
            lock.lock()
            contentInflight[key] = nil
            if !isVideoEpisode {
            contentCache[key] = text
            contentCacheOrder.append(key)
            while contentCacheOrder.count > 12 {
                contentCache[contentCacheOrder.removeFirst()] = nil
            }
            }
            lock.unlock()
            return text
        } catch {
            lock.lock()
            contentInflight[key] = nil
            lock.unlock()
            throw error
        }
    }

    func prefetchContent(source: BookSource, book: Book, chapter: Chapter) {
        let key = book.id + "|" + chapter.url
        lock.lock()
        let known = contentCache[key] != nil || contentInflight[key] != nil
        lock.unlock()
        guard !known else { return }
        Task.detached(priority: .utility) { [weak self] in
            _ = try? await self?.content(
                source: source, book: book, chapter: chapter)
        }
    }

    private func fetchContentUncached(
        source: BookSource, book: Book, chapter: Chapter,
        isVideoEpisode: Bool = false
    ) async throws -> String {
        let suite = try suiteSource(source)
        lock.lock()
        let cachedRef = chapterRefCache[book.id + "|" + chapter.url + "|" + String(chapter.index)]
        lock.unlock()
        let ref = cachedRef ?? OnlineChapterRef(
            index: chapter.index, title: chapter.title, url: chapter.url)
        let package = try await fetcher.fetchChapterPackage(
            ref: ref, bookId: Self.stableBookUUID(book.id), source: suite,
            chapterReferer: book.bookUrl, isVideoEpisode: isVideoEpisode)
        let raw = package.content
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EngineError.failed("书源没有返回正文")
        }
        // 正文里的段评标记（<comment>/SVG 气泡图/ydreview 链接）与插画
        // <img> 在这里解析：气泡计数/链接进评论缓存，插画转图片标记行，
        // 其余标签留给阅读层清洗，标记绝不原样漏进正文。
        let parsed = ChapterMarkerParser.parse(raw, baseURL: chapter.url)
        lock.lock()
        commentsCache[book.id + "|" + chapter.url] = parsed.comments
        lock.unlock()
        return parsed.text
    }

    /// 播放请求头：书源 header（含 JS 动态头）+ 流地址对应 cookie，
    /// Referer 缺省用章节页——视频 CDN 靠这些放行。
    func playbackHeaders(source: BookSource, streamUrl: URL,
                         referer: String) async -> [String: String] {
        guard let suite = try? suiteSource(source) else { return [:] }
        var headers = await suite.resolvedHeaders()
        if headers.keys.allSatisfy({ $0.lowercased() != "referer" }),
           !referer.isEmpty {
            headers["Referer"] = referer
        }
        if headers.keys.allSatisfy({ $0.lowercased() != "cookie" }) {
            let jar = CookieStore.shared.get(url: streamUrl.absoluteString)
            if !jar.isEmpty { headers["Cookie"] = jar }
        }
        return headers
    }

    /// 稳定 bookId：套件章节缓存按 bookId 落盘，随机 UUID 会让每次
    /// 拉正文都 miss 缓存、评论解析再拉一遍。
    private static func stableBookUUID(_ id: String) -> UUID {
        var hash: UInt64 = 1469598103934665603
        for byte in id.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8((hash >> (i * 8)) & 0xff) }
        for i in 8..<16 { bytes[i] = UInt8(((hash &* 31) >> ((i - 8) * 8)) & 0xff) }
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                           bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// 评论：段评/本章说来自正文标记解析（content 时已缓存真实计数、
    /// 链接与动作脚本）；本章说/作者说/热评有计数或动作时立即执行
    /// 书源动作（或拉真实链接）加载条目，加载不到条目保持为空，
    /// UI 整块不显示，不留「共 N 条 · 已加载 0 条」占位。
    func chapterComments(
        source: BookSource, book: Book, chapter: Chapter
    ) async throws -> ChapterComments {
        lock.lock()
        var comments = commentsCache[book.id + "|" + chapter.url]
        lock.unlock()
        if comments == nil {
            _ = try await content(source: source, book: book, chapter: chapter)
            lock.lock()
            comments = commentsCache[book.id + "|" + chapter.url]
            lock.unlock()
        }
        guard var result = comments else { return .empty }
        if result.chapterComments.allSatisfy({ !$0.hasContent }),
           (result.chapterCommentCount ?? 0) > 0
            || result.chapterActionScript != nil
            || result.chapterActionUrl != nil {
            result.chapterComments = await loadCommentEntries(
                source: source, book: book, chapter: chapter,
                script: result.chapterActionScript,
                url: result.chapterActionUrl)
        }
        if result.authorNotes.allSatisfy({ !$0.hasContent }),
           result.authorActionScript != nil || result.authorActionUrl != nil {
            result.authorNotes = await loadCommentEntries(
                source: source, book: book, chapter: chapter,
                script: result.authorActionScript,
                url: result.authorActionUrl)
        }
        if result.hotComments.allSatisfy({ !$0.hasContent }),
           result.hotActionScript != nil {
            result.hotComments = await loadCommentEntries(
                source: source, book: book, chapter: chapter,
                script: result.hotActionScript, url: nil)
        }
        lock.lock()
        commentsCache[book.id + "|" + chapter.url] = result
        lock.unlock()
        return result
    }

    /// 单段段评：点开气泡时执行该段动作/拉链接加载真实条目。
    func paragraphComments(
        source: BookSource, book: Book, chapter: Chapter,
        paragraph: ParagraphComments
    ) async throws -> ParagraphComments {
        var result = paragraph
        if result.entries.allSatisfy({ !$0.hasContent }) {
            result.entries = await loadCommentEntries(
                source: source, book: book, chapter: chapter,
                script: paragraph.actionScript, url: paragraph.actionUrl)
        }
        return result
    }

    /// 执行书源评论动作并提取真实条目：动作多为 jsLib 函数，内部
    /// java.showBrowser(url, html, …) / startBrowser(url, title, html)
    /// 打开评论页——这里拦截捕获页面/链接而不弹出，html 直接解析，
    /// 链接用 java.ajax 带书源头/cookie 拉回再解析；动作返回值
    /// （JSON/HTML）同样解析。任一步失败返回空，不编造。
    private func loadCommentEntries(
        source: BookSource, book: Book, chapter: Chapter,
        script: String?, url: String?
    ) async -> [CommentEntry] {
        guard let suite = try? suiteSource(source) else { return [] }
        let known = knownOnlineBook(source: source, book: book)
        lock.lock()
        let ref = chapterRefCache[book.id + "|" + chapter.url + "|" + String(chapter.index)]
        lock.unlock()
        var variables = known.runtimeVariables ?? [:]
        for (key, value) in ref?.runtimeVariables ?? [:] { variables[key] = value }
        var context = ReaderHTMLUtilities.LegadoSourceActionContext()
        context.sourceURL = suite.bookSourceUrl
        context.runtimeVariables = variables
        context.script = script ?? ""
        context.result = chapter.url
        context.baseURL = chapter.url
        context.book.durChapterIndex = chapter.index
        context.book.durChapterTitle = chapter.title
        context.book.name = book.title
        context.book.author = book.author
        context.book.coverURL = book.coverUrl ?? ""
        context.book.bookURL = book.bookUrl
        context.book.tocURL = known.tocUrl.isEmpty ? book.bookUrl : known.tocUrl
        context.book.abstract = book.intro
        context.chapter.index = chapter.index
        context.chapter.title = chapter.title
        context.chapter.order = chapter.index
        context.chapter.url = chapter.url
        let actionContext = context
        let directURL = url

        let payloads: [String] = await BookSourceSession.session(for: suite)
            .withTurn { bridge in
                let box = CommentPayloadBox()
                let previousBrowser = bridge.browserPresentHandler
                let previousPage = bridge.browserPagePresentHandler
                bridge.browserPresentHandler = { request, completion in
                    if let html = request.html, !html.isEmpty {
                        box.append(html)
                    } else if request.url.hasPrefix("http") {
                        box.append(request.url)
                    }
                    completion(nil)
                }
                bridge.browserPagePresentHandler = { request in
                    if let html = request.html, !html.isEmpty {
                        box.append(html)
                    } else if request.baseURL.hasPrefix("http") {
                        box.append(request.baseURL)
                    }
                }
                defer {
                    bridge.browserPresentHandler = previousBrowser
                    bridge.browserPagePresentHandler = previousPage
                }
                if !actionContext.script.isEmpty,
                   let returned = bridge.evaluateSourceAction(actionContext),
                   !returned.isEmpty {
                    box.append(returned)
                }
                if box.isEmpty, let directURL, directURL.hasPrefix("http") {
                    box.append(directURL)
                }
                let captured = box.values
                // 捕获到的是链接时，用书源运行时 java.ajax 拉回正文
                // （带书源头/登录头/cookie），不裸用 URLSession。
                return captured.map { payload in
                    guard payload.hasPrefix("http://")
                        || payload.hasPrefix("https://"),
                        !payload.contains("<"),
                        let literal = try? JSONSerialization.data(
                            withJSONObject: [payload]),
                        let quoted = String(data: literal, encoding: .utf8)
                            .map({ String($0.dropFirst().dropLast()) }),
                        let body = bridge.evaluateSourceScript(
                            "java.ajax(\(quoted))"),
                        !body.isEmpty
                    else { return payload }
                    return body
                }
            }
        for payload in payloads {
            let entries = CommentEntryExtractor.entries(from: payload)
            if !entries.isEmpty { return entries }
        }
        return []
    }

    /// 清缓存（头像面板「清缓存刷新」）：清该书在套件里的目录/详情
    /// 落盘缓存 + 系统网络缓存，之后重拉走网络，不拿旧缓存冒充刷新。
    func clearBookCache(source: BookSource, book: Book) {
        if let suite = try? suiteSource(source) {
            let known = knownOnlineBook(source: source, book: book)
            fetcher.clearTOCAndBookInfoCache(
                tocUrl: known.tocUrl.isEmpty ? book.bookUrl : known.tocUrl,
                bookURL: book.bookUrl, source: suite)
        }
        lock.lock()
        contentCache = contentCache.filter { !$0.key.hasPrefix(book.id + "|") }
        contentCacheOrder.removeAll { $0.hasPrefix(book.id + "|") }
        commentsCache = commentsCache.filter { !$0.key.hasPrefix(book.id + "|") }
        lock.unlock()
        URLCache.shared.removeAllCachedResponses()
    }

    // MARK: 书源登录（套件 LoginManager 真执行）

    /// 登录表单行：套件解析 loginUi（容错 JSON）；loginUi 是 JS 动态
    /// 生成时在书源会话运行时里求值（jsLib 在场）；已存的登录信息
    /// 作为 value 回填，select/toggle 的 chars 一并带出。
    func loginRows(source: BookSource) async throws -> [[String: Any]] {
        let suite = try suiteSource(source)
        var fields = LoginManager.shared.parseLoginUi(suite.loginUi)
        if fields.isEmpty {
            let json = await BookSourceSession.session(for: suite).withTurn {
                $0.evaluateLoginUiScript()
            }
            if let json {
                fields = LoginManager.shared.parseLoginUi(json)
            }
        }
        let stored = LoginManager.shared.getLoginInfo(
            sourceUrl: suite.bookSourceUrl) ?? [:]
        return fields.map { field in
            var row: [String: Any] = [
                "name": field.name,
                "type": field.type.rawValue,
            ]
            if let action = field.action { row["action"] = action }
            if let def = field.defaultValue { row["default"] = def }
            if !field.options.isEmpty { row["chars"] = field.options }
            if let value = stored[field.name] { row["value"] = value }
            if let label = field.literalViewName { row["label"] = label }
            return row
        }
    }

    /// 执行登录/按钮 action：在书源会话的运行时里跑（jsLib 全局如
    /// host、java/source/cache/cookie 桥、网络与登录头持久化都在），
    /// 表单值以 result JavaMap 传入，按钮 action 原样执行（如
    /// login()、getCode()）。纯 URL 型 loginUrl 走 URL 登录抓 cookie。
    /// 返回书源 java.toast 的原话给 UI 显示。
    @discardableResult
    func loginAction(
        source: BookSource, action: String, values: [String: String]
    ) async throws -> [String] {
        let suite = try suiteSource(source)
        let trimmedAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDefaultLogin = trimmedAction.isEmpty || trimmedAction == "login"
        if isDefaultLogin,
           LoginManager.shared.extractLoginJs(suite.loginUrl) == nil,
           suite.loginUrl.trimmingCharacters(in: .whitespacesAndNewlines)
               .lowercased().hasPrefix("http") {
            // 纯 URL 登录：抓取并保存 Set-Cookie（LoginManager URL 路径）。
            let state = try await LoginManager.shared.login(
                source: suite, credentials: values, jsEngine: JSCoreEngine())
            if case .failed(let message) = state {
                throw EngineError.failed(message)
            }
            return []
        }
        return try await BookSourceSession.session(for: suite).withTurn { bridge in
            try bridge.performLoginAction(values: values, action: action)
        }
    }
}

// MARK: - 正文标记解析（段评气泡 / 本章说 / 插画）
//
// 书源 content JS 把段评注入正文 HTML：<comment count onPress>、
// SVG 气泡 <img src="data:image/svg...">（click 配置在 src JSON 或
// onclick 里）、ydreview:// 链接；章末本章说是带计数的横幅图。
// 这里只读标记元数据（不执行书源 JS）：计数与真实链接进
// ChapterComments，插画 <img> 转 [[fuye-image:…]] 标记行由阅读层
// 渲染成图片，标记本身绝不漏进正文。

enum ChapterMarkerParser {
    struct Parsed {
        var text: String
        var comments: ChapterComments
    }

    private static let commentFunctions = [
        "showCmt", "showFanqieComment", "getChapComments", "getAuthorSay",
        "getGodComments", "showBookCom", "getChapterComments",
        "showChapterComment", "showReadingBrowser",
    ]

    static func parse(_ raw: String, baseURL: String) -> Parsed {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // 块级边界先转换行，段落序号与阅读层切段对齐。
        text = replaceRegex(text, "(?i)<br\\s*/?>|</(p|div|li|tr|h[1-6])\\s*>", "\n")
        var comments = ChapterComments()
        var paragraphMap: [Int: ParagraphComments] = [:]
        var out = ""
        var cursor = text.startIndex
        let tagPattern = "(?i)<(comment|img|note)\\b[^>]*>"
        guard let tagRegex = try? NSRegularExpression(pattern: tagPattern) else {
            return Parsed(text: text, comments: comments)
        }
        let ns = text as NSString
        for match in tagRegex.matches(
            in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let range = Range(match.range, in: text),
                  let tagRange = Range(match.range(at: 1), in: text) else { continue }
            out += text[cursor..<range.lowerBound]
            cursor = range.upperBound
            let tag = text[tagRange].lowercased()
            let rawTag = String(text[range])
            let attrs = attributes(rawTag)
            handle(tag: tag, attrs: attrs, rawTag: rawTag, baseURL: baseURL,
                   paragraphIndex: currentParagraphIndex(out),
                   out: &out, comments: &comments, paragraphMap: &paragraphMap)
        }
        out += text[cursor...]
        // 裸 data URI / ydreview 链接不漏：图片转标记行，SVG 气泡与
        // 段评链接直接剥掉（计数已由标签解析时取走，裸的无计数可取）。
        out = replaceRegex(out, "ydreview://[^\\s\"'<>]+", "")
        out = stripBareDataURIs(out)
        comments.paragraphComments = paragraphMap.values
            .filter { $0.displayCount > 0 }
            .sorted { $0.paragraphIndex < $1.paragraphIndex }
        return Parsed(text: out, comments: comments)
    }

    /// 当前输出的段落序号：已完成非空行数（标记在段末时归该段）。
    private static func currentParagraphIndex(_ out: String) -> Int {
        let lines = out.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let nonEmpty = lines.filter { !$0.isEmpty }.count
        if let last = lines.last, !last.isEmpty { return max(nonEmpty - 1, 0) }
        return nonEmpty
    }

    private static func handle(
        tag: String, attrs: [String: String], rawTag: String, baseURL: String,
        paragraphIndex: Int, out: inout String,
        comments: inout ChapterComments,
        paragraphMap: inout [Int: ParagraphComments]
    ) {
        let scripts = ["onpress", "onclick", "click", "js"]
            .compactMap { attrs[$0] }
            + metadataScripts(attrs["src"] ?? "")
            + metadataScripts(decodeEntities(rawTag))
        let calls = scripts.flatMap { literalCalls($0) }
        // 保留含评论函数的完整动作脚本：有计数时在书源运行时执行它
        // 加载真实条目（函数多由 jsLib 定义），不再只读字面量计数。
        let actionScript = scripts.first { script in
            commentFunctions.contains { script.contains($0 + "(") }
        }
        let title = attrs["title"] ?? (tag == "note" ? "神评" : "段评")
        var count = attrs["count"].flatMap { Int($0) }
        if count == nil { count = svgBannerCount(attrs["src"] ?? "") }
        var actionUrl = reviewURL(attrs["ident"], baseURL: baseURL)
        var kind: Kind = .paragraph
        var isComment = tag == "comment" || tag == "note"
        for call in calls {
            if actionUrl == nil {
                actionUrl = reviewURL(call.arguments.first, baseURL: baseURL)
            }
            switch call.name {
            case "showCmt":
                isComment = true
                if call.arguments.count == 4, count == nil {
                    count = Int(call.arguments[3])
                }
            case "getChapComments", "getChapterComments", "showChapterComment":
                isComment = true; kind = .chapter
            case "getAuthorSay":
                isComment = true; kind = .author
            case "getGodComments", "showBookCom":
                isComment = true; kind = .hot
            case "showFanqieComment", "showReadingBrowser":
                isComment = true
            default:
                break
            }
        }
        if isChapterTitle(title) { kind = .chapter; isComment = true }
        if title.contains("作者说") || title.contains("作者的话") {
            kind = .author; isComment = true
        }
        if title.contains("热评") || title.contains("神评") {
            kind = .hot; isComment = true
        }
        let src = attrs["src"] ?? ""
        if src.hasPrefix("data:image/svg") { isComment = true }

        if isComment {
            if count == 0 { return } // 写段评迷你气泡，不展示
            switch kind {
            case .chapter:
                if let count { comments.chapterCommentCount = count }
                if comments.chapterActionUrl == nil {
                    comments.chapterActionUrl = actionUrl
                }
                if comments.chapterActionScript == nil {
                    comments.chapterActionScript = actionScript
                }
            case .author:
                if comments.authorActionUrl == nil {
                    comments.authorActionUrl = actionUrl
                }
                if comments.authorActionScript == nil {
                    comments.authorActionScript = actionScript
                }
            case .hot:
                if comments.hotActionScript == nil {
                    comments.hotActionScript = actionScript
                }
                if tag == "note", let excerpt = attrs["text"], !excerpt.isEmpty {
                    comments.hotComments.append(CommentEntry(content: excerpt))
                }
            case .paragraph:
                var pc = paragraphMap[paragraphIndex]
                    ?? ParagraphComments(paragraphIndex: paragraphIndex)
                if let count { pc.count = max(pc.count, count) }
                if pc.actionUrl == nil { pc.actionUrl = actionUrl }
                if pc.actionScript == nil { pc.actionScript = actionScript }
                paragraphMap[paragraphIndex] = pc
            }
            return
        }
        // 插画：转图片标记行，阅读层渲染成图片（data URI / 远程图都行）。
        if tag == "img", !src.isEmpty {
            let resolved = resolve(src, baseURL: baseURL)
            out += "\n[[fuye-image:\(resolved)]]\n"
        }
    }

    private enum Kind { case paragraph, chapter, author, hot }

    private static func isChapterTitle(_ title: String) -> Bool {
        title.contains("本章说") || title.contains("章评")
            || title.contains("章节评论")
    }

    // MARK: 属性 / 脚本字面量（只读元数据，不执行 JS）

    private static func attributes(_ rawTag: String) -> [String: String] {
        var result: [String: String] = [:]
        let pattern = "([a-zA-Z-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return result
        }
        let ns = rawTag as NSString
        for match in regex.matches(
            in: rawTag, range: NSRange(location: 0, length: ns.length)) {
            guard let keyRange = Range(match.range(at: 1), in: rawTag) else { continue }
            let key = rawTag[keyRange].lowercased()
            for group in 2...4 where match.range(at: group).location != NSNotFound {
                if let valueRange = Range(match.range(at: group), in: rawTag) {
                    result[key] = decodeEntities(String(rawTag[valueRange]))
                }
                break
            }
        }
        return result
    }

    private static func decodeEntities(_ value: String) -> String {
        var result = value
        for (entity, char) in [("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
                               ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: char)
        }
        return result
    }

    /// src JSON 里的 click/js/onpress 字符串值。
    private static func metadataScripts(_ value: String) -> [String] {
        var scripts: [String] = []
        let pattern = "(?i)(?:[\"'](?:click|js|onpress|onclick)[\"']|\\b(?:click|js|onpress|onclick))\\s*:\\s*"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return scripts
        }
        let ns = value as NSString
        for match in regex.matches(
            in: value, range: NSRange(location: 0, length: ns.length)) {
            let start = match.range.location + match.range.length
            if let literal = readLiteral(value, at: start) {
                scripts.append(literal)
            }
        }
        return scripts
    }

    private struct LiteralCall {
        var name: String
        var arguments: [String]
    }

    private static func literalCalls(_ script: String) -> [LiteralCall] {
        var calls: [LiteralCall] = []
        for name in commentFunctions {
            let pattern = "\\b\(name)\\s*\\("
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = script as NSString
            for match in regex.matches(
                in: script, range: NSRange(location: 0, length: ns.length)) {
                var cursor = match.range.location + match.range.length
                var arguments: [String] = []
                var complete = false
                while cursor < ns.length {
                    while cursor < ns.length,
                          ns.substring(with: NSRange(location: cursor, length: 1))
                            .trimmingCharacters(in: .whitespaces).isEmpty {
                        cursor += 1
                    }
                    guard cursor < ns.length,
                          let literal = readLiteralWithEnd(script, at: cursor)
                    else { break }
                    arguments.append(literal.value)
                    cursor = literal.end
                    while cursor < ns.length,
                          ns.substring(with: NSRange(location: cursor, length: 1))
                            .trimmingCharacters(in: .whitespaces).isEmpty {
                        cursor += 1
                    }
                    guard cursor < ns.length else { break }
                    let char = ns.substring(with: NSRange(location: cursor, length: 1))
                    if char == ")" { complete = true; break }
                    if char != "," { break }
                    cursor += 1
                }
                if complete, !arguments.isEmpty {
                    calls.append(LiteralCall(name: name, arguments: arguments))
                }
            }
        }
        return calls
    }

    private static func readLiteral(_ value: String, at start: Int) -> String? {
        readLiteralWithEnd(value, at: start)?.value
    }

    private static func readLiteralWithEnd(
        _ value: String, at start: Int
    ) -> (value: String, end: Int)? {
        let ns = value as NSString
        guard start < ns.length else { return nil }
        let quote = ns.substring(with: NSRange(location: start, length: 1))
        guard quote == "\"" || quote == "'" else { return nil }
        var out = ""
        var cursor = start + 1
        while cursor < ns.length {
            let char = ns.substring(with: NSRange(location: cursor, length: 1))
            if char == quote { return (out, cursor + 1) }
            if char == "\\", cursor + 1 < ns.length {
                let escaped = ns.substring(
                    with: NSRange(location: cursor + 1, length: 1))
                out += escaped == "n" ? "\n" : escaped
                cursor += 2
            } else {
                out += char
                cursor += 1
            }
        }
        return nil
    }

    private static func svgBannerCount(_ src: String) -> Int? {
        let pattern = "data:image/svg\\+xml;base64,([A-Za-z0-9+/=]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: src, range: NSRange(location: 0, length: (src as NSString).length)),
              let range = Range(match.range(at: 1), in: src),
              let data = Data(base64Encoded: String(src[range])),
              let svg = String(data: data, encoding: .utf8),
              let countRegex = try? NSRegularExpression(pattern: "(\\d+)\\s*条"),
              let countMatch = countRegex.firstMatch(
                in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
              let countRange = Range(countMatch.range(at: 1), in: svg)
        else { return nil }
        return Int(svg[countRange])
    }

    private static func reviewURL(_ value: String?, baseURL: String) -> String? {
        guard let target = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty,
              target.rangeOfCharacter(from: .whitespaces) == nil else { return nil }
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            return target
        }
        if target.hasPrefix("/") || target.hasPrefix("./")
            || target.hasPrefix("../") || target.hasPrefix("?"),
           let base = URL(string: baseURL),
           let resolved = URL(string: target, relativeTo: base) {
            return resolved.absoluteString
        }
        return nil
    }

    private static func resolve(_ src: String, baseURL: String) -> String {
        if src.hasPrefix("data:") || src.hasPrefix("http://")
            || src.hasPrefix("https://") {
            return src
        }
        if src.hasPrefix("//") { return "https:" + src }
        if let base = URL(string: baseURL),
           let resolved = URL(string: src, relativeTo: base) {
            return resolved.absoluteString
        }
        return src
    }

    private static func stripBareDataURIs(_ text: String) -> String {
        var result = text
        // 裸 SVG data URI 是气泡图残留，剥掉；裸图片 data URI 转标记行。
        result = replaceRegex(
            result, "data:image/svg\\+xml[^\\s\"'<>]*", "")
        let pattern = "data:image/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]+"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return result
        }
        let ns = result as NSString
        var out = ""
        var last = 0
        for match in regex.matches(
            in: result, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(
                location: last, length: match.range.location - last))
            out += "\n[[fuye-image:\(ns.substring(with: match.range))]]\n"
            last = match.range.location + match.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    private static func replaceRegex(
        _ text: String, _ pattern: String, _ replacement: String
    ) -> String {
        text.replacingOccurrences(
            of: pattern, with: replacement, options: .regularExpression)
    }
}

// MARK: - 评论条目提取（书源评论页 / 接口响应）
//
// 只提取书源真实返回的条目：JSON 响应按常见字段名递归找评论数组，
// HTML 评论页按重复条目节点提取作者/正文/点赞/时间。提取不到返回
// 空，UI 整块不显示，绝不拿占位文案冒充条目。

private final class CommentPayloadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return storage.isEmpty }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ value: String) {
        lock.lock(); storage.append(value); lock.unlock()
    }
}

enum CommentEntryExtractor {
    static func entries(from payload: String) -> [CommentEntry] {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let json = jsonEntries(trimmed), !json.isEmpty { return json }
        // HTML 里可能内嵌 JSON（script / data 属性），先试着挖出来。
        if trimmed.contains("<") {
            for candidate in embeddedJSONCandidates(trimmed) {
                if let json = jsonEntries(candidate), !json.isEmpty { return json }
            }
            return htmlEntries(trimmed)
        }
        return []
    }

    // MARK: JSON

    private static let contentKeys = [
        "content", "text", "comment", "body", "message", "review",
        "commentContent", "contentText", "replyContent", "desc",
    ]
    private static let authorKeys = [
        "userName", "nickname", "nickName", "name", "author",
        "user_name", "displayName", "uname",
    ]
    private static let likeKeys = [
        "likeCount", "likes", "diggCount", "praiseCount", "like_count",
        "upCount", "agreeCount",
    ]
    private static let timeKeys = [
        "createTime", "createdAt", "time", "date", "publishTime",
        "commentTime", "create_time", "timeText",
    ]

    private static func jsonEntries(_ text: String) -> [CommentEntry]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        var best: [CommentEntry] = []
        func visit(_ value: Any, depth: Int) {
            guard depth < 8 else { return }
            if let array = value as? [Any] {
                let entries = array.compactMap { entry(fromJSONObject: $0) }
                if entries.count > best.count { best = entries }
                for element in array { visit(element, depth: depth + 1) }
            } else if let dict = value as? [String: Any] {
                for element in dict.values { visit(element, depth: depth + 1) }
            }
        }
        visit(object, depth: 0)
        return best.isEmpty ? nil : dedupe(best)
    }

    private static func entry(fromJSONObject value: Any) -> CommentEntry? {
        guard let dict = value as? [String: Any] else { return nil }
        var content = ""
        for key in contentKeys {
            if let text = dict[key] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                content = cleanText(text)
                break
            }
        }
        guard !content.isEmpty, content.count >= 1 else { return nil }
        // 只有正文、没有任何评论特征字段的对象多半不是评论（如章节），
        // 要求至少带作者/点赞/时间/头像之一，避免把别的数据当评论。
        var author = ""
        for key in authorKeys {
            if let text = dict[key] as? String, !text.isEmpty { author = text; break }
        }
        if author.isEmpty, let user = dict["user"] as? [String: Any] {
            for key in authorKeys {
                if let text = user[key] as? String, !text.isEmpty { author = text; break }
            }
        }
        let like = likeKeys.compactMap { intValue(dict[$0]) }.first
        var time: String?
        for key in timeKeys {
            if let text = dict[key] as? String, !text.isEmpty { time = text; break }
            if let number = dict[key] as? NSNumber {
                // 毫秒/秒时间戳格式化为日期文案（书源真实时间）。
                let raw = number.doubleValue
                let seconds = raw > 10_000_000_000 ? raw / 1000 : raw
                if seconds > 1_000_000_000 {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd HH:mm"
                    time = formatter.string(
                        from: Date(timeIntervalSince1970: seconds))
                }
                break
            }
        }
        var avatar: String?
        for key in ["avatar", "avatarUrl", "headImg", "userAvatar", "face"] {
            if let text = dict[key] as? String, text.hasPrefix("http") {
                avatar = text; break
            }
        }
        guard !author.isEmpty || like != nil || time != nil || avatar != nil
        else { return nil }
        return CommentEntry(
            author: author, avatarUrl: avatar, content: content,
            likeCount: like, replyCount: nil, createdAtText: time)
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func embeddedJSONCandidates(_ html: String) -> [String] {
        var candidates: [String] = []
        let pattern = "(?s)<script[^>]*>(.*?)</script>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return candidates
        }
        let ns = html as NSString
        for match in regex.matches(
            in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.range(at: 1).location != NSNotFound else { continue }
            let body = ns.substring(with: match.range(at: 1))
            // script 里的 JSON 数组/对象字面量。
            for opener in ["[", "{"] {
                if let start = body.firstIndex(of: Character(opener)) {
                    candidates.append(String(body[start...]))
                }
            }
        }
        return candidates
    }

    // MARK: HTML

    private static func htmlEntries(_ html: String) -> [CommentEntry] {
        let root = parseHTML(html)
        // 候选条目：class/id 带评论语义的节点，按父节点+标签+class
        // 分组，取条目数最多的一组（评论列表的重复结构）。
        var candidates: [HTMLNode] = []
        func collect(_ node: HTMLNode) {
            for child in node.elements {
                let marker = (child.attr("class") + " " + child.attr("id"))
                    .lowercased()
                let semantic = ["comment", "review", "cmt", "reply"]
                    .contains { marker.contains($0) }
                let container = ["list", "wrap", "container", "box", "area",
                                 "section", "panel", "header", "footer",
                                 "count", "btn", "button", "input", "form"]
                    .contains { marker.contains($0) }
                if semantic, !container,
                   child.innerText.trimmingCharacters(
                       in: .whitespacesAndNewlines).count >= 2 {
                    candidates.append(child)
                }
                collect(child)
            }
        }
        collect(root)
        // 去掉祖先节点（只留最内层条目，避免整列算一条）。
        let candidateSet = Set(candidates.map { ObjectIdentifier($0) })
        let leaves = candidates.filter { node in
            var hasCandidateDescendant = false
            func scan(_ current: HTMLNode) {
                for child in current.elements {
                    if candidateSet.contains(ObjectIdentifier(child)) {
                        hasCandidateDescendant = true
                    }
                    scan(child)
                }
            }
            scan(node)
            return !hasCandidateDescendant
        }
        var groups: [String: [HTMLNode]] = [:]
        for node in leaves {
            let key = "\(node.parent.map { ObjectIdentifier($0).hashValue } ?? 0)"
                + "|\(node.tag)|\(node.attr("class"))"
            groups[key, default: []].append(node)
        }
        let best = groups.values.max { $0.count < $1.count } ?? []
        let nodes = best.count >= 2 ? best : leaves
        return dedupe(nodes.compactMap { entry(fromHTMLNode: $0) })
    }

    private static func entry(fromHTMLNode node: HTMLNode) -> CommentEntry? {
        var author = ""
        var avatar: String?
        var contentCandidates: [String] = []
        func scan(_ current: HTMLNode) {
            for child in current.elements {
                let marker = (child.attr("class") + " " + child.attr("id"))
                    .lowercased()
                if child.tag == "img", avatar == nil {
                    let src = child.attr("src")
                    if src.hasPrefix("http") { avatar = src }
                }
                let text = cleanText(child.innerText)
                if author.isEmpty,
                   ["user", "name", "author", "nick"].contains(
                       where: { marker.contains($0) }),
                   !text.isEmpty, text.count <= 30, child.elements.count <= 2 {
                    author = text
                }
                if ["content", "text", "body", "message", "desc"].contains(
                    where: { marker.contains($0) }), !text.isEmpty {
                    contentCandidates.append(text)
                }
                scan(child)
            }
        }
        scan(node)
        var content = contentCandidates.max { $0.count < $1.count } ?? ""
        if content.isEmpty {
            // 无语义子节点：整条文本去掉作者行取最长行。
            let lines = node.innerText
                .components(separatedBy: "\n")
                .map { cleanText($0) }
                .filter { !$0.isEmpty && $0 != author }
            content = lines.max { $0.count < $1.count } ?? ""
        }
        guard !content.isEmpty else { return nil }
        // 纯计数/按钮文案不是评论。
        if content.range(
            of: "^\\d+\\s*条?$", options: .regularExpression) != nil {
            return nil
        }
        let like = matchInt(in: node.innerText, pattern: "(\\d+)\\s*(?:赞|喜欢|like)")
        let time = matchText(
            in: node.innerText,
            pattern: "\\d{4}-\\d{2}-\\d{2}(?:\\s+\\d{2}:\\d{2})?|\\d+\\s*(?:分钟|小时|天)前|刚刚")
        return CommentEntry(
            author: author, avatarUrl: avatar, content: content,
            likeCount: like, replyCount: nil, createdAtText: time)
    }

    // MARK: 工具

    private static func cleanText(_ raw: String) -> String {
        var text = raw
        if text.contains("<") {
            text = text.replacingOccurrences(
                of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            text = text.replacingOccurrences(
                of: "<[^>]+>", with: "", options: .regularExpression)
        }
        for (entity, char) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
                               ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: entity, with: char)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func dedupe(_ entries: [CommentEntry]) -> [CommentEntry] {
        var seen = Set<String>()
        return entries.filter {
            $0.hasContent && seen.insert($0.author + "|" + $0.content).inserted
        }
    }

    private static func matchInt(in text: String, pattern: String) -> Int? {
        matchText(in: text, pattern: pattern, group: 1).flatMap { Int($0) }
    }

    private static func matchText(
        in text: String, pattern: String, group: Int = 0
    ) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.range(at: group).location != NSNotFound
        else { return nil }
        return (text as NSString).substring(with: match.range(at: group))
    }
}
