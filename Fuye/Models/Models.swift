import Foundation

enum MediaType: String, Codable, CaseIterable {
    case novel, comic, video, audio, ebook
    var label: String {
        switch self {
        case .novel: return "小说"
        case .comic: return "漫画"
        case .video: return "视频"
        case .audio: return "音频"
        case .ebook: return "电子书"
        }
    }
}

/// 书源最近一次检测结果。只记真实检测跑出来的结论，没检测过就是 unknown，
/// UI 不显示状态点、不编造可用性。
enum SourceCheckStatus: String, Codable {
    case unknown, ok, partial, failed
    var label: String {
        switch self {
        case .unknown: return "未检测"
        case .ok: return "可用"
        case .partial: return "部分可用"
        case .failed: return "不可用"
        }
    }
}

struct BookSource: Identifiable, Codable, Hashable {
    var id: String { bookSourceUrl }
    var bookSourceName: String
    var bookSourceUrl: String
    var bookSourceType: Int = 0
    /// 原始 JSON 是否明确写了 bookSourceType。写了（含 0=文本）就是源作者的
    /// 明确声明，必须无条件信任，不能再用规则特征去猜——否则小说源会因
    /// 封面/正文规则里出现 img 被误判成漫画。旧存档缺此字段时为 false，
    /// mediaType 会回头解析 rawJSON 里的键是否存在。
    var bookSourceTypeDeclared: Bool = false
    var enabled: Bool = true
    var rawJSON: String = ""
    /// bookSourceGroup，管理页/选源抽屉按组分区；无分组为空。
    var group: String = ""
    /// loginUrl 非空 = 需要登录，管理页给登录入口。
    var loginUrl: String = ""
    var searchUrl: String = ""
    var exploreUrl: String = ""
    /// enabledExplore：关掉发现的源不进发现选源抽屉。
    var enabledExplore: Bool = true
    var customOrder: Int = 0
    var lastCheckStatus: SourceCheckStatus = .unknown
    var lastCheckLatencyMs: Int?
    var lastCheckMessage: String?
    var lastCheckAt: Date?
    /// 解析时一次性算好的类型（MediaType.rawValue）；空 = 旧存档，mediaType 走推断。
    /// 避免列表每次渲染都对整段 rawJSON 做 lowercase+关键词扫描（几百源时主线程卡顿主因）。
    var mediaKindRaw: String = ""

    var needsLogin: Bool { !loginUrl.trimmingCharacters(in: .whitespaces).isEmpty }
    var hasSearch: Bool { !searchUrl.trimmingCharacters(in: .whitespaces).isEmpty }
    var hasExplore: Bool { enabledExplore && !exploreUrl.trimmingCharacters(in: .whitespaces).isEmpty }
    /// 聚合源特征：发现分类里带大量功能入口的源靠规则判断不靠名字猜，
    /// 这里只认显式标记——分组或名称含「聚合」。
    var isAggregate: Bool { group.contains("聚合") || bookSourceName.contains("聚合") }

    /// 类型识别：优先用解析时缓存的 mediaKindRaw；旧存档无缓存时走
    /// inferMediaType（启动时 AppStore 会用新逻辑重算一遍缓存，
    /// 修复旧逻辑已缓存的误判，如小说源被缓存成漫画）。
    var mediaType: MediaType {
        if let cached = MediaType(rawValue: mediaKindRaw) { return cached }
        return Self.inferMediaType(type: bookSourceType,
                                   declared: bookSourceTypeDeclared,
                                   name: bookSourceName,
                                   group: group, rawJSON: rawJSON)
    }

