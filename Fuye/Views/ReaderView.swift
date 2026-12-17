import SwiftUI
import UIKit
import CoreText

/// 阅读页：高度分页（按真实字体测高，段落可跨页拆分）、三档阅读感、
/// 透明玻璃工具栏、点中间呼出设置、翻页到边界切章、进度落盘进接着读。
///
/// 评论（真实数据，不模拟不造假）：
/// - 段评气泡内联在段落文字末尾，计数为书源真实总数；点开面板只显示该段段评。
/// - 本章说单独在文章末尾，默认真实前三条；作者说、热评同理。有才显示，没有整块不显示，
///   不拿正文冒充、不留占位。引擎未接入时 chapterComments 返回空，界面与无评论时一致。
/// - 分页测高给气泡与章末卡留高，宁可少一行不裁字。
/// 主题：纸面/墨色/强调色随当前主题包（ThemePackStore.shared）整套变化；夜间模式覆盖纸面。
struct ReaderView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var themeStore = ThemePackStore.shared
    var book: Book
    var chapters: [Chapter]
    var startIndex: Int

    @State private var chapterIndex: Int = 0
    @State private var pageIndex: Int = 0
    @State private var pages: [ReaderPage] = []
    @State private var rawText = ""
    @State private var loading = true
    @State private var error: String?
    @State private var showChrome = false
    @State private var showSettings = false
    @State private var viewport: CGSize = .zero

    // 评论状态：与正文并行加载，失败/为空都不影响阅读。
    @State private var comments: ChapterComments = .empty
    @State private var commentsChapterUrl: String?
    @State private var commentsTask: Task<Void, Never>?
    @State private var selectedParagraph: ParagraphComments?
    @State private var showAllChapterComments = false
    @State private var bubbleFrames: [Int: CGRect] = [:]
    @AppStorage("fuye.showParagraphComments") private var showBubbles = true
    @AppStorage("fuye.showChapterEndComments") private var showChapterEnd = true

    private var settings: ReaderSettings { store.readerSettings }
    private var pack: ThemePack { themeStore.current }
    private var chapter: Chapter? {
        chapters.indices.contains(chapterIndex) ? chapters[chapterIndex] : nil
    }
    /// 夜间覆盖：浅色包 + 夜间开时用固定深纸；深色包本身即夜间纸面，不再覆盖。
    private var nightOverride: Bool { settings.night && !pack.isDark }
    private var effectiveDark: Bool { settings.night || pack.isDark }
    private var paperColor: Color {
        nightOverride ? Color(.systemBackground) : Yueli.paper
    }
    private var inkColor: Color {
        nightOverride ? Color.primary : Yueli.ink
    }
    private var secondaryColor: Color {
        nightOverride ? Color.secondary : Yueli.secondary
    }
    private var accentColor: Color { .accentColor }
    private var lineHeight: CGFloat { CGFloat(settings.fontSize) + CGFloat(settings.lineSpacing) }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        GeometryReader { geo in
            ZStack {
                if nightOverride {
                    paperColor.ignoresSafeArea()
                } else {
                    ThemePaperBackground(pack: pack, flat: true)
                }
                content(size: geo.size)
                if showChrome { chrome }
            }
            .onAppear {
                viewport = geo.size
                chapterIndex = min(max(startIndex, 0), max(chapters.count - 1, 0))
                Task { await loadChapter(restorePage: true) }
            }
            .onChange(of: geo.size) { size in
                viewport = size
                repaginate(keepPage: true)
            }
            .onChange(of: settings) { _ in repaginate(keepPage: true) }
            .onChange(of: showBubbles) { _ in repaginate(keepPage: true) }
            .onChange(of: showChapterEnd) { _ in repaginate(keepPage: true) }
        }
        .preferredColorScheme(effectiveDark ? .dark : .light)
        .navigationBarBackButtonHidden(showChrome)
        .toolbar(showChrome ? .visible : .hidden, for: .navigationBar)
        .sheet(isPresented: $showSettings) { settingsSheet.glassSheet() }
        .sheet(item: $selectedParagraph) { paragraph in
            paragraphCommentsSheet(paragraph)
        }
        .sheet(isPresented: $showAllChapterComments) { allChapterCommentsSheet.glassSheet() }
    }

    // MARK: 评论数据（只取真实有效条目）

    private func validEntries(_ entries: [CommentEntry]) -> [CommentEntry] {
        entries.filter(\.hasContent)
    }
    private var validAuthorNotes: [CommentEntry] { validEntries(comments.authorNotes) }
    private var validChapterComments: [CommentEntry] { validEntries(comments.chapterComments) }
    private var validHotComments: [CommentEntry] { validEntries(comments.hotComments) }
    /// 章末展示条数：作者说 ≤2、本章说默认前三条、热评 ≤2；更多走「查看全部」。
    private var shownAuthorNotes: [CommentEntry] { Array(validAuthorNotes.prefix(2)) }
    private var shownChapterComments: [CommentEntry] { Array(validChapterComments.prefix(3)) }
    private var shownHotComments: [CommentEntry] { Array(validHotComments.prefix(2)) }
    /// 本章说总数大于已加载条目时如实标注，不假装已加载全部。
    private var chapterCommentsNote: String? {
        guard let total = comments.chapterCommentCount, total > validChapterComments.count else { return nil }
        return "共 \(total) 条 · 已加载 \(validChapterComments.count) 条"
    }

    // MARK: 正文

    @ViewBuilder
    private func content(size: CGSize) -> some View {
        if loading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载正文…").font(.subheadline).foregroundStyle(secondaryColor)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error {
            VStack(spacing: 14) {
                Text(error).font(.subheadline).foregroundStyle(secondaryColor)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Button("重试") { Task { await loadChapter(restorePage: false) } }
                    .systemGlassButton(prominent: true)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if settings.pageMode == 2 {
            scrollContent
        } else {
            pagedContent(size: size)
        }
    }

    /// 上下滚动：段落 + 段末气泡（真按钮）+ 章末卡。
    private var scrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: settings.paragraphSpacing) {
                chapterTitle
                ForEach(paragraphs.indices, id: \.self) { i in
                    paragraphBlock(text: paragraphs[i], paragraphIndex: i,
                                   bubbleCount: bubbleCount(for: i),
                                   layout: scrollBubbleLayout(text: paragraphs[i], paragraphIndex: i),
                                   paged: false)
                }
                if showChapterEnd {
                    if !shownAuthorNotes.isEmpty { endCard(kind: .authorNotes) }
                    if !shownChapterComments.isEmpty { endCard(kind: .chapterComments) }
                    if !shownHotComments.isEmpty { endCard(kind: .hotComments) }
                }
            }
            .padding(.horizontal, settings.horizontalMargin)
            .padding(.vertical, 24)
            .padding(.bottom, 40)
        }
        .onTapGesture { withAnimation { showChrome.toggle() } }
    }

    /// 分页：结构化块（段落块/章末卡块）；点左右翻页、点中间呼出工具栏、点气泡开段评。
    /// 气泡不是按钮而是内联视觉元素，靠其实际 frame 做命中判定，避免与翻页手势互相吞噬。
    private func pagedContent(size: CGSize) -> some View {
        ZStack {
            VStack(alignment: .leading, spacing: settings.paragraphSpacing) {
                if pageIndex == 0 { chapterTitle }
                if pages.indices.contains(pageIndex) {
                    ForEach(pages[pageIndex]) { block in
                        blockView(block)
                    }
                }
                Spacer()
                HStack {
                    if let chapter {
                        Text(chapter.title).font(.caption2).foregroundStyle(secondaryColor).lineLimit(1)
                    }
                    Spacer()
                    Text("\(pageIndex + 1) / \(max(pages.count, 1))")
                        .font(.caption2).foregroundStyle(secondaryColor)
                }
            }
            .padding(.horizontal, settings.horizontalMargin)
            .padding(.top, 24).padding(.bottom, 18)
            .id("\(chapterIndex)-\(pageIndex)")
            .transition(settings.pageMode == 1 ? .identity : .opacity)
        }
        .coordinateSpace(name: "readerPage")
        .onPreferenceChange(BubbleFrameKey.self) { bubbleFrames = $0 }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("readerPage"))
                .onEnded { value in handlePageGesture(value, width: size.width) }
        )
    }

    @ViewBuilder
    private func blockView(_ block: ReaderPageBlock) -> some View {
        switch block.kind {
        case .text:
            paragraphBlock(text: block.text, paragraphIndex: block.paragraphIndex,
                           bubbleCount: block.bubbleCount, layout: block.bubbleLayout, paged: true)
        case .authorNotes, .chapterComments, .hotComments:
            endCard(kind: block.kind)
        }
    }

    private var chapterTitle: some View {
        Text(chapter?.title ?? "")
            .font(.system(size: 22, weight: .bold, design: .serif))
            .foregroundStyle(inkColor)
            .padding(.bottom, 6)
    }

    private var bodyFont: Font {
        .system(size: settings.fontSize, design: .serif)
    }

    /// 段落切分契约：与引擎段评 paragraphIndex 对齐（按 \n 切、trim、去空段）。
    private var paragraphs: [String] {
        rawText.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func bubbleCount(for paragraphIndex: Int) -> Int {
        guard showBubbles, let pc = comments.paragraph(paragraphIndex) else { return 0 }
        return pc.displayCount
    }

    private func scrollBubbleLayout(text: String, paragraphIndex: Int) -> ReaderBubbleLayout? {
        let count = bubbleCount(for: paragraphIndex)
        guard count > 0, viewport.width > 0 else { return nil }
        return ReaderPaginator.bubbleLayout(
            text: text,
            width: viewport.width - settings.horizontalMargin * 2,
            fontSize: settings.fontSize, count: count)
    }

    // MARK: 段落块与段评气泡（段末内联）

    /// 气泡跟在段落文字末尾：按末行真实宽度定位到最后一个字之后；
    /// 末行放不下时独占一行（分页已预留该行高），不遮字、不裁字。
    @ViewBuilder
    private func paragraphBlock(text: String, paragraphIndex: Int?,
                                bubbleCount: Int, layout: ReaderBubbleLayout?,
                                paged: Bool) -> some View {
        Text(text)
            .font(bodyFont).lineSpacing(settings.lineSpacing)
            .foregroundStyle(inkColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, layout?.ownLine == true ? lineHeight : 0)
            .overlay(alignment: .bottomLeading) {
                if bubbleCount > 0, let layout, let paragraphIndex {
                    bubbleView(count: bubbleCount, paragraphIndex: paragraphIndex, paged: paged)
                        .padding(.leading, layout.offsetX)
                        .padding(.bottom, layout.ownLine ? 4 : 2)
                }
            }
    }

    @ViewBuilder
    private func bubbleView(count: Int, paragraphIndex: Int, paged: Bool) -> some View {
        if paged {
            // 分页模式：视觉气泡 + frame 上报，命中判定在 handlePageGesture。
            bubblePill(count: count)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: BubbleFrameKey.self,
                            value: [paragraphIndex: geo.frame(in: .named("readerPage"))])
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("段评 \(count) 条")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openParagraph(paragraphIndex) }
        } else {
            // 滚动模式：真按钮，扩大命中区但视觉位置不变。
            Button { openParagraph(paragraphIndex) } label: {
                bubblePill(count: count)
                    .padding(8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: -8, y: 6)
            .accessibilityLabel("段评 \(count) 条")
        }
    }

    private func bubblePill(count: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: pack.iconStyle.symbol("text.bubble"))
                .font(.system(size: 10, weight: .semibold))
            Text(ReaderPaginator.bubbleLabel(count))
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(accentColor)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Capsule().fill(accentColor.opacity(0.14)))
        .overlay(Capsule().stroke(accentColor.opacity(0.35), lineWidth: 0.7))
    }

    private func openParagraph(_ paragraphIndex: Int) {
        guard let pc = comments.paragraph(paragraphIndex), pc.displayCount > 0 else { return }
        selectedParagraph = pc
    }

    // MARK: 章末卡（本章说 / 作者说 / 热评）

    @ViewBuilder
    private func endCard(kind: ReaderPageBlock.Kind) -> some View {
        switch kind {
        case .authorNotes:
            commentCard(title: "作者说", entries: shownAuthorNotes, totalCount: nil,
                        isAuthorNote: true,
                        hasMore: validAuthorNotes.count > shownAuthorNotes.count, note: nil)
        case .chapterComments:
            commentCard(title: "本章说", entries: shownChapterComments,
                        totalCount: comments.chapterCommentCount, isAuthorNote: false,
                        hasMore: validChapterComments.count > shownChapterComments.count,
                        note: chapterCommentsNote)
        case .hotComments:
            commentCard(title: "热评", entries: shownHotComments, totalCount: nil,
                        isAuthorNote: false,
                        hasMore: validHotComments.count > shownHotComments.count, note: nil)
        case .text:
            EmptyView()
        }
    }

    /// 章末卡：只有真实条目才会被调用渲染；无条目整块不出现、不留占位。
    private func commentCard(title: String, entries: [CommentEntry], totalCount: Int?,
                             isAuthorNote: Bool, hasMore: Bool, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.bold)).foregroundStyle(inkColor)
                if let totalCount {
                    Text("\(totalCount)").font(.caption.weight(.semibold)).foregroundStyle(accentColor)
                }
                Spacer()
            }
            ForEach(entries) { entry in
                commentRow(entry, isAuthorNote: isAuthorNote, contentLineLimit: 3)
            }
            if let note {
                Text(note).font(.caption2).foregroundStyle(secondaryColor)
            }
            if hasMore {
                Button { showAllChapterComments = true } label: {
                    HStack(spacing: 4) {
                        Text("查看全部").font(.caption.weight(.semibold))
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(accentColor)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: pack.cornerRadius, style: .continuous)
                .fill(accentColor.opacity(0.06)))
        .overlay(
            RoundedRectangle(cornerRadius: pack.cornerRadius, style: .continuous)
                .stroke(Yueli.border, lineWidth: 0.8))
    }

    private func commentRow(_ entry: CommentEntry, isAuthorNote: Bool,
                            contentLineLimit: Int?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            commentAvatar(entry)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.author.isEmpty ? "读者" : entry.author)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAuthorNote ? accentColor : inkColor)
                        .lineLimit(1)
                    if isAuthorNote {
                        Text("作者")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(accentColor))
                    }
                    if let time = entry.createdAtText, !time.isEmpty {
                        Text(time).font(.caption2).foregroundStyle(secondaryColor).lineLimit(1)
                    }
                    Spacer()
                }
                Text(entry.content)
                    .font(.system(size: 14))
                    .lineSpacing(5)
                    .foregroundStyle(inkColor)
                    .lineLimit(contentLineLimit)
                if entry.likeCount != nil || entry.replyCount != nil {
                    HStack(spacing: 14) {
                        if let like = entry.likeCount {
                            Label("\(like)", systemImage: pack.iconStyle.symbol("heart"))
                        }
                        if let reply = entry.replyCount {
                            Label("\(reply)", systemImage: pack.iconStyle.symbol("bubble.left"))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(secondaryColor)
                }
            }
        }
    }

    @ViewBuilder
    private func commentAvatar(_ entry: CommentEntry) -> some View {
        if let urlText = entry.avatarUrl, let url = URL(string: urlText) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    avatarFallback(entry)
                }
            }
            .frame(width: 26, height: 26)
            .clipShape(Circle())
        } else {
            avatarFallback(entry)
        }
    }

    private func avatarFallback(_ entry: CommentEntry) -> some View {
        Text(String(entry.author.prefix(1)).isEmpty ? "读" : String(entry.author.prefix(1)))
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(accentColor)
            .frame(width: 26, height: 26)
            .background(Circle().fill(accentColor.opacity(0.14)))
    }

    // MARK: 工具栏（透明玻璃）

    private var chrome: some View {
        VStack {
            HStack {
                Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .foregroundStyle(inkColor)
                Spacer()
                Text(chapter?.title ?? "").font(.caption).foregroundStyle(secondaryColor).lineLimit(1)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .yueliGlass(.capsule, interactive: true)
            .padding(.horizontal, 14).padding(.top, 8)
            Spacer()
            HStack(spacing: 18) {
                chromeButton("list.bullet", "目录") { showChrome = false }
                chromeButton(settings.night ? "sun.max" : "moon", "夜间") {
                    store.readerSettings.night.toggle()
                    store.readerSettings.preset = .custom
                }
                chromeButton("textformat.size", "排版") { showSettings = true }
                chromeButton("chevron.left", "上章") { Task { await goChapter(chapterIndex - 1) } }
                chromeButton("chevron.right", "下章") { Task { await goChapter(chapterIndex + 1) } }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .yueliGlass(.capsule, interactive: true)
            .padding(.bottom, 14)
        }
    }

    private func chromeButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                Text(title).font(.caption2)
            }.foregroundStyle(inkColor)
        }.buttonStyle(.plain)
    }

    // MARK: 评论面板

    /// 段评面板：只显示该段段评，不混本章说/热评。
    private func paragraphCommentsSheet(_ paragraph: ParagraphComments) -> some View {
        let entries = validEntries(paragraph.entries)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("段评").font(.headline).foregroundStyle(inkColor)
                Text("\(paragraph.displayCount)")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(accentColor)
                Spacer()
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 12)
            if entries.isEmpty {
                // 只有真实计数、书源未返回条目时如实说明，不编造评论内容。
                Text("书源未返回段评内容")
                    .font(.subheadline).foregroundStyle(secondaryColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(entries) { entry in
                            commentRow(entry, isAuthorNote: false, contentLineLimit: nil)
                        }
                        if paragraph.count > entries.count {
                            Text("共 \(paragraph.count) 条 · 已加载 \(entries.count) 条")
                                .font(.caption2).foregroundStyle(secondaryColor)
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(paperColor)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// 章末全部评论（查看全部）：作者说 / 本章说 / 热评分区，只显示有真实条目的区。
    private var allChapterCommentsSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !validAuthorNotes.isEmpty {
                    commentSection(title: "作者说", totalCount: nil,
                                   entries: validAuthorNotes, isAuthorNote: true)
                }
                if !validChapterComments.isEmpty {
                    commentSection(title: "本章说", totalCount: comments.chapterCommentCount,
                                   entries: validChapterComments, isAuthorNote: false)
                    if let note = chapterCommentsNote {
                        Text(note).font(.caption2).foregroundStyle(secondaryColor)
                    }
                }
                if !validHotComments.isEmpty {
                    commentSection(title: "热评", totalCount: nil,
                                   entries: validHotComments, isAuthorNote: false)
                }
            }
            .padding(20)
        }
        .background(paperColor)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func commentSection(title: String, totalCount: Int?,
                                entries: [CommentEntry], isAuthorNote: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text(title).font(.headline).foregroundStyle(inkColor)
                if let totalCount {
                    Text("\(totalCount)")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(accentColor)
                }
                Spacer()
            }
            ForEach(entries) { entry in
                commentRow(entry, isAuthorNote: isAuthorNote, contentLineLimit: nil)
            }
        }
    }

    // MARK: 三档阅读感设置

    private var settingsSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("阅读感").font(.headline).foregroundStyle(inkColor)
            HStack(spacing: 10) {
                ForEach([ReadingPreset.daily, .bedtime, .focus], id: \.self) { preset in
                    Button {
                        store.readerSettings.apply(preset)
                    } label: {
                        VStack(spacing: 4) {
                            Text(preset.label).font(.system(size: 15, weight: .bold))
                            Text(preset == .daily ? "17.5 · 奶油纸" : preset == .bedtime ? "18.5 · 夜间" : "16.5 · 紧凑")
                                .font(.caption2).opacity(0.8)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(settings.preset == preset ? accentColor : Color.gray.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(settings.preset == preset ? .white : inkColor)
                    }.buttonStyle(.plain)
                }
            }
            if settings.preset == .custom {
                Text("当前为自定义").font(.caption).foregroundStyle(secondaryColor)
            }
            sliderRow("字号", value: settings.fontSize, range: 14...24, step: 0.5) {
                store.readerSettings.fontSize = $0; store.readerSettings.preset = .custom
            }
            sliderRow("行距", value: settings.lineSpacing, range: 4...20, step: 1) {
                store.readerSettings.lineSpacing = $0; store.readerSettings.preset = .custom
            }
            HStack {
                Text("夜间").font(.subheadline).foregroundStyle(inkColor)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { settings.night },
                    set: { store.readerSettings.night = $0; store.readerSettings.preset = .custom }))
                    .labelsHidden().tint(accentColor)
            }
            HStack {
                Text("段评气泡").font(.subheadline).foregroundStyle(inkColor)
                Spacer()
                Toggle("", isOn: $showBubbles).labelsHidden().tint(accentColor)
            }
            HStack {
                Text("章末评论").font(.subheadline).foregroundStyle(inkColor)
                Spacer()
                Toggle("", isOn: $showChapterEnd).labelsHidden().tint(accentColor)
            }
            HStack {
                Text("翻页").font(.subheadline).foregroundStyle(inkColor)
                Spacer()
                Picker("翻页", selection: Binding(
                    get: { settings.pageMode },
                    set: { store.readerSettings.pageMode = $0 })) {
                    Text("平移").tag(0)
                    Text("无动画").tag(1)
                    Text("上下滚动").tag(2)
                }.pickerStyle(.segmented).frame(width: 220)
            }
            Text("主题：\(pack.name)（在「我的 · 主题工坊」整套切换）")
                .font(.caption).foregroundStyle(secondaryColor)
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(paperColor)
        .presentationDetents([.fraction(0.72), .large])
        .presentationDragIndicator(.visible)
    }

    private func sliderRow(_ title: String, value: Double, range: ClosedRange<Double>,
                           step: Double, onChange: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.subheadline).foregroundStyle(inkColor).frame(width: 36, alignment: .leading)
            Slider(value: Binding(get: { value }, set: onChange), in: range, step: step)
                .tint(accentColor)
            Text(String(format: "%.1f", value)).font(.caption).foregroundStyle(secondaryColor)
                .frame(width: 34)
        }
    }

    // MARK: 加载 / 分页 / 翻页

    private func loadChapter(restorePage: Bool) async {
        guard let chapter, let source = store.source(for: book) else {
            loading = false; error = "找不到这本书的书源"; return
        }
        loading = true; error = nil
        // 评论与正文并行拉取；先清掉上一章评论，避免串章显示。
        comments = .empty
        commentsChapterUrl = chapter.url
        startCommentsLoad(source: source, chapter: chapter)
        do {
            rawText = try await store.engine.content(source: source, book: book, chapter: chapter)
            if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw EngineError.failed("章节正文为空")
            }
            repaginate(keepPage: false)
            if restorePage,
               let saved = store.shelf.first(where: { $0.id == book.id })?.progress,
               saved.chapterIndex == chapterIndex {
                pageIndex = min(saved.pageIndex, max(pages.count - 1, 0))
            } else {
                pageIndex = 0
            }
            saveProgress()
        } catch {
            self.error = "正文加载失败：\(error.localizedDescription)"
        }
        loading = false
    }

    /// 评论加载：任何失败都落为空（整块不显示），不报错、不挡正文；切章后旧结果丢弃。
    private func startCommentsLoad(source: BookSource, chapter: Chapter) {
        commentsTask?.cancel()
        let book = self.book
        let engine = store.engine
        let token = chapter.url
        commentsTask = Task { @MainActor in
            let result = (try? await engine.chapterComments(
                source: source, book: book, chapter: chapter)) ?? .empty
            guard !Task.isCancelled, commentsChapterUrl == token else { return }
            comments = result
            if !rawText.isEmpty { repaginate(keepPage: true) }
        }
    }

    private func repaginate(keepPage: Bool) {
        guard viewport.width > 0, !rawText.isEmpty else { return }
        let width = viewport.width - settings.horizontalMargin * 2
        // 预留章首大标题（仅第一页）与页脚高度，宁可少一行不裁字。
        let height = viewport.height - 24 - 18 - 28
        let allParagraphs = paragraphs
        var bubbleCounts: [Int: Int] = [:]
        if showBubbles {
            for pc in comments.paragraphComments
            where allParagraphs.indices.contains(pc.paragraphIndex) && pc.displayCount > 0 {
                bubbleCounts[pc.paragraphIndex] = pc.displayCount
            }
        }
        var sections: [ReaderEndSection] = []
        if showChapterEnd {
            if !shownAuthorNotes.isEmpty {
                sections.append(ReaderEndSection(
                    kind: .authorNotes,
                    height: ReaderPaginator.commentCardHeight(
                        entries: shownAuthorNotes, width: width,
                        hasMore: validAuthorNotes.count > shownAuthorNotes.count, hasNote: false)))
            }
            if !shownChapterComments.isEmpty {
                sections.append(ReaderEndSection(
                    kind: .chapterComments,
                    height: ReaderPaginator.commentCardHeight(
                        entries: shownChapterComments, width: width,
                        hasMore: validChapterComments.count > shownChapterComments.count,
                        hasNote: chapterCommentsNote != nil)))
            }
            if !shownHotComments.isEmpty {
                sections.append(ReaderEndSection(
                    kind: .hotComments,
                    height: ReaderPaginator.commentCardHeight(
                        entries: shownHotComments, width: width,
                        hasMore: validHotComments.count > shownHotComments.count, hasNote: false)))
            }
        }
        pages = ReaderPaginator.paginate(
            paragraphs: allParagraphs,
            bubbleCounts: bubbleCounts,
            endSections: sections,
            width: width, height: height,
            settings: settings,
            firstPageExtraHeight: 44)
        if keepPage {
            pageIndex = min(pageIndex, max(pages.count - 1, 0))
        }
    }

    /// 分页手势：横滑翻页；点按先判气泡命中，再判工具栏开合，最后左右三分区翻页/呼出。
    private func handlePageGesture(_ value: DragGesture.Value, width: CGFloat) {
        let dx = value.translation.width
        let dy = value.translation.height
        if abs(dx) > 60, abs(dx) > abs(dy) {
            turnPage(dx < 0 ? 1 : -1)
            return
        }
        if abs(dy) > 60 { return }
        if let index = bubbleIndex(at: value.location) {
            openParagraph(index)
            return
        }
        if showChrome {
            withAnimation { showChrome = false }
            return
        }
        if value.location.x < width * 0.33 {
            turnPage(-1)
        } else if value.location.x > width * 0.67 {
            turnPage(1)
        } else {
            withAnimation { showChrome.toggle() }
        }
    }

    /// 气泡命中：扩大 12pt 命中区，重叠时取中心最近者。
    private func bubbleIndex(at location: CGPoint) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for (index, frame) in bubbleFrames
        where frame.insetBy(dx: -12, dy: -12).contains(location) {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            let distance = hypot(location.x - center.x, location.y - center.y)
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best?.index
    }

    private func turnPage(_ delta: Int) {
        let next = pageIndex + delta
        if next < 0 {
            Task { await goChapter(chapterIndex - 1, toLastPage: true) }
        } else if next >= pages.count {
            Task { await goChapter(chapterIndex + 1) }
        } else {
            withAnimation(settings.pageMode == 1 ? nil : .easeOut(duration: 0.22)) {
                pageIndex = next
            }
            saveProgress()
        }
    }

    private func goChapter(_ index: Int, toLastPage: Bool = false) async {
        guard chapters.indices.contains(index) else { return }
        chapterIndex = index
        await loadChapter(restorePage: false)
        if toLastPage { pageIndex = max(pages.count - 1, 0) }
        saveProgress()
    }

    private func saveProgress() {
        guard let chapter else { return }
        store.recordProgress(book: book, progress: ReadingProgress(
            chapterIndex: chapterIndex,
            chapterTitle: chapter.title,
            pageIndex: pageIndex,
            totalChapters: chapters.count,
            lastReadAt: Date()))
    }
}

