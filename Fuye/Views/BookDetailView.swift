import SwiftUI
import UIKit

/// 书籍详情（对齐 Flutter 版 detail_screen）：
/// 头部大封面 + 衬线书名/作者/元信息/标签/真实进度条、开始·继续 + 加入藏书、
/// 简介展开收起（HTML 标签清洗后显示）、书源卡（当前源/换源/登录/刷新）、
/// 目录卡（首章/最新、展开全部、正序/倒序、选集单位随媒体类型）、
/// 分享复制、错误友好提示 + 重试 + 原始详情折叠。
/// 封面只显示封面本身，书名作者只在右侧出现一次（不再用带标题的 BookCell 重复一块）。
struct BookDetailView: View {
    @EnvironmentObject var store: AppStore
    var book: Book
    @State private var detail: Book?
    @State private var chapters: [Chapter] = []
    @State private var tocExpanded = false
    @State private var reversed = false
    @State private var introExpanded = false
    @State private var loading = true
    @State private var error: String?
    @State private var showErrorDetail = false
    @State private var readerChapter: Chapter?
    @State private var showSwitchSource = false
    @State private var loginSource: BookSource?
    @State private var switchedBook: Book?

    private var shown: Book { detail ?? book }
    /// 阅读路由按每本书判定：手动改（记住）> 内容判定（分类/目录
    /// 集·话·章）> 源类型默认。混合源的视频/漫画/小说各开各的界面。
    private var effectiveMediaType: MediaType {
        store.effectiveMediaType(for: shown, chapters: chapters)
    }
    private var progress: ReadingProgress? {
        store.progress(for: book)
    }
    private var isMedia: Bool {
        effectiveMediaType == .comic || effectiveMediaType == .video
    }
    private var unit: String {
        switch effectiveMediaType {
        case .comic: return "话"
        case .video: return "集"
        default: return "章"
        }
    }
    /// 简介清洗后文本（去 <br> 等 HTML 标签、解实体）；为空显示「暂无简介」。
    private var intro: String { TextClean.plainText(shown.intro) }
    /// kind 常见形态「玄幻,连载」/「都市|完结」：拆成标签 chips，只显示真实返回的。
    private var tags: [String] {
        (shown.kind ?? "")
            .components(separatedBy: CharacterSet(charactersIn: ",，|/·、"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }
    private var orderedChapters: [Chapter] {
        reversed ? chapters.reversed() : chapters
    }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                headerCard
                actionRow
                if loading {
                    ProgressView().tint(Yueli.accent)
                        .frame(maxWidth: .infinity)
                }
                introSection
                sourceSection
                if chapters.isEmpty {
                    chapterStateCard
                } else {
                    tocCard
                }
            }.padding(18).padding(.bottom, 40)
        }
        .background(DawnBackground())
        .navigationTitle("\(effectiveMediaType.label)详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        store.setMediaOverride(nil, for: shown)
                    } label: {
                        Label("自动判定（当前：\(effectiveMediaType.label)）",
                              systemImage: store.mediaOverrides[shown.id] == nil
                                  ? "checkmark" : "wand.and.stars")
                    }
                    ForEach([MediaType.novel, .comic, .video, .audio], id: \.self) { type in
                        Button {
                            store.setMediaOverride(type, for: shown)
                        } label: {
                            Label("按\(type.label)打开",
                                  systemImage: store.mediaOverrides[shown.id] == type.rawValue
                                      ? "checkmark" : "circle")
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.on.rectangle")
                }
                .accessibilityLabel("打开类型")
                if let source = store.source(for: shown) {
                    Button {
                        loginSource = source
                    } label: {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                    }
                    .accessibilityLabel("书源登录")
                }
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading)
                .accessibilityLabel("刷新详情与目录")
            }
        }
        .navigationDestination(isPresented: Binding(get: { readerChapter != nil }, set: { if !$0 { readerChapter = nil } })) {
            if let chapter = readerChapter {
                switch effectiveMediaType {
                case .comic:
                    OnlineComicView(book: shown, chapters: chapters, startIndex: chapter.index)
                case .video:
                    OnlineVideoView(book: shown, chapters: chapters, startIndex: chapter.index)
                default:
                    ReaderView(book: shown, chapters: chapters, startIndex: chapter.index)
                }
            }
        }
        .navigationDestination(isPresented: Binding(get: { switchedBook != nil }, set: { if !$0 { switchedBook = nil } })) {
            if let switchedBook { BookDetailView(book: switchedBook) }
        }
        .sheet(isPresented: $showSwitchSource) {
            SwitchSourceView(book: shown) { picked in
                switchedBook = picked
            }
            .glassSheet()
        }
        .sheet(item: $loginSource) { source in
            SourceLoginView(source: source).glassSheet()
        }
        .task { await load() }
    }

    // MARK: 头部

    private var headerCard: some View {
        GlassCard {
            HStack(alignment: .top, spacing: 16) {
                CoverImageView(book: shown).frame(width: 108)
                VStack(alignment: .leading, spacing: 6) {
                    Text(shown.title)
                        .font(.system(size: 20, weight: .bold, design: .serif))
                        .foregroundStyle(Yueli.ink)
                    Text(shown.author.trimmingCharacters(in: .whitespaces).isEmpty
                         ? "作者未知" : shown.author)
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                    let meta = metaLine
                    if !meta.isEmpty {
                        Text(meta).font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                    if let latest = shown.latestChapter, !latest.isEmpty {
                        Text("最新：\(latest)")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                            .lineLimit(2)
                    }
                    if let p = progress {
                        if p.totalChapters > 0 {
                            ProgressView(
                                value: Double(min(p.chapterIndex + 1, p.totalChapters)),
                                total: Double(p.totalChapters))
                                .tint(Yueli.accent)
                            Text("已读 \(Int((Double(p.chapterIndex + 1) / Double(p.totalChapters) * 100).rounded()))% · 读至第 \(p.chapterIndex + 1) \(unit)")
                                .font(.caption).foregroundStyle(Yueli.secondary)
                        } else {
                            Text("读至第 \(p.chapterIndex + 1) \(unit)")
                                .font(.subheadline).foregroundStyle(Yueli.accent)
                        }
                    }
                    if !tags.isEmpty {
                        FlowChips(tags: tags)
                    }
                }
                Spacer(minLength: 0)
            }.padding(16)
        }
    }

    private var metaLine: String {
        var parts: [String] = []
        if let wordCount = shown.wordCount, !wordCount.isEmpty {
            parts.append(wordCount)
        }
        if !chapters.isEmpty {
            parts.append("共 \(chapters.count) \(unit)")
        }
        if let source = store.source(for: shown) {
            parts.append(source.bookSourceName)
        }
        return parts.joined(separator: " · ")
    }

    private var actionRow: some View {
        HStack(spacing: 12) {
            Button {
                openReader()
            } label: {
                Text(primaryLabel)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .systemGlassButton(prominent: true)
            .disabled(loading)
            Button {
                store.toggleShelf(shown)
            } label: {
                Label(store.isOnShelf(shown) ? "已在藏书" : "加入藏书",
                      systemImage: store.isOnShelf(shown) ? "checkmark" : "bookmark")
                    .padding(.vertical, 6)
            }
            .systemGlassButton()
        }
    }

    private var primaryLabel: String {
        if loading { return isMedia ? "选集加载中…" : "目录加载中…" }
        switch effectiveMediaType {
        case .video: return progress == nil ? "开始播放" : "继续播放"
        case .comic: return progress == nil ? "开始看漫画" : "继续看漫画"
        case .audio: return progress == nil ? "开始听" : "继续听"
        default: return progress == nil ? "开始阅读" : "继续阅读"
        }
    }

    private func openReader() {
        guard !chapters.isEmpty else {
            Task { await load() }
            return
        }
        let index = min(progress?.chapterIndex ?? 0, chapters.count - 1)
        readerChapter = chapters[max(index, 0)]
    }

    // MARK: 简介

    private var introSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("简介").font(.headline).foregroundStyle(Yueli.ink)
            GlassCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(intro.isEmpty ? "暂无简介" : intro)
                        .font(.subheadline)
                        .foregroundStyle(intro.isEmpty ? Yueli.secondary : Yueli.ink)
                        .lineSpacing(4)
                        .lineLimit(introExpanded ? nil : 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if intro.count > 110 {
                        Button {
                            withAnimation { introExpanded.toggle() }
                        } label: {
                            HStack(spacing: 2) {
                                Text(introExpanded ? "收起" : "展开简介")
                                Image(systemName: introExpanded
                                      ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.bold))
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Yueli.accent)
                        }.buttonStyle(.plain)
                    }
                }.padding(16)
            }
        }
    }

    // MARK: 书源

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("书源").font(.headline).foregroundStyle(Yueli.ink)
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("当前书源").font(.caption).foregroundStyle(Yueli.secondary)
                            Text(store.source(for: shown)?.bookSourceName ?? "暂无可用书源")
                                .font(.system(size: 15, weight: .semibold, design: .serif))
                                .foregroundStyle(Yueli.ink).lineLimit(1)
                        }
                        Spacer()
                        Button {
                            showSwitchSource = true
                        } label: {
                            Label("换源", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .systemGlassButton()
                        .disabled(loading)
                    }
                    // 登录/刷新只留右上角，这里不重复。
                }.padding(16)
            }
        }
    }

    // MARK: 目录

    private var tocCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(isMedia ? "选集" : "目录", systemImage: "list.bullet")
                        .font(.headline).foregroundStyle(Yueli.ink)
                    Spacer()
                    if tocExpanded || chapters.count <= 2 {
                        orderToggle
                    }
                    Button {
                        withAnimation { tocExpanded.toggle() }
                    } label: {
                        HStack(spacing: 2) {
                            Text("共 \(chapters.count) \(unit)")
                            Image(systemName: tocExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(Yueli.accent)
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .disabled(chapters.count <= 2)
                }
                if tocExpanded || chapters.count <= 2 {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(orderedChapters) { chapter in
                            chapterRow(chapter)
                            Divider()
                        }
                    }
                    if chapters.count > 2 {
                        Button {
                            withAnimation { tocExpanded = false }
                        } label: {
                            HStack(spacing: 2) {
                                Text("收起目录")
                                Image(systemName: "chevron.up")
                                    .font(.caption2.weight(.bold))
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Yueli.accent)
                        }.buttonStyle(.plain)
                    }
                } else {
                    if let first = chapters.first {
                        tocSummaryRow(tag: "首\(unit)", chapter: first, highlighted: false)
                    }
                    if let last = chapters.last, chapters.count > 1 {
                        Divider()
                        tocSummaryRow(tag: "最新", chapter: last, highlighted: true)
                    }
                }
                if let updateTime = shown.updateTime, !updateTime.isEmpty {
                    Text("更新于 \(updateTime)").font(.caption).foregroundStyle(Yueli.secondary)
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var orderToggle: some View {
        HStack(spacing: 0) {
            orderSegment("正序", selected: !reversed) { reversed = false }
            orderSegment("倒序", selected: reversed) { reversed = true }
        }
        .padding(2)
        .background(Color.gray.opacity(0.14), in: Capsule())
    }

    private func orderSegment(_ title: String, selected: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(selected ? Yueli.accent : Color.clear, in: Capsule())
                .foregroundStyle(selected ? .white : Yueli.secondary)
        }.buttonStyle(.plain)
    }

    private func chapterRow(_ chapter: Chapter) -> some View {
        Button { readerChapter = chapter } label: {
            HStack(spacing: 10) {
                Text("\(chapter.index + 1)")
                    .font(.caption).foregroundStyle(Yueli.secondary)
                    .frame(width: 36, alignment: .trailing)
                Text(chapter.title).font(.subheadline).lineLimit(1)
                    .foregroundStyle(progress?.chapterIndex == chapter.index
                                     ? Yueli.accent : Yueli.ink)
                Spacer()
                if progress?.chapterIndex == chapter.index {
                    Text("读到这里").font(.caption2.weight(.bold))
                        .foregroundStyle(Yueli.accent)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Yueli.secondary)
            }.padding(.vertical, 7)
        }.buttonStyle(.plain)
    }

    private func tocSummaryRow(tag: String, chapter: Chapter, highlighted: Bool) -> some View {
        Button { readerChapter = chapter } label: {
            HStack(spacing: 10) {
                Text(tag).font(.caption2.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(highlighted ? Yueli.accent.opacity(0.16) : Color.gray.opacity(0.14),
                                in: Capsule())
                    .foregroundStyle(highlighted ? Yueli.accent : Yueli.secondary)
                Text(chapter.title).font(.subheadline).lineLimit(1).foregroundStyle(Yueli.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Yueli.secondary)
            }.padding(.vertical, 4)
        }.buttonStyle(.plain)
    }

    /// 目录为空/加载失败：友好提示 + 重试，原始异常折叠查看（对齐 Flutter）。
    private var chapterStateCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Label(isMedia ? "选集" : "目录", systemImage: "list.bullet")
                    .font(.headline).foregroundStyle(Yueli.ink)
                if loading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("目录加载中…").font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                } else {
                    Text(error == nil
                         ? (isMedia ? "暂无可选\(unit)" : "暂无章节")
                         : "目录没加载出来，可能是书源需要登录或规则已失效")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                    HStack(spacing: 10) {
                        Button("重试") { Task { await load() } }
                            .systemGlassButton(prominent: true)
                        if error != nil {
                            Button(showErrorDetail ? "收起详情" : "查看详情") {
                                withAnimation { showErrorDetail.toggle() }
                            }
                            .font(.subheadline).foregroundStyle(Yueli.accent)
                            .buttonStyle(.plain)
                        }
                    }
                    if showErrorDetail, let error {
                        Text(error)
                            .font(.caption).foregroundStyle(Yueli.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 动作与加载

    private func load() async {
        guard let source = store.source(for: book) else {
            loading = false
            error = "找不到这本书的书源"
            return
        }
        loading = true
        error = nil
        showErrorDetail = false
        // 目录缓存秒显（过期也先显），后台拉新目录再替换。
        if let adapter = store.engine as? SwiftSuiteEngineAdapter {
            let cached = adapter.cachedToc(source: source, book: book)
            if !cached.isEmpty {
                chapters = cached
                loading = false
            }
        }
        // 详情与目录并行且各自上屏：谁先回来谁先显示，目录第一页
        // 先渲染、后续分页后台补齐，不等齐才出画面。
        let engine = store.engine
        let adapter = engine as? SwiftSuiteEngineAdapter
        var errors: [String] = []
        await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                do {
                    var info = try await Task.detached(priority: .userInitiated) {
                        try await engine.bookInfo(source: source, book: book)
                    }.value
                    if (info.coverUrl ?? "").isEmpty { info.coverUrl = book.coverUrl }
                    if info.intro.isEmpty { info.intro = book.intro }
                    if info.author.isEmpty { info.author = book.author }
                    if info.title.isEmpty { info.title = book.title }
                    if (info.latestChapter ?? "").isEmpty { info.latestChapter = book.latestChapter }
                    if (info.kind ?? "").isEmpty { info.kind = book.kind }
                    if (info.wordCount ?? "").isEmpty { info.wordCount = book.wordCount }
                    if (info.updateTime ?? "").isEmpty { info.updateTime = book.updateTime }
                    detail = info
                    return nil
                } catch {
                    return "详情：\(AppStore.classify(error))"
                }
            }
            group.addTask { @MainActor in
                do {
                    let toc: [Chapter]
                    if let adapter {
                        toc = try await adapter.toc(
                            source: source, book: book
                        ) { progress in
                            Task { @MainActor in
                                // 增量上屏：第一页/后续每页累计目录直接换上，
                                // 但不让增量结果比已显示的缓存更短时闪退。
                                if progress.count >= chapters.count {
                                    chapters = progress
                                }
                                loading = false
                            }
                        }
                    } else {
                        toc = try await engine.toc(source: source, book: book)
                    }
                    chapters = toc.enumerated().map { i, c in
                        var c = c; c.index = i; return c
                    }
                    loading = false
                    return chapters.isEmpty
                        ? "目录为空，可能是书源需要登录或规则已失效" : nil
                } catch {
                    loading = false
                    return "目录：\(AppStore.classify(error))"
                }
            }
            for await message in group {
                if let message { errors.append(message) }
            }
        }
        loading = false
        error = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }
}

/// 标签 chips 流式排布（简单按行估宽换行，标签通常很少）。
private struct FlowChips: View {
    var tags: [String]
    var body: some View {
        // 用横向滚动兜底长标签串，避免自绘流式布局的测量复杂度。
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(tags, id: \.self) { tag in
                    Text(tag)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Yueli.accent.opacity(0.14), in: Capsule())
                        .foregroundStyle(Yueli.accent)
                        .lineLimit(1)
                }
            }
        }
    }
}