    /// 类型判定（修小说源被误判漫画）：
    /// 1. 明确声明的 bookSourceType 无条件优先，含 0=文本/小说
    ///    （1 音频/2 漫画/3 电子书/4 视频）。绝大多数 Legado 源都写了
    ///    这个字段，写了就不再猜。declared 未知（旧存档）时回头看
    ///    rawJSON 里有没有这个键，值可能是数字也可能是字符串。
    /// 2. 字段真正缺失时才推断，且只看 ruleContent 正文规则本身，
    ///    不扫整份 rawJSON——旧逻辑在整份 JSON 里找 "img"，封面规则
    ///    几乎必中，等于把未声明类型的小说源全判成漫画。推断还要求
    ///    正文规则没有文本提取标记（@text/@html 等）：小说正文规则常带
    ///    img 清理/插图处理，有文本提取就按小说。
    /// 3. 再看名称/分组关键词；带小说关键词时不因「漫画」二字判漫画
    ///    （聚合/综合源默认按小说走文本正文，不会加载错）。
    static func inferMediaType(type: Int, declared: Bool = false,
                               name: String, group: String,
                               rawJSON: String) -> MediaType {
        func mapDeclared(_ value: Int) -> MediaType {
            switch value {
            case 1: return .audio
            case 2: return .comic
            case 3: return .ebook
            case 4: return .video
            default: return .novel // 0=文本；未知值也按文本，不乱猜
            }
        }
        if declared || type != 0 { return mapDeclared(type) }
        let raw = jsonObject(rawJSON)
        if let value = raw?["bookSourceType"] {
            if let number = value as? NSNumber { return mapDeclared(number.intValue) }
            if let text = value as? String,
               let parsed = Int(text.trimmingCharacters(in: .whitespaces)) {
                return mapDeclared(parsed)
            }
            return .novel // 键在但值读不懂：源作者声明过，按文本走
        }
        // 无声明：保守推断，只看正文规则，宁可判小说也不判错类型。
        let content = contentRuleText(raw).lowercased()
        let extractsText = ["@text", "@html", "@textnodes", "innertext", "textcontent"]
            .contains { content.contains($0) }
        if !extractsText, !content.isEmpty {
            if matches(content, #"\.(m3u8|mp4|mkv|flv)\b"#) { return .video }
            if matches(content, #"\.(mp3|m4a|aac|ogg)\b"#) { return .audio }
            // 漫画：正文规则直接抽图片地址（img@src / img@data-src 等）
            // 或 JS 拼 <img> 标签。仅出现图片扩展名不算（小说净化规则常见）。
            if matches(content, #"(img|image)[^@]{0,40}@(src|data-src|data-original|data-lazy-src|href)"#)
                || content.contains("<img") {
                return .comic
            }
        }
        let hint = name + group
        let novelHint = ["小说", "网文", "阅读", "书城", "文学"]
            .contains { hint.contains($0) } || hint.lowercased().contains("txt")
        if !novelHint, hint.contains("漫画") || hint.contains("漫畫") || hint.contains("条漫") {
            return .comic
        }
        if hint.contains("视频") || hint.contains("影視") || hint.contains("影视")
            || hint.contains("短剧") {
            return .video
        }
        if hint.contains("听书") || hint.contains("音频") || hint.contains("有声") {
            return .audio
        }
        if hint.contains("电子书") { return .ebook }
        return .novel
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// ruleContent 的文本（字典取值拼接；字符串形态可能是 JSON 串，
    /// 能解出字典就取其值，解不出就用原串）。
    private static func contentRuleText(_ raw: [String: Any]?) -> String {
        guard let rule = raw?["ruleContent"] else { return "" }
        return ruleText(rule)
    }

    private static func ruleText(_ value: Any) -> String {
        if let dict = value as? [String: Any] {
            return dict.values.map { ruleText($0) }.joined(separator: " ")
        }
        if let text = value as? String {
            if let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data),
               let dict = object as? [String: Any] {
                return dict.values.map { ruleText($0) }.joined(separator: " ")
            }
            return text
        }
        return String(describing: value)
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case bookSourceName, bookSourceUrl, bookSourceType, bookSourceTypeDeclared, enabled, rawJSON
        case group, loginUrl, searchUrl, exploreUrl, enabledExplore, customOrder
        case lastCheckStatus, lastCheckLatencyMs, lastCheckMessage, lastCheckAt, mediaKindRaw
    }
}

extension BookSource {
    // 容错解码：旧版本持久化的书源缺新字段时用默认值，不整批丢失。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceName = try c.decodeIfPresent(String.self, forKey: .bookSourceName) ?? ""
        bookSourceUrl = try c.decodeIfPresent(String.self, forKey: .bookSourceUrl) ?? ""
        bookSourceType = try c.decodeIfPresent(Int.self, forKey: .bookSourceType) ?? 0
        bookSourceTypeDeclared = try c.decodeIfPresent(Bool.self, forKey: .bookSourceTypeDeclared) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        rawJSON = try c.decodeIfPresent(String.self, forKey: .rawJSON) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        loginUrl = try c.decodeIfPresent(String.self, forKey: .loginUrl) ?? ""
        searchUrl = try c.decodeIfPresent(String.self, forKey: .searchUrl) ?? ""
        exploreUrl = try c.decodeIfPresent(String.self, forKey: .exploreUrl) ?? ""
        enabledExplore = try c.decodeIfPresent(Bool.self, forKey: .enabledExplore) ?? true
        customOrder = try c.decodeIfPresent(Int.self, forKey: .customOrder) ?? 0
        lastCheckStatus = try c.decodeIfPresent(SourceCheckStatus.self, forKey: .lastCheckStatus) ?? .unknown
        lastCheckLatencyMs = try c.decodeIfPresent(Int.self, forKey: .lastCheckLatencyMs)
        lastCheckMessage = try c.decodeIfPresent(String.self, forKey: .lastCheckMessage)
        lastCheckAt = try c.decodeIfPresent(Date.self, forKey: .lastCheckAt)
        mediaKindRaw = try c.decodeIfPresent(String.self, forKey: .mediaKindRaw) ?? ""
    }
}

struct Book: Identifiable, Codable, Hashable {
    var id: String { sourceUrl + "|" + bookUrl }
    var title: String
    var author: String = ""
    var coverUrl: String?
    var intro: String = ""
    var bookUrl: String
    var sourceUrl: String
    var sourceName: String = ""
    var latestChapter: String?
    var updateTime: String?
    var kind: String?
    var wordCount: String?
    /// 源类型给的默认值（混合源里每本可能不同，见 detectedMediaType）。
    var mediaType: MediaType = .novel
    /// 用户手动改的类型（MediaType.rawValue），记住优先于一切判定。
    var mediaOverrideRaw: String?

    var mediaOverride: MediaType? {
        mediaOverrideRaw.flatMap(MediaType.init(rawValue:))
    }

    /// 按这本书自己的内容判定类型：分类/最新章节/目录标题的
    /// 集·话·章等强信号计分，信号弱返回 nil（用源类型默认）。
    /// 混合源（同源既有视频又有漫画/小说）靠它分别打开界面。
    func detectedMediaType(chapters: [Chapter] = []) -> MediaType? {
        if sourceUrl.hasPrefix("local://") { return mediaType }
        var scores: [MediaType: Int] = [:]
        func hit(_ type: MediaType, _ points: Int) {
            scores[type, default: 0] += points
        }
        let kindText = (kind ?? "") + " " + (latestChapter ?? "")
        for (words, type) in [
            (["电影", "电视剧", "影视", "综艺", "纪录片", "视频", "播放"], MediaType.video),
            (["漫画", "条漫", "漫改"], MediaType.comic),
            (["有声", "听书", "广播剧", "音频"], MediaType.audio),
            (["小说", "连载", "完结"], MediaType.novel),
        ] where words.contains(where: kindText.contains) { hit(type, 2) }
        for chapter in chapters.prefix(24) {
            let t = chapter.title
            if t.range(of: "第[0-9一二三四五六七八九十百]+集", options: .regularExpression) != nil
                || t.contains("播放") { hit(.video, 2) }
            if t.range(of: "第[0-9一二三四五六七八九十百]+话", options: .regularExpression) != nil {
                hit(.comic, 2)
            }
            if t.range(of: "第[0-9一二三四五六七八九十百]+章", options: .regularExpression) != nil {
                hit(.novel, 1)
            }
        }
        guard let best = scores.max(by: { $0.value < $1.value }),
              best.value >= 2 else { return nil }
        // 与第二名打平不判定，免得误开界面。
        let tied = scores.values.filter { $0 == best.value }.count > 1
        return tied ? nil : best.key
    }

    /// 打开界面用的最终类型：手动改 > 内容判定 > 源类型默认。
    func effectiveMediaType(chapters: [Chapter] = []) -> MediaType {
        mediaOverride ?? detectedMediaType(chapters: chapters) ?? mediaType
    }
}

extension String {
    /// 简介等展示文本去 HTML：<br>/块级闭合标签转换行，其余标签剥掉，
    /// 实体解码，压缩多余空白。纯文本原样（仅去首尾空白）返回；
    /// 不是标签的 "<"（如 "<3"、"a<b"）保留不误伤。对照 Flutter
    /// cleanBookIntro，但不把空简介编造成「暂无简介」，空就是空、整块不显示。
    var strippedHTMLText: String {
        var result = trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.contains("<") || result.contains("&") else { return result }
        func replace(_ pattern: String, _ template: String) {
            result = result.replacingOccurrences(
                of: pattern, with: template,
                options: [.regularExpression, .caseInsensitive])
        }
        replace("(?s)<!--.*?-->", "")
        replace("<\\s*(br|hr)\\b[^>]*>", "\n")
        replace("<\\s*/\\s*(p|div|li|tr|h[1-6])\\s*>", "\n")
        replace("<\\s*/?\\s*[a-zA-Z][^>]*>", "")
        // 实体解码：&amp; 最后，避免把 &amp;lt; 二次解成 <。
        result = result
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        result = Self.decodeNumericEntities(result)
        result = result.replacingOccurrences(of: "&amp;", with: "&")
        replace("[ \\t]+", " ")
        replace(" ?\\n ?", "\n")
        replace("\\n{3,}", "\n\n")
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeNumericEntities(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "&#(x[0-9a-fA-F]+|\\d+);") else { return text }
        var result = text
        // 从后往前替换，避免 range 偏移。
        for match in regex.matches(
            in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let full = Range(match.range, in: result),
                  let bodyRange = Range(match.range(at: 1), in: result) else { continue }
            let body = String(result[bodyRange])
            let code = body.hasPrefix("x")
                ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
            let decoded = code.flatMap { Unicode.Scalar($0) }.map { String($0) } ?? ""
            result.replaceSubrange(full, with: decoded)
        }
        return result
    }
}

struct Chapter: Identifiable, Codable, Hashable {
    var id: String { url }
    var title: String
    var url: String
    var index: Int = 0
}

struct DiscoverCategory: Identifiable, Hashable {
    var id: String { url + "|" + name }
    var name: String
    var url: String
    /// 聚合分类分组：★常用 / 频道与功能 / 榜单 / 题材（见 AppStore.classifyCategory）。
    var group: String = "题材"
}

/// 阅读进度：打开过就进接着读，不设读一半门槛。
struct ReadingProgress: Codable, Hashable {
    var chapterIndex: Int = 0
    var chapterTitle: String = ""
    var pageIndex: Int = 0
    var totalChapters: Int = 0
    var lastReadAt: Date = Date()
}

/// 藏书条目：书 + 进度 + 加入时间。
struct ShelfEntry: Identifiable, Codable, Hashable {
    var id: String { book.id }
    var book: Book
    var progress: ReadingProgress?
    var addedAt: Date = Date()
}

/// 书源检测配置（默认只测搜索、8 并发、10 秒，与 Flutter 版一致）。
/// 六个检测项：域名 / 搜索 / 发现 / 详情 / 目录 / 正文，配置页可调。
struct SourceCheckConfig: Codable, Hashable {
    var keyword: String = "斗破苍穹"
    var timeoutSeconds: Double = 10
    var concurrency: Int = 8
    var checkDomain: Bool = false
    var checkSearch: Bool = true
    var checkDiscover: Bool = false
    var checkInfo: Bool = false
    var checkToc: Bool = false
    var checkContent: Bool = false

    var enabledSteps: [String] {
        var steps: [String] = []
        if checkDomain { steps.append("域名") }
        if checkSearch { steps.append("搜索") }
        if checkDiscover { steps.append("发现") }
        if checkInfo { steps.append("详情") }
        if checkToc { steps.append("目录") }
        if checkContent { steps.append("正文") }
        return steps
    }

    private enum CodingKeys: String, CodingKey {
        case keyword, timeoutSeconds, concurrency
        case checkDomain, checkSearch, checkDiscover, checkInfo, checkToc, checkContent
    }
}

extension SourceCheckConfig {
    // 容错解码：旧配置缺 checkDomain 时回退默认，不整份重置用户设置。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyword = try c.decodeIfPresent(String.self, forKey: .keyword) ?? "斗破苍穹"
        timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 10
        concurrency = try c.decodeIfPresent(Int.self, forKey: .concurrency) ?? 8
        checkDomain = try c.decodeIfPresent(Bool.self, forKey: .checkDomain) ?? false
        checkSearch = try c.decodeIfPresent(Bool.self, forKey: .checkSearch) ?? true
        checkDiscover = try c.decodeIfPresent(Bool.self, forKey: .checkDiscover) ?? false
        checkInfo = try c.decodeIfPresent(Bool.self, forKey: .checkInfo) ?? false
        checkToc = try c.decodeIfPresent(Bool.self, forKey: .checkToc) ?? false
        checkContent = try c.decodeIfPresent(Bool.self, forKey: .checkContent) ?? false
    }
}

/// 三档阅读感：日常 / 睡前 / 精读，手动改参数变自定义。
enum ReadingPreset: String, Codable, CaseIterable {
    case daily, bedtime, focus, custom
    var label: String {
        switch self {
        case .daily: return "日常"
        case .bedtime: return "睡前"
        case .focus: return "精读"
        case .custom: return "自定义"
        }
    }
}

/// 高亮规则（对齐 Flutter 版）：名称/匹配文字或正则/作用范围/
/// 文字色/底色/底纹/下划线/边框/加粗/字号倍率/独占一行/首字下沉，
/// 真实应用到渲染，不改原文。旧版 keyword/colorIndex 容错迁移。
struct HighlightRule: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String = "未命名规则"
    var pattern: String = ""
    var isRegex: Bool = false
    /// all 全部书籍 / current 当前书籍
    var scope: String = "all"
    var bookId: String?
    var enabled: Bool = true
    /// ARGB 整数，nil = 不改。
    var textColor: Int?
    var bgColor: Int?
    /// none 纯色 / dots 圆点 / grid 方格 / wave 波浪 / ink 水墨
    var texture: String = "none"
    var underline: Bool = false
    var border: Bool = false
    var bold: Bool = false
    var fontScale: Double = 1.0
    var ownLine: Bool = false
    var dropCap: Bool = false