// MARK: - 分页块

struct ReaderBubbleLayout {
    /// 气泡左缘相对段落块左缘的偏移（末行文字宽度 + 间距；独占一行时为 0）。
    var offsetX: CGFloat
    var ownLine: Bool
    var pillWidth: CGFloat
}

struct ReaderPageBlock: Identifiable {
    enum Kind {
        case text, authorNotes, chapterComments, hotComments
    }
    var id: String
    var kind: Kind
    var paragraphIndex: Int?
    var text: String = ""
    /// 段落尾块才带气泡（跨页拆分时只有含段末的那块有）。
    var bubbleCount: Int = 0
    var bubbleLayout: ReaderBubbleLayout?
}

typealias ReaderPage = [ReaderPageBlock]

struct ReaderEndSection {
    var kind: ReaderPageBlock.Kind
    var height: CGFloat
}

/// 气泡 frame 上报（分页模式命中判定用）。
struct BubbleFrameKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 高度分页：用真实字体测每段高度，长段按剩余高度拆分，拆分点避开代理对。
/// 段末气泡与章末卡都预留高度：气泡末行放不下就预留一整行，章末卡放不下就整卡移到下一页。
enum ReaderPaginator {
    static func paginate(paragraphs: [String], bubbleCounts: [Int: Int],
                         endSections: [ReaderEndSection],
                         width: CGFloat, height: CGFloat,
                         settings: ReaderSettings, firstPageExtraHeight: CGFloat) -> [ReaderPage] {
        let font = serifFont(size: settings.fontSize)
        let lineHeight = font.lineHeight + settings.lineSpacing
        var pages: [ReaderPage] = []
        var current: ReaderPage = []
        var used: CGFloat = firstPageExtraHeight
        var chunkOrdinal = 0

        func flush() {
            if !current.isEmpty {
                pages.append(current)
            } else if used > 0, pages.isEmpty {
                // 第一页被章首标题占满、首段放不下：留标题页，不让正文挤到标题下裁字。
                pages.append([])
            }
            current = []
            used = 0
        }
        func textHeight(_ text: String) -> CGFloat {
            let rect = (text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font], context: nil)
            // boundingRect 按字体行高算，补上行距差
            let lines = max(1, Int(ceil(rect.height / font.lineHeight)))
            return CGFloat(lines) * lineHeight
        }
        func appendText(_ text: String, paragraphIndex: Int, bubbleCount: Int,
                        layout: ReaderBubbleLayout?) {
            chunkOrdinal += 1
            current.append(ReaderPageBlock(
                id: "t-\(paragraphIndex)-\(chunkOrdinal)", kind: .text,
                paragraphIndex: paragraphIndex, text: text,
                bubbleCount: bubbleCount, bubbleLayout: layout))
        }

