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

    var needsLogin: Bool { !loginUrl.trimmingCharacters(in: .whitespaces).isEmpty }
    var hasSearch: Bool { !searchUrl.trimmingCharacters(in: .whitespaces).isEmpty }
    var hasExplore: Bool { enabledExplore && !exploreUrl.trimmingCharacters(in: .whitespaces).isEmpty }
    /// 聚合源特征：发现分类里带大量功能入口的源靠规则判断不靠名字猜，
    /// 这里只认显式标记——分组或名称含「聚合」。
    var isAggregate: Bool { group.contains("聚合") || bookSourceName.contains("聚合") }

    /// 类型识别：优先 bookSourceType（1 音频/2 漫画/3 电子书/4 视频），
    /// 缺失时按规则特征推断（正文取 img→漫画，含 m3u8/mp4→视频，
    /// 含 mp3/m4a→音频，再看名称/分组关键词），与 Flutter 版一致。
    var mediaType: MediaType {
        switch bookSourceType {
        case 1: return .audio
        case 2: return .comic
        case 3: return .ebook
        case 4: return .video
        default: break
        }
        let raw = rawJSON.lowercased()
        if raw.contains("m3u8") || raw.contains(".mp4") || raw.contains("video") && raw.contains("play") {
            return .video
        }
        if raw.contains(".mp3") || raw.contains(".m4a") || raw.contains("audio") && raw.contains("play") {
            return .audio
        }
        // 正文规则直接抓图片 = 漫画源的典型特征。
        if raw.contains("\"rulecontent\"") && (raw.contains("img") || raw.contains("image")) {
            return .comic
        }
        let hint = bookSourceName + group
        if hint.contains("漫画") || hint.contains("漫畫") { return .comic }
        if hint.contains("视频") || hint.contains("影視") || hint.contains("影视") { return .video }
        if hint.contains("听书") || hint.contains("音频") || hint.contains("有声") { return .audio }
        return .novel
    }

    private enum CodingKeys: String, CodingKey {
        case bookSourceName, bookSourceUrl, bookSourceType, enabled, rawJSON
        case group, loginUrl, searchUrl, exploreUrl, enabledExplore, customOrder
        case lastCheckStatus, lastCheckLatencyMs, lastCheckMessage, lastCheckAt
    }
}

extension BookSource {
    // 容错解码：旧版本持久化的书源缺新字段时用默认值，不整批丢失。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceName = try c.decodeIfPresent(String.self, forKey: .bookSourceName) ?? ""
        bookSourceUrl = try c.decodeIfPresent(String.self, forKey: .bookSourceUrl) ?? ""
        bookSourceType = try c.decodeIfPresent(Int.self, forKey: .bookSourceType) ?? 0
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
    var mediaType: MediaType = .novel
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

struct ReaderSettings: Codable, Hashable {
    var preset: ReadingPreset = .daily
    var fontSize: Double = 17.5
    var lineSpacing: Double = 10
    var paragraphSpacing: Double = 12
    var horizontalMargin: Double = 22
    var night: Bool = false
    /// 0 平移翻页 / 1 无动画 / 2 上下滚动
    var pageMode: Int = 0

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
        case paragraphIndex, count, entries
    }

    var paragraphIndex: Int
    /// 书源返回的该段段评真实总数（可能大于 entries.count）。
    var count: Int = 0
    var entries: [CommentEntry] = []
    var id: Int { paragraphIndex }

    /// 气泡上显示的数字：真实总数优先；总数缺失（0）但有真实条目时显示条目数，不编造。
    var displayCount: Int { max(count, entries.filter(\.hasContent).count) }
}

/// 一章的全部评论结构。任一部分为空，UI 对应整块不显示。
struct ChapterComments: Codable, Hashable {
    private enum CodingKeys: String, CodingKey {
        case paragraphComments, chapterComments, chapterCommentCount, authorNotes, hotComments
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
    /// 深色包：界面按深色配色走（玻璃材质、导航栏、阅读纸面）。
    var isDark: Bool = false

    private enum CodingKeys: String, CodingKey {
        case id, name, isPreset, backgroundHex, paperHex, accentHex, inkHex,
             secondaryHex, borderHex, cornerRadius, paperTexture, iconStyle, isDark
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
    }
}