    var keyword: String { pattern }
    var scopeLabel: String { scope == "current" ? "当前书籍" : "全部书籍" }
    var textureLabel: String {
        switch texture {
        case "dots": return "圆点底纹"
        case "grid": return "方格卡片"
        case "wave": return "波浪底纹"
        case "ink": return "水墨晕染"
        default: return "纯色"
        }
    }
    func appliesTo(bookId currentBookId: String?) -> Bool {
        enabled && !pattern.trimmingCharacters(in: .whitespaces).isEmpty
            && (scope != "current" || (bookId != nil && bookId == currentBookId))
    }
    var patternValid: Bool {
        !isRegex || (try? NSRegularExpression(pattern: pattern)) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, pattern, isRegex, scope, bookId, enabled
        case textColor, bgColor, texture, underline, border, bold
        case fontScale, ownLine, dropCap, keyword, colorIndex
    }

    init(id: String = UUID().uuidString, name: String = "未命名规则",
         pattern: String = "", isRegex: Bool = false, scope: String = "all",
         bookId: String? = nil, enabled: Bool = true,
         textColor: Int? = nil, bgColor: Int? = nil, texture: String = "none",
         underline: Bool = false, border: Bool = false, bold: Bool = false,
         fontScale: Double = 1.0, ownLine: Bool = false, dropCap: Bool = false) {
        self.id = id; self.name = name; self.pattern = pattern
        self.isRegex = isRegex; self.scope = scope; self.bookId = bookId
        self.enabled = enabled; self.textColor = textColor; self.bgColor = bgColor
        self.texture = texture; self.underline = underline; self.border = border
        self.bold = bold; self.fontScale = fontScale
        self.ownLine = ownLine; self.dropCap = dropCap
    }