        for (index, paragraph) in paragraphs.enumerated() {
            var rest = paragraph
            while !rest.isEmpty {
                let spacing = current.isEmpty ? 0 : settings.paragraphSpacing
                let remaining = height - used - spacing
                let count = bubbleCounts[index] ?? 0
                let layout = count > 0
                    ? bubbleLayout(text: rest, width: width, fontSize: settings.fontSize, count: count)
                    : nil
                // 气泡独占一行时预留整行高；内联在末行时不占额外高度。
                let reserve: CGFloat = layout?.ownLine == true ? lineHeight : 0
                let full = textHeight(rest) + reserve
                if full <= remaining {
                    appendText(rest, paragraphIndex: index, bubbleCount: count, layout: layout)
                    used += spacing + full
                    rest = ""
                } else {
                    // 剩余高度至少放两行才拆，否则整段推到下一页
                    let fitLines = Int(remaining / lineHeight)
                    if fitLines < 2 {
                        if current.isEmpty, used == 0 {
                            // 整页都放不下两行（极端字号）：整段放行，避免死循环。
                            appendText(rest, paragraphIndex: index, bubbleCount: count, layout: layout)
                            used = height
                            rest = ""
                        } else {
                            flush()
                        }
                        continue
                    }
                    var split = splitIndex(rest, width: width, font: font, maxLines: fitLines)
                    if split >= rest.count {
                        // 正文放得下、气泡预留行放不下：少拆一行，把段末与气泡留到下一页。
                        split = splitIndex(rest, width: width, font: font, maxLines: max(fitLines - 1, 1))
                    }
                    guard split > 0, split < rest.count else {
                        if current.isEmpty, used == 0 {
                            appendText(rest, paragraphIndex: index, bubbleCount: count, layout: layout)
                            used = height
                            rest = ""
                        } else {
                            flush()
                        }
                        continue
                    }
                    let head = String(rest.prefix(split))
                    appendText(head, paragraphIndex: index, bubbleCount: 0, layout: nil)
                    used += spacing + textHeight(head)
                    rest = String(rest.dropFirst(split))
                    flush()
                }
            }
        }