    init(keyword: String) {
        self.init(name: keyword.isEmpty ? "新规则" : keyword,
                  pattern: keyword, textColor: 0xFF2E7D5B)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        pattern = try c.decodeIfPresent(String.self, forKey: .pattern)
            ?? c.decodeIfPresent(String.self, forKey: .keyword) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name)
            ?? (pattern.isEmpty ? "未命名规则" : pattern)
        isRegex = try c.decodeIfPresent(Bool.self, forKey: .isRegex) ?? false
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "all"
        bookId = try c.decodeIfPresent(String.self, forKey: .bookId)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        textColor = try c.decodeIfPresent(Int.self, forKey: .textColor)
        bgColor = try c.decodeIfPresent(Int.self, forKey: .bgColor)
        if textColor == nil, bgColor == nil,
           let colorIndex = try c.decodeIfPresent(Int.self, forKey: .colorIndex) {
            // 旧版五色底色迁移。
            let legacy = [0xFFF6D365, 0xFFF2A65A, 0xFFF2A0B5, 0xFF8EC8E8, 0xFFB9A7E8]
            bgColor = legacy[min(max(colorIndex, 0), legacy.count - 1)]
        }
        texture = try c.decodeIfPresent(String.self, forKey: .texture) ?? "none"
        underline = try c.decodeIfPresent(Bool.self, forKey: .underline) ?? false
        border = try c.decodeIfPresent(Bool.self, forKey: .border) ?? false
        bold = try c.decodeIfPresent(Bool.self, forKey: .bold) ?? false
        fontScale = min(max(
            try c.decodeIfPresent(Double.self, forKey: .fontScale) ?? 1.0, 0.7), 2.2)
        ownLine = try c.decodeIfPresent(Bool.self, forKey: .ownLine) ?? false
        dropCap = try c.decodeIfPresent(Bool.self, forKey: .dropCap) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(pattern, forKey: .pattern)
        try c.encode(isRegex, forKey: .isRegex)
        try c.encode(scope, forKey: .scope)
        try c.encodeIfPresent(bookId, forKey: .bookId)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(textColor, forKey: .textColor)
        try c.encodeIfPresent(bgColor, forKey: .bgColor)
        try c.encode(texture, forKey: .texture)
        try c.encode(underline, forKey: .underline)
        try c.encode(border, forKey: .border)
        try c.encode(bold, forKey: .bold)
        try c.encode(fontScale, forKey: .fontScale)
        try c.encode(ownLine, forKey: .ownLine)
        try c.encode(dropCap, forKey: .dropCap)
    }

    /// Flutter 版预制规则库。
    static func presets() -> [HighlightRule] {
        [
            HighlightRule(id: "preset-dialogue", name: "人物对话",
                          pattern: "“[^”\r\n]+”|「[^」\r\n]+」|『[^』\r\n]+』",
                          isRegex: true, textColor: 0xFFB45A32),
            HighlightRule(id: "preset-system", name: "系统消息",
                          pattern: "【[^【\\r\\n]{1,80}】|\\[[^\\]\\r\\n]{1,80}\\]",
                          isRegex: true, scope: "current",
                          textColor: 0xFF6C4BD8, bgColor: 0xFFE9E4FB,
                          texture: "grid", ownLine: true),
            HighlightRule(id: "preset-poetry", name: "诗词",
                          pattern: "(?:诗曰|词曰|诗云|吟道|念道)[：:]\\s*[^\\r\\n]+",
                          isRegex: true, scope: "current",
                          textColor: 0xFF3E5C4B, bgColor: 0xFFE4EFE6,
                          texture: "ink", ownLine: true),
            HighlightRule(id: "preset-title", name: "标题强调",
                          pattern: "^第[0-9一二三四五六七八九十百千]+[章回节卷][^\r\n]*",
                          isRegex: true, textColor: 0xFF9C3B2E,
                          bold: true, fontScale: 1.15, ownLine: true),
            HighlightRule(id: "preset-number", name: "数字与英文",
                          pattern: "[0-9]+(?:\\.[0-9]+)?%?|[A-Za-z][A-Za-z0-9_-]{1,}",
                          isRegex: true, textColor: 0xFF2E6E8E, bold: true),
            HighlightRule(id: "preset-bracket", name: "括号内容",
                          pattern: "（[^）\\r\\n]{1,60}）|\\([^)\\r\\n]{1,60}\\)",
                          isRegex: true, textColor: 0xFF8A6D3B,
                          bgColor: 0xFFF6ECD4, texture: "dots"),
            HighlightRule(id: "preset-dropcap", name: "章首首字下沉",
                          pattern: ".", isRegex: true,
                          textColor: 0xFF2E7D5B, bold: true,
                          fontScale: 2.0, dropCap: true),
        ]
    }
}

/// 替换净化规则：显示前把正文中的 find 替换为 replace（原文数据不动）。
struct PurifyRule: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var find: String = ""
    var replace: String = ""
    var enabled: Bool = true
}

struct ReaderSettings: Codable, Hashable {
    var preset: ReadingPreset = .daily
    var fontSize: Double = 17.5
    var lineSpacing: Double = 10
    var paragraphSpacing: Double = 12
    var horizontalMargin: Double = 22
    /// 上边距 / 下边距（在系统预留之外额外增减正文上下空白）。
    var topMargin: Double = 0
    var bottomMargin: Double = 0
    var night: Bool = false
    /// 0 平移 / 1 无动画 / 2 上下滚动 / 3 滑动 / 4 仿真 / 5 波纹
    var pageMode: Int = 0
    /// 字体名：空 = 系统字体（衬线）；内置名见 ReaderFontOption，导入字体为其 PostScript 名。
    var fontName: String = ""
    /// 浅色纸面色板下标 / 深色纸面色板下标（ReaderPaperPalette）。
    var lightPaper: Int = 0
    var darkPaper: Int = 0
    /// 跟随系统深浅色：开时忽略 night，按系统外观选浅/深色板。
    var followSystem: Bool = false
    /// 字重 0 细 / 1 常规 / 2 中 / 3 粗
    var fontWeight: Int = 1
    /// 两端对齐（关 = 左对齐）
    var justify: Bool = true
    /// 首行缩进两字
    var firstLineIndent: Bool = true
    /// 阅读时保持屏幕常亮
    var keepAwake: Bool = false
    /// 对话（引号内文字）高亮
    var dialogueHighlight: Bool = false
    /// 预制高亮：数字 / 书名号《》/ 括号【】，可分别开关。
    var numberHighlight: Bool = false
    var bookTitleHighlight: Bool = false
    var bracketHighlight: Bool = false
    var highlightRules: [HighlightRule] = []
    var replaceRules: [PurifyRule] = []
    /// 气泡样式 0 胶囊 / 1 圆点 / 2 纯数字；气泡大小 0 小 / 1 中 / 2 大
    var bubbleStyle: Int = 0
    var bubbleSize: Int = 1
    /// 章节标题：字号 / 对齐 0 左 1 中 / 显示
    var titleSize: Double = 22
    var titleAlignment: Int = 0
    var showChapterTitle: Bool = true
    /// 页眉（书名·章名）/ 页脚（页码、进度、时间、电量）
    var showHeader: Bool = false
    /// v18 起底部常驻「本章剩余 N 页」，页脚页码默认关（可在此打开叠加）。
    var footerPage: Bool = false
    var footerProgress: Bool = false
    var footerTime: Bool = false
    var footerBattery: Bool = false
    /// 朗读：语速倍率 / 音调 / 声音标识（空 = 系统默认中文声）
    var speechRate: Double = 1.0
    /// 阅读亮度 0.05–1；-1 = 未设置（跟随系统亮度）。退出阅读恢复系统亮度，再进按此值。
    var brightness: Double = -1
    var speechPitch: Double = 1.0
    var speechVoiceId: String = ""
    /// 九宫格按键区动作（行优先 9 格）：0 无 / 1 上一页 / 2 下一页 / 3 菜单 / 4 目录 / 5 设置 / 6 书签
    var tapZones: [Int] = [1, 3, 2, 1, 3, 2, 1, 3, 2]