        // 章末卡：整卡流式排布，放不下移到下一页，不拆卡、不裁字。
        for section in endSections {
            let spacing = current.isEmpty ? 0 : settings.paragraphSpacing
            if section.height + spacing > height - used, !current.isEmpty {
                flush()
            }
            let blockSpacing = current.isEmpty ? 0 : settings.paragraphSpacing
            current.append(ReaderPageBlock(id: "end-\(section.kind)", kind: section.kind,
                                           paragraphIndex: nil))
            used += blockSpacing + section.height
        }
        flush()
        return pages.isEmpty ? [[]] : pages
    }

    // MARK: 气泡布局

    static func bubbleLabel(_ count: Int) -> String {
        count >= 10_000 ? String(format: "%.1f万", Double(count) / 10_000) : "\(count)"
    }

    /// 气泡胶囊估宽（图标 + 计数 + 内边距），略放宽防遮字。
    static func bubblePillWidth(count: Int) -> CGFloat {
        33 + CGFloat(bubbleLabel(count).count) * 7
    }

    /// 气泡定位：末行真实宽度之后；放不下则独占一行（调用方预留行高）。
    static func bubbleLayout(text: String, width: CGFloat, fontSize: Double,
                             count: Int) -> ReaderBubbleLayout {
        let pill = bubblePillWidth(count: count)
        let last = lastLineWidth(text, width: width, font: serifFont(size: fontSize))
        if last + 6 + pill <= width {
            return ReaderBubbleLayout(offsetX: last + 6, ownLine: false, pillWidth: pill)
        }
        return ReaderBubbleLayout(offsetX: 0, ownLine: true, pillWidth: pill)
    }

    /// CoreText 测末行宽度（CJK 全角字宽稳定，与渲染行宽基本一致）。
    private static func lastLineWidth(_ text: String, width: CGFloat, font: UIFont) -> CGFloat {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let lines = CTFrameGetLines(frame)
        let count = CFArrayGetCount(lines)
        guard count > 0, let raw = CFArrayGetValueAtIndex(lines, count - 1) else { return 0 }
        let lastLine = unsafeBitCast(raw, to: CTLine.self)
        return CGFloat(CTLineGetTypographicBounds(lastLine, nil, nil, nil))
    }

    // MARK: 章末卡测高

    /// 章末卡估高（与 commentCard 渲染参数对应并留安全余量，宁可整卡提前换页不裁字）。
    static func commentCardHeight(entries: [CommentEntry], width: CGFloat,
                                  hasMore: Bool, hasNote: Bool) -> CGFloat {
        let contentWidth = max(width - 28 - 26 - 10, 80) // 卡内边距 + 头像 + 间距
        let font = UIFont.systemFont(ofSize: 14)
        var total: CGFloat = 28 + 22 // 上下内边距 + 标题行
        for (i, entry) in entries.enumerated() {
            if i > 0 { total += 10 }
            let rect = (entry.content as NSString).boundingRect(
                with: CGSize(width: contentWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font], context: nil)
            let lines = min(max(1, Int(ceil(rect.height / font.lineHeight))), 3)
            var entryHeight: CGFloat = 16 + 3 + CGFloat(lines) * 22 // 作者行 + 间距 + 内容（行高含行距）
            if entry.likeCount != nil || entry.replyCount != nil {
                entryHeight += 3 + 15
            }
            total += max(entryHeight, 26)
        }
        if hasNote { total += 10 + 15 }
        if hasMore { total += 10 + 20 }
        return total + 14 // 安全余量
    }

    private static func serifFont(size: Double) -> UIFont {
        if let songti = UIFont(name: "Songti SC", size: size) { return songti }
        let descriptor = UIFont.systemFont(ofSize: size).fontDescriptor
            .withDesign(.serif) ?? UIFont.systemFont(ofSize: size).fontDescriptor
        return UIFont(descriptor: descriptor, size: size)
    }

    /// 二分找能放进 maxLines 行的最大前缀长度（按 Character 切，不切代理对）。
    private static func splitIndex(_ text: String, width: CGFloat, font: UIFont, maxLines: Int) -> Int {
        var lo = 1, hi = text.count, best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let prefix = String(text.prefix(mid))
            let rect = (prefix as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font], context: nil)
            let lines = Int(ceil(rect.height / font.lineHeight))
            if lines <= maxLines {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }
}