    mutating func apply(_ preset: ReadingPreset) {
        self.preset = preset
        switch preset {
        case .daily:
            fontSize = 17.5; lineSpacing = 10; paragraphSpacing = 12; horizontalMargin = 22; night = false
        case .bedtime:
            fontSize = 18.5; lineSpacing = 12; paragraphSpacing = 14; horizontalMargin = 24; night = true
        case .focus:
            fontSize = 16.5; lineSpacing = 8; paragraphSpacing = 10; horizontalMargin = 20; night = false
        case .custom:
            break
        }
    }

    private enum CodingKeys: String, CodingKey {
        case preset, fontSize, lineSpacing, paragraphSpacing, horizontalMargin, topMargin, bottomMargin, night, pageMode
        case fontName, lightPaper, darkPaper, followSystem, fontWeight, justify, firstLineIndent
        case keepAwake, dialogueHighlight, numberHighlight, bookTitleHighlight, bracketHighlight
        case highlightRules, replaceRules, bubbleStyle, bubbleSize
        case titleSize, titleAlignment, showChapterTitle, showHeader
        case footerPage, footerProgress, footerTime, footerBattery
        case speechRate, speechPitch, speechVoiceId, tapZones, brightness
    }

    /// 容错解码：旧版本存档缺新字段时逐项回退默认值，不整份设置丢失。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ReaderSettings()
        preset = try c.decodeIfPresent(ReadingPreset.self, forKey: .preset) ?? d.preset
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? d.fontSize
        lineSpacing = try c.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? d.lineSpacing
        paragraphSpacing = try c.decodeIfPresent(Double.self, forKey: .paragraphSpacing) ?? d.paragraphSpacing
        horizontalMargin = try c.decodeIfPresent(Double.self, forKey: .horizontalMargin) ?? d.horizontalMargin
        topMargin = try c.decodeIfPresent(Double.self, forKey: .topMargin) ?? d.topMargin
        bottomMargin = try c.decodeIfPresent(Double.self, forKey: .bottomMargin) ?? d.bottomMargin
        night = try c.decodeIfPresent(Bool.self, forKey: .night) ?? d.night
        pageMode = try c.decodeIfPresent(Int.self, forKey: .pageMode) ?? d.pageMode
        fontName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? d.fontName
        lightPaper = try c.decodeIfPresent(Int.self, forKey: .lightPaper) ?? d.lightPaper
        darkPaper = try c.decodeIfPresent(Int.self, forKey: .darkPaper) ?? d.darkPaper
        followSystem = try c.decodeIfPresent(Bool.self, forKey: .followSystem) ?? d.followSystem
        fontWeight = try c.decodeIfPresent(Int.self, forKey: .fontWeight) ?? d.fontWeight
        justify = try c.decodeIfPresent(Bool.self, forKey: .justify) ?? d.justify
        firstLineIndent = try c.decodeIfPresent(Bool.self, forKey: .firstLineIndent) ?? d.firstLineIndent
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? d.keepAwake
        dialogueHighlight = try c.decodeIfPresent(Bool.self, forKey: .dialogueHighlight) ?? d.dialogueHighlight
        numberHighlight = try c.decodeIfPresent(Bool.self, forKey: .numberHighlight) ?? d.numberHighlight
        bookTitleHighlight = try c.decodeIfPresent(Bool.self, forKey: .bookTitleHighlight) ?? d.bookTitleHighlight
        bracketHighlight = try c.decodeIfPresent(Bool.self, forKey: .bracketHighlight) ?? d.bracketHighlight
        highlightRules = try c.decodeIfPresent([HighlightRule].self, forKey: .highlightRules) ?? d.highlightRules
        replaceRules = try c.decodeIfPresent([PurifyRule].self, forKey: .replaceRules) ?? d.replaceRules
        bubbleStyle = try c.decodeIfPresent(Int.self, forKey: .bubbleStyle) ?? d.bubbleStyle
        bubbleSize = try c.decodeIfPresent(Int.self, forKey: .bubbleSize) ?? d.bubbleSize
        titleSize = try c.decodeIfPresent(Double.self, forKey: .titleSize) ?? d.titleSize
        titleAlignment = try c.decodeIfPresent(Int.self, forKey: .titleAlignment) ?? d.titleAlignment
        showChapterTitle = try c.decodeIfPresent(Bool.self, forKey: .showChapterTitle) ?? d.showChapterTitle
        showHeader = try c.decodeIfPresent(Bool.self, forKey: .showHeader) ?? d.showHeader
        footerPage = try c.decodeIfPresent(Bool.self, forKey: .footerPage) ?? d.footerPage
        footerProgress = try c.decodeIfPresent(Bool.self, forKey: .footerProgress) ?? d.footerProgress
        footerTime = try c.decodeIfPresent(Bool.self, forKey: .footerTime) ?? d.footerTime
        footerBattery = try c.decodeIfPresent(Bool.self, forKey: .footerBattery) ?? d.footerBattery
        speechRate = try c.decodeIfPresent(Double.self, forKey: .speechRate) ?? d.speechRate
        speechPitch = try c.decodeIfPresent(Double.self, forKey: .speechPitch) ?? d.speechPitch
        speechVoiceId = try c.decodeIfPresent(String.self, forKey: .speechVoiceId) ?? d.speechVoiceId
        tapZones = try c.decodeIfPresent([Int].self, forKey: .tapZones) ?? d.tapZones
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? d.brightness
    }

    init() {}
}

// MARK: - 评论（段评 / 本章说 / 作者说 / 热评）
//
// 硬规则：只承载书源真实返回的评论数据，不模拟、不造假。
// - 段评气泡的计数必须是书源返回的真实总数；条目可以少于总数（分页未拉全），UI 如实标注已显示/总数。
// - 本章说、作者说、热评没有真实条目时整块不显示，绝不拿章节正文（尤其最后一句）冒充。
// - 引擎未接入或书源无评论规则时返回 ChapterComments.empty，不报错、不挡正文。

/// 单条评论（段评 / 本章说 / 作者说 / 热评共用）。
struct CommentEntry: Identifiable, Codable, Hashable {
    /// 书源给的稳定 id；书源没给时适配层生成（作者+时间+内容摘要），仅用于列表身份。
    var id: String = UUID().uuidString
    var author: String = ""
    var avatarUrl: String?
    var content: String = ""
    /// 书源返回的点赞数；没返回为 nil，UI 不显示，不编造。
    var likeCount: Int?
    /// 书源返回的回复数；没返回为 nil，UI 不显示。
    var replyCount: Int?
    /// 书源原样给的时间文案（如「2小时前」「2026-12-01」），不自行推算。
    var createdAtText: String?

    private enum CodingKeys: String, CodingKey {
        case id, author, avatarUrl, content, likeCount, replyCount, createdAtText
    }

    /// 内容为空的条目视为无效，UI 一律过滤，不留占位。
    var hasContent: Bool {
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension CommentEntry {
    // 容错解码：引擎 JSON 缺字段时用默认值，不整批失败。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        avatarUrl = try c.decodeIfPresent(String.self, forKey: .avatarUrl)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        likeCount = try c.decodeIfPresent(Int.self, forKey: .likeCount)
        replyCount = try c.decodeIfPresent(Int.self, forKey: .replyCount)
        createdAtText = try c.decodeIfPresent(String.self, forKey: .createdAtText)
    }
}

/// 某一段的段评。
/// paragraphIndex 对齐规则（引擎与阅读页的契约）：正文按 "\n" 切分、逐段 trim、去掉空段后的
/// 0 起序号，与 ReaderView.paragraphs 完全一致。对不齐的序号 UI 直接丢弃，不挂到错误段落上。
struct ParagraphComments: Identifiable, Codable, Hashable {
    private enum CodingKeys: String, CodingKey {
        case paragraphIndex, count, entries, actionUrl, actionScript
    }

    var paragraphIndex: Int
    /// 书源返回的该段段评真实总数（可能大于 entries.count）。
    var count: Int = 0
    var entries: [CommentEntry] = []
    /// 书源段评页地址（条目未直接返回时点开走真实链接，不编造条目）。
    var actionUrl: String?
    /// 书源段评动作脚本（点开时在书源运行时执行加载真实条目）。
    var actionScript: String?
    var id: Int { paragraphIndex }

    /// 气泡上显示的数字：真实总数优先；总数缺失（0）但有真实条目时显示条目数，不编造。
    var displayCount: Int { max(count, entries.filter(\.hasContent).count) }
}

/// 一章的全部评论结构。任一部分为空，UI 对应整块不显示。
struct ChapterComments: Codable, Hashable {
    private enum CodingKeys: String, CodingKey {
        case paragraphComments, chapterComments, chapterCommentCount, authorNotes, hotComments
        case chapterActionUrl, authorActionUrl, chapterActionScript, authorActionScript, hotActionScript
    }

    /// 段评（按段落序号）。
    var paragraphComments: [ParagraphComments] = []
    /// 本章说条目（章末展示，默认前三条）。
    var chapterComments: [CommentEntry] = []
    /// 本章说真实总数；书源没给为 nil，UI 只显示「本章说」不带数字，不拿条目数冒充总数。
    var chapterCommentCount: Int?
    /// 作者说条目（书源明确返回的作者留言；没有就空，绝不拿正文冒充）。
    var authorNotes: [CommentEntry] = []
    /// 热评条目（章级热门评论；没有就空）。
    var hotComments: [CommentEntry] = []
    /// 本章说/作者说真实页面地址（只有计数时点开走链接）。
    var chapterActionUrl: String?
    var authorActionUrl: String?
    /// 书源本章说/作者说/热评动作脚本（有计数时执行加载真实条目，
    /// 加载不到 UI 整块不显示）。
    var chapterActionScript: String?
    var authorActionScript: String?
    var hotActionScript: String?

    static let empty = ChapterComments()

    var isEmpty: Bool {
        paragraphComments.allSatisfy { $0.displayCount == 0 }
            && chapterComments.allSatisfy { !$0.hasContent }
            && authorNotes.allSatisfy { !$0.hasContent }
            && hotComments.allSatisfy { !$0.hasContent }
    }

    func paragraph(_ index: Int) -> ParagraphComments? {
        paragraphComments.first { $0.paragraphIndex == index }
    }
}

extension ParagraphComments {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 序号缺失记 -1，UI 按越界丢弃，不挂到错误段落。
        paragraphIndex = try c.decodeIfPresent(Int.self, forKey: .paragraphIndex) ?? -1
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
        entries = try c.decodeIfPresent([CommentEntry].self, forKey: .entries) ?? []
        actionUrl = try c.decodeIfPresent(String.self, forKey: .actionUrl)
        actionScript = try c.decodeIfPresent(String.self, forKey: .actionScript)
    }
}

extension ChapterComments {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paragraphComments = try c.decodeIfPresent([ParagraphComments].self, forKey: .paragraphComments) ?? []
        chapterComments = try c.decodeIfPresent([CommentEntry].self, forKey: .chapterComments) ?? []
        chapterCommentCount = try c.decodeIfPresent(Int.self, forKey: .chapterCommentCount)
        authorNotes = try c.decodeIfPresent([CommentEntry].self, forKey: .authorNotes) ?? []
        hotComments = try c.decodeIfPresent([CommentEntry].self, forKey: .hotComments) ?? []
        chapterActionUrl = try c.decodeIfPresent(String.self, forKey: .chapterActionUrl)
        authorActionUrl = try c.decodeIfPresent(String.self, forKey: .authorActionUrl)
        chapterActionScript = try c.decodeIfPresent(String.self, forKey: .chapterActionScript)
        authorActionScript = try c.decodeIfPresent(String.self, forKey: .authorActionScript)
        hotActionScript = try c.decodeIfPresent(String.self, forKey: .hotActionScript)
    }
}

// MARK: - 主题包

/// 纸纹：阅读纸面与主题预览的底纹种类。
enum ThemePaperTexture: String, Codable, CaseIterable {
    case none, grain, fibers, dots
    var label: String {
        switch self {
        case .none: return "无纹"
        case .grain: return "细砂"
        case .fibers: return "纸纤维"
        case .dots: return "点阵"
        }
    }
}

/// 图标风格：影响图标用实心/描线变体与字重（工坊预览与「我的」入口已生效，
/// 全局页签图标待 RootView 接入同一映射）。
enum ThemeIconStyle: String, Codable, CaseIterable {
    case glass, line, solid
    var label: String {
        switch self {
        case .glass: return "玻璃实心"
        case .line: return "细线描边"
        case .solid: return "粗实心"
        }
    }
}

/// 主题包：一组参数整套替换（配色 / 纸纹 / 图标风格 / 圆角），一键应用。
/// 颜色用十六进制字符串存（"#RRGGBB" 或带透明度 "#RRGGBBAA"），便于 JSON 导入导出与手改。
struct ThemePack: Identifiable, Codable, Hashable {
    /// 预设为 "preset.xxx"，自定义为 UUID 字符串。
    var id: String
    var name: String
    var isPreset: Bool = false
    var backgroundHex: String
    var paperHex: String
    var accentHex: String
    var inkHex: String
    var secondaryHex: String
    var borderHex: String
    /// 卡片圆角（pt），保存/导入时夹到 0...32。
    var cornerRadius: Double = 20
    var paperTexture: ThemePaperTexture = .grain
    var iconStyle: ThemeIconStyle = .glass
    /// 自制图标：槽位(home/shelf/discover/mine/search) -> SF Symbol 名，
    /// 空 = 用默认图标；随主题包保存/导入导出整套替换。
    var customIcons: [String: String] = [:]
    /// 深色包：界面按深色配色走（玻璃材质、导航栏、阅读纸面）。
    var isDark: Bool = false

    private enum CodingKeys: String, CodingKey {
        case id, name, isPreset, backgroundHex, paperHex, accentHex, inkHex,
             secondaryHex, borderHex, cornerRadius, paperTexture, iconStyle, isDark, customIcons
    }
}

extension ThemePack {
    // 容错解码：导入的 JSON 缺字段时回退到月璃默认值，不整包失败；
    // 颜色字符串的合法性在 ThemePackStore 导入/保存时再校验清洗。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名主题"
        isPreset = try c.decodeIfPresent(Bool.self, forKey: .isPreset) ?? false
        backgroundHex = try c.decodeIfPresent(String.self, forKey: .backgroundHex) ?? "#FAF6EE"
        paperHex = try c.decodeIfPresent(String.self, forKey: .paperHex) ?? "#FBF8F1"
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex) ?? "#2E9E7B"
        inkHex = try c.decodeIfPresent(String.self, forKey: .inkHex) ?? "#2B2620"
        secondaryHex = try c.decodeIfPresent(String.self, forKey: .secondaryHex) ?? "#8A7F70"
        borderHex = try c.decodeIfPresent(String.self, forKey: .borderHex) ?? "#D9CCB88C"
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 20
        paperTexture = try c.decodeIfPresent(ThemePaperTexture.self, forKey: .paperTexture) ?? .grain
        iconStyle = try c.decodeIfPresent(ThemeIconStyle.self, forKey: .iconStyle) ?? .glass
        isDark = try c.decodeIfPresent(Bool.self, forKey: .isDark) ?? false
        customIcons = try c.decodeIfPresent([String: String].self, forKey: .customIcons) ?? [:]
    }
}

// MARK: - 纯文本清洗（简介等书源返回的 HTML 片段）

/// 把书源简介里的 HTML 转成可读纯文本：<br>/<p> 转换行、去其余标签、
/// 解常见实体、折叠多余空行。详情页/本地详情共用，不再裸露 <br> 等标签。
enum TextClean {
    /// 与 String.strippedHTMLText 同一份实现，避免两套清洗逻辑分叉。
    static func plainText(_ raw: String) -> String {
        raw.strippedHTMLText
    }
}
