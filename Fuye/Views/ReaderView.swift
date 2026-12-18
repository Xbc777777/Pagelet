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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var systemScheme
    @ObservedObject private var themeStore = ThemePackStore.shared
    var book: Book
    var chapters: [Chapter]
    var startIndex: Int

    @State private var chapterIndex: Int = 0
    @State private var pageIndex: Int = 0
    /// 翻页方向（1 下一页 / -1 上一页），过渡动画按方向镜像。
    @State private var turnDirection: Int = 1
    /// 仿真卷曲状态：跟手进度 / 手指纵向位置 / 是否进行中。
    @State private var curlActive = false
    @State private var curlAnimating = false
    @State private var curlDirection = 1
    @State private var curlProgress: CGFloat = 0
    @State private var curlTouchY: CGFloat = 0.5
    /// 长按选字「替换净化」输入框。
    @State private var showPurifyAlert = false
    @State private var purifyFind = ""
    @State private var purifyReplace = ""
    @State private var pages: [ReaderPage] = []
    @State private var rawText = ""
    @State private var loading = true
    @State private var error: String?
    @State private var showChrome = false
    @State private var showSettings = false
    @State private var showTOC = false
    @State private var showBookmarks = false
    @State private var showBookPanel = false
    @State private var showSwitchSource = false
    @State private var loginSource: BookSource?
    @State private var settingsInitialSection: ReaderPanelSection?
    @State private var toastText: String?
    /// 换源/刷新目录后以新书/新目录为准（入参为初始值）。
    @State private var liveBook: Book?
    @State private var liveChapters: [Chapter]?
    @State private var showThemeWorkshop = false
    @State private var bookmarks: [ReaderBookmark] = []
    @State private var viewport: CGSize = .zero
    /// 显示段落缓存：分页时后台算好，滚动渲染不再每帧重切/重净化整章。
    @State private var displayParagraphs: [String] = []
    /// 加载/分页代号：迟到的旧结果不覆盖新章、不把界面拖住。
    @State private var loadGeneration = 0
    @State private var paginateGeneration = 0
    @State private var paginateTask: Task<([String], [ReaderPage]), Never>?

    // 评论状态：与正文并行加载，失败/为空都不影响阅读。
    @State private var comments: ChapterComments = .empty
    @State private var commentsChapterUrl: String?
    @State private var commentsTask: Task<Void, Never>?
    @State private var selectedParagraph: ParagraphComments?
    @State private var loadingParagraphIndex: Int?
    /// 点按去重：正文文本视图转发的点按与 SwiftUI 手势可能同报一次。
    @State private var lastTapAt: Date?
    @State private var lastTapLocation: CGPoint?
    /// 正文区在窗口中的原点（文本视图点按坐标换算用）。
    @State private var pageGlobalOrigin: CGPoint = .zero
    @State private var showAllChapterComments = false
    @State private var bubbleBox = BubbleFrameBox()
    @State private var sizeDebounceTask: Task<Void, Never>?
    @State private var lastPaginateSignature: Int?
    @AppStorage("fuye.showParagraphComments") private var showBubbles = true
    @AppStorage("fuye.showChapterEndComments") private var showChapterEnd = true

    private var currentBook: Book { liveBook ?? book }
    private var allChapters: [Chapter] { liveChapters ?? chapters }
    private var settings: ReaderSettings { store.readerSettings }
    private var pack: ThemePack { themeStore.current }
    private var chapter: Chapter? {
        allChapters.indices.contains(chapterIndex) ? allChapters[chapterIndex] : nil
    }
    /// 纸面：跟随系统时按系统外观选浅/深色板，否则按夜间开关；色板下标各自记忆。
    private var effectiveDark: Bool {
        settings.followSystem ? systemScheme == .dark : settings.night
    }
    private var paperEntry: (paper: Color, ink: Color, name: String) {
        ReaderPaperPalette.entry(dark: effectiveDark,
                                 index: effectiveDark ? settings.darkPaper : settings.lightPaper)
    }
    private var paperColor: Color { paperEntry.paper }
    private var inkColor: Color { paperEntry.ink }
    private var secondaryColor: Color { paperEntry.ink.opacity(0.55) }
    private var accentColor: Color { paperEntry.ink }
    private var lineHeight: CGFloat { CGFloat(settings.fontSize) + CGFloat(settings.lineSpacing) }

    var body: some View { content.hidesTabBar().background(DisableInteractivePop()) }
    private var content: some View {
        GeometryReader { geo in
            ZStack {
                ReaderPaperBackground(
                    paper: paperColor, ink: inkColor, dark: effectiveDark,
                    peach: !effectiveDark && settings.lightPaper == 0)
                content(size: geo.size)
                if loading || error != nil {
                    VStack {
                        HStack {
                            ReaderBackButton(inkColor: inkColor) { dismiss() }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                }
                                if showBookPanel {
                    Color.black.opacity(0.18).ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showBookPanel = false
                            }
                        }
                }
                if showSettings {
                    Color.black.opacity(0.12).ignoresSafeArea()
                        .onTapGesture { closeSettings() }
                }
                if showChrome && !loading && error == nil { chrome }
                if showBookPanel {
                    VStack {
                        HStack {
                            Spacer()
                            bookPanel
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 66)
                    .transition(.opacity.combined(
                        with: .scale(scale: 0.96, anchor: .topTrailing)))
                }
                if showSettings {
                    VStack {
                        Spacer()
                        ReaderSettingsPanel(
                            showBubbles: $showBubbles,
                            showChapterEnd: $showChapterEnd,
                            chapterTitle: chapter?.title ?? currentBook.title,
                            chapterText: rawText,
                            bookId: currentBook.id,
                            bookTitle: currentBook.title,
                            initialSection: settingsInitialSection,
                            onClose: { closeSettings() },
                            onThemeWorkshop: { showThemeWorkshop = true })
                        .environmentObject(store)
                        .padding(.horizontal, 10).padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                if let toastText {
                    VStack {
                        Spacer()
                        ReaderToastV18(text: toastText)
                            .padding(.bottom, 118)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                viewport = geo.size
                chapterIndex = min(max(startIndex, 0), max(allChapters.count - 1, 0))
                let bookId = currentBook.id
                Task.detached(priority: .utility) {
                    // 字体注册/书签读盘同步 IO 可能堵主线程数秒，入口不许卡。
                    ReaderFontStore.registerAll()
                    let marks = ReaderBookmarkStore.list(bookId: bookId)
                    await MainActor.run { bookmarks = marks }
                }
                UIDevice.current.isBatteryMonitoringEnabled = true
                UIApplication.shared.isIdleTimerDisabled = settings.keepAwake
                ReaderWatchdog.shared.start(bookTitle: currentBook.title)
                Task { await loadChapter(restorePage: true) }
            }
            .onDisappear {
                ReaderWatchdog.shared.stop()
                sizeDebounceTask?.cancel()
                loadGeneration += 1
                commentsTask?.cancel()
                paginateTask?.cancel()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: settings.keepAwake) { awake in
                UIApplication.shared.isIdleTimerDisabled = awake
            }
            .onChange(of: geo.size) { size in
                // 尺寸抖动熔断：<2pt 忽略，其余 200ms 防抖合并；
                // 导航/TabBar 隐藏分步改高曾连发整章重分页自激卡死。
                guard abs(size.width - viewport.width) > 2
                    || abs(size.height - viewport.height) > 2 else { return }
                viewport = size
                sizeDebounceTask?.cancel()
                sizeDebounceTask = Task {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard !Task.isCancelled else { return }
                    await repaginate(keepPage: true)
                }
            }
            .onChange(of: settings) { _ in Task { await repaginate(keepPage: true) } }
            .onChange(of: showBubbles) { _ in Task { await repaginate(keepPage: true) } }
            .onChange(of: showChapterEnd) { _ in Task { await repaginate(keepPage: true) } }
        }
        .preferredColorScheme(settings.followSystem ? nil : (effectiveDark ? .dark : .light))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .environment(\.readerTextActions, textActions)
        .alert("替换净化", isPresented: $showPurifyAlert) {
            TextField("查找", text: $purifyFind)
            TextField("替换为（留空即删除）", text: $purifyReplace)
            Button("取消", role: .cancel) {}
            Button("添加规则") { addPurifyRule() }
        } message: {
            Text("显示前把正文中的查找词替换掉，原文数据不动。")
        }
        .sheet(isPresented: $showTOC) { tocSheet.glassSheet() }
        .sheet(isPresented: $showBookmarks) { bookmarksSheet.glassSheet() }
        .sheet(isPresented: $showSwitchSource) {
            SwitchSourceView(book: currentBook) { picked in
                Task { await switchSource(to: picked) }
            }
            .environmentObject(store)
            .glassSheet()
        }
        .sheet(item: $loginSource) { source in
            SourceLoginView(source: source).environmentObject(store).glassSheet()
        }
        .sheet(isPresented: $showThemeWorkshop) {
            NavigationStack { ThemeWorkshopView() }.glassSheet()
        }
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
        } else if settings.pageMode == 2 || rawText.contains("[[fuye-image:") {
            scrollContent
        } else {
            pagedContent(size: size)
        }
    }

    /// 上下滚动：段落 + 段末气泡（真按钮）+ 章末卡。
    private var scrollContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: settings.paragraphSpacing) {
                chapterTitle
                ForEach(displayParagraphs.indices, id: \.self) { i in
                    if displayParagraphs[i].hasPrefix("　　[[fuye-image:")
                        || displayParagraphs[i].hasPrefix("[[fuye-image:") {
                        ReaderInlineImage(source: Self.imageSource(displayParagraphs[i]))
                    } else {
                    paragraphBlock(text: displayParagraphs[i], paragraphIndex: i,
                                   bubbleCount: bubbleCount(for: i),
                                   layout: scrollBubbleLayout(text: displayParagraphs[i], paragraphIndex: i),
                                   paged: false)
                    }
                }
                if showChapterEnd {
                    if !shownAuthorNotes.isEmpty { endCard(kind: .authorNotes) }
                    if !shownChapterComments.isEmpty {
                        endCard(kind: .chapterComments)
                    }
                    if !shownHotComments.isEmpty { endCard(kind: .hotComments) }
                }
            }
            .padding(.horizontal, settings.horizontalMargin)
            .padding(.top, ReaderV18.topInset + settings.topMargin)
            .padding(.bottom, ReaderV18.bottomInset + settings.bottomMargin + 24)
        }
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { pageGlobalOrigin = geo.frame(in: .global).origin }
                .onChange(of: geo.frame(in: .global).origin) { origin in
                    pageGlobalOrigin = origin
                }
        })
        .gesture(SpatialTapGesture()
            .onEnded { value in handleScrollTap(at: value.location) })
    }

    /// 分页：结构化块（段落块/章末卡块）；点左右翻页、点中间呼出工具栏、点气泡开段评。
    /// 气泡不是按钮而是内联视觉元素，靠其实际 frame 做命中判定，避免与翻页手势互相吞噬。
    /// 单页渲染（仿真卷曲时正面/下层/背面复用同一页视图）。
    @ViewBuilder
    private func pageView(index: Int) -> some View {
        VStack(alignment: .leading, spacing: settings.paragraphSpacing) {
            if settings.showHeader { headerRow }
            if index == 0 && settings.showChapterTitle { chapterTitle }
            if pages.indices.contains(index) {
                ForEach(pages[index]) { block in
                    blockView(block)
                }
            }
            Spacer()
            footerRow
        }
        .padding(.horizontal, settings.horizontalMargin)
        .padding(.top, ReaderV18.topInset + settings.topMargin)
        .padding(.bottom, ReaderV18.bottomInset + settings.bottomMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func pagedContent(size: CGSize) -> some View {
        ZStack {
            if settings.pageMode == 4 && curlActive {
                // 仿真：跟手卷曲。下一页当前页卷起露下一页；
                // 上一页上一页展开盖回当前页。跨章时下层/正面为纸面。
                ReaderCurlView(
                    direction: curlDirection,
                    progress: curlProgress,
                    touchYRatio: curlTouchY,
                    paper: paperColor
                ) {
                    pageView(index: curlDirection > 0
                             ? pageIndex : pageIndex - 1)
                } under: {
                    pageView(index: curlDirection > 0
                             ? pageIndex + 1 : pageIndex)
                }
            } else {
                pageView(index: pageIndex)
                    .id("\(chapterIndex)-\(pageIndex)")
                    .transition(pageTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { pageGlobalOrigin = geo.frame(in: .global).origin }
                .onChange(of: geo.frame(in: .global).origin) { origin in
                    pageGlobalOrigin = origin
                }
        })
        .coordinateSpace(name: "readerPage")
        .onPreferenceChange(BubbleFrameKey.self) { bubbleBox.frames = $0 }
        .gesture(SpatialTapGesture(coordinateSpace: .named("readerPage"))
            .onEnded { value in handleTap(at: value.location, width: size.width) })
        .simultaneousGesture(
            DragGesture(minimumDistance: settings.pageMode == 4 ? 8 : 24,
                        coordinateSpace: .named("readerPage"))
                .onChanged { value in
                    hideChrome()
                    if settings.pageMode == 4 {
                        handleCurlDrag(value, size: size)
                    }
                }
                .onEnded { value in
                    if settings.pageMode == 4 {
                        endCurlDrag(value, size: size)
                        return
                    }
                    let dx = value.translation.width
                    let predicted = value.predictedEndTranslation.width
                    if abs(dx) > 32, abs(dx) > abs(value.translation.height) {
                        turnPage(dx < 0 ? 1 : -1)
                    } else if abs(predicted) > 90,
                              abs(predicted) > abs(value.predictedEndTranslation.height) {
                        turnPage(predicted < 0 ? 1 : -1)
                    }
                })
    }

    // MARK: 仿真卷曲手势

    private func handleCurlDrag(_ value: DragGesture.Value, size: CGSize) {
        guard !curlAnimating, size.width > 0 else { return }
        let dx = value.translation.width
        if !curlActive {
            guard abs(dx) > 10,
                  abs(dx) > abs(value.translation.height) else { return }
            curlDirection = dx < 0 ? 1 : -1
            turnDirection = curlDirection
            curlActive = true
        }
        let travelled = curlDirection > 0 ? -dx : dx
        curlProgress = min(max(travelled / size.width, 0), 1)
        curlTouchY = min(max(value.location.y / max(size.height, 1), 0), 1)
    }

    private func endCurlDrag(_ value: DragGesture.Value, size: CGSize) {
        guard curlActive, !curlAnimating else { return }
        let predicted = curlDirection > 0
            ? -value.predictedEndTranslation.width
            : value.predictedEndTranslation.width
        let predictedProgress = predicted / max(size.width, 1)
        let commit = curlProgress > 0.25 || predictedProgress > 0.45
        settleCurl(commit: commit)
    }

    /// 卷曲收尾：动画到翻完/弹回，再真正切页（跨章走切章加载）。
    private func settleCurl(commit: Bool) {
        curlAnimating = true
        let target: CGFloat = commit ? 1 : 0
        let distance = abs(target - curlProgress)
        let duration = 0.18 + 0.42 * Double(distance)
        withAnimation(.easeInOut(duration: duration)) {
            curlProgress = target
        }
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(duration * 1_000_000_000))
            finalizeCurl(commit: commit)
        }
    }

    private func finalizeCurl(commit: Bool) {
        let direction = curlDirection
        curlActive = false
        curlAnimating = false
        curlProgress = 0
        guard commit else { return }
        let next = pageIndex + direction
        if next < 0 {
            Task { await goChapter(chapterIndex - 1, toLastPage: true) }
        } else if next >= pages.count {
            Task { await goChapter(chapterIndex + 1) }
        } else {
            pageIndex = next
            saveProgress()
        }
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
        ReaderChapterHeader(
            chapterTitle: chapter?.title ?? "",
            bookTitle: currentBook.title,
            chapterIndex: chapterIndex,
            inkColor: inkColor, secondaryColor: secondaryColor,
            titleSize: settings.titleSize,
            centered: settings.titleAlignment == 1)
    }

    private var headerRow: some View {
        HStack {
            Text("\(currentBook.title) · \(chapter?.title ?? "")")
                .font(.caption).foregroundStyle(secondaryColor).lineLimit(1)
            Spacer()
            Text(progressPercentText).font(.caption).foregroundStyle(secondaryColor)
        }
    }

    private var footerRow: some View {
        HStack(spacing: 12) {
            if settings.footerPage {
                Text("\(pageIndex + 1) / \(max(pages.count, 1))")
            }
            if settings.footerProgress {
                Text(progressPercentText)
            }
            Spacer()
            if settings.footerTime {
                Text(Date().formatted(date: .omitted, time: .shortened))
            }
            if settings.footerBattery && UIDevice.current.batteryLevel >= 0 {
                Text("\(Int(UIDevice.current.batteryLevel * 100))%")
            }
        }
        .font(.caption2).foregroundStyle(secondaryColor)
    }

    private var progressPercentText: String {
        guard !allChapters.isEmpty else { return "" }
        let chapterPart = Double(chapterIndex) / Double(allChapters.count)
        let pagePart = pages.isEmpty ? 0
            : Double(pageIndex + 1) / Double(max(pages.count, 1)) / Double(allChapters.count)
        return "\(Int(((chapterPart + pagePart) * 100).rounded()))%"
    }

    private var pageTransition: AnyTransition {
        ReaderPageTurn.transition(mode: settings.pageMode,
                                  direction: turnDirection,
                                  paper: paperColor, ink: inkColor)
    }

    /// 段落切分契约：与引擎段评 paragraphIndex 对齐（按 \n 切、trim、去空段）。
    /// 纯函数：分页时在后台线程跑，整章再大也不堵主线程。
    nonisolated private static func splitParagraphs(
        _ raw: String, settings: ReaderSettings, bookId: String? = nil) -> [String] {
        raw.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { ReaderTextStyling.displayParagraph($0, settings: settings, bookId: bookId) }
    }

    private static func imageSource(_ paragraph: String) -> String {
        let trimmed = paragraph.trimmingCharacters(in: .whitespaces)
        guard let start = trimmed.range(of: "[[fuye-image:"),
              let end = trimmed.range(of: "]]", range: start.upperBound..<trimmed.endIndex)
        else { return "" }
        return String(trimmed[start.upperBound..<end.lowerBound])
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
        ReaderParagraphText(text: text, settings: settings, inkColor: inkColor)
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
        let scale: CGFloat = settings.bubbleSize == 0 ? 0.85 : settings.bubbleSize == 2 ? 1.2 : 1.0
        return Group {
            switch settings.bubbleStyle {
            case 1: // 圆点
                Circle().fill(secondaryColor)
                    .frame(width: 8 * scale, height: 8 * scale)
            case 2: // 纯数字
                Text(ReaderPaginator.bubbleLabel(count))
                    .font(.system(size: 11 * scale, weight: .semibold).monospacedDigit())
                    .foregroundStyle(secondaryColor)
            default: // 胶囊（v18：白底橙字橙描边）
                Text(ReaderPaginator.bubbleLabel(count))
                    .font(.system(size: 11 * scale, weight: .bold).monospacedDigit())
                    .foregroundStyle(ReaderV18.accent)
                    .padding(.horizontal, 8 * scale).padding(.vertical, 3 * scale)
                    .background(Capsule().fill(Color.white.opacity(0.72)))
                    .overlay(Capsule().stroke(ReaderV18.accent.opacity(0.45), lineWidth: 0.8))
            }
        }
    }

    private func openParagraph(_ paragraphIndex: Int) {
        guard let pc = comments.paragraph(paragraphIndex), pc.displayCount > 0,
              loadingParagraphIndex == nil else { return }
        if !validEntries(pc.entries).isEmpty {
            selectedParagraph = pc
            return
        }
        guard let chapter, let source = store.source(for: currentBook) else { return }
        loadingParagraphIndex = paragraphIndex
        let book = currentBook
        let engine = store.engine
        Task { @MainActor in
            let loaded = (try? await Task.detached(priority: .userInitiated) {
                try await engine.paragraphComments(
                    source: source, book: book, chapter: chapter, paragraph: pc)
            }.value) ?? pc
            loadingParagraphIndex = nil
            // 加载到真实条目才开面板；加载不到整块不显示、不留占位。
            guard commentsChapterUrl == chapter.url,
                  !validEntries(loaded.entries).isEmpty else { return }
            if let index = comments.paragraphComments.firstIndex(
                where: { $0.paragraphIndex == paragraphIndex }) {
                comments.paragraphComments[index] = loaded
            }
            selectedParagraph = loaded
        }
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
                        note: nil)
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

    // MARK: v18 铬层（屏1）与头像二级面板（屏2）

    private var isBookmarked: Bool {
        bookmarks.contains { $0.chapterIndex == chapterIndex && $0.pageIndex == pageIndex }
    }

    private var chrome: some View {
        ReaderChromeV18(
            book: currentBook, inkColor: inkColor, secondaryColor: secondaryColor,
            effectiveDark: effectiveDark, avatarHighlighted: showBookPanel,
            onDismiss: { dismiss() },
            onAvatar: {
                withAnimation(.easeOut(duration: 0.22)) { showBookPanel.toggle() }
            },
            onTOC: { showTOC = true },
            onSettings: {
                settingsInitialSection = nil
                withAnimation(.easeOut(duration: 0.25)) { showSettings = true }
            },
            onSetDark: { dark in
                var updated = store.readerSettings
                updated.followSystem = false
                updated.night = dark
                store.readerSettings = updated
                store.readerSettings.preset = .custom
            },
            onPrevChapter: { Task { await goChapter(chapterIndex - 1) } },
            onNextChapter: { Task { await goChapter(chapterIndex + 1) } })
    }


    private func closeSettings() {
        withAnimation(.easeOut(duration: 0.22)) { showSettings = false }
        settingsInitialSection = nil
    }

    private var bookPanel: some View {
        let source = store.source(for: currentBook)
        return ReaderBookPanelV18(
            book: currentBook,
            configText: source.map {
                "\($0.bookSourceName) · \($0.enabled ? "已启用" : "已停用")"
            } ?? "暂无可用书源",
            progressText: "\(pageIndex + 1) / \(max(pages.count, 1)) 页",
            actions: bookActions(source: source),
            inkColor: inkColor, secondaryColor: secondaryColor)
    }

    /// 八宫格全部接真实功能：刷新本章 / 刷新目录 / 清缓存刷新 / 登录 /
    /// 换源（流式搜全部启用源）/ 替换净化 / 书签列表 / 浏览器打开。
    private func bookActions(source: BookSource?) -> [ReaderBookAction] {
        let browserUrl = [chapter?.url ?? "", currentBook.bookUrl]
            .first { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        return [
            ReaderBookAction(id: "refresh", label: "刷新", icon: "arrow.clockwise") {
                showBookPanel = false
                Task { await loadChapter(restorePage: false,
                                         restorePageIndex: pageIndex) }
            },
            ReaderBookAction(id: "refreshTOC", label: "刷新目录",
                             icon: "list.bullet.indent") {
                showBookPanel = false
                Task { await refreshTOC() }
            },
            ReaderBookAction(id: "clearCache", label: "清缓存刷新", icon: "trash") {
                showBookPanel = false
                Task { await clearCacheAndRefresh() }
            },
            ReaderBookAction(id: "login", label: "登录", icon: "person",
                             enabled: source?.needsLogin == true) {
                showBookPanel = false
                loginSource = source
            },
            ReaderBookAction(id: "switch", label: "换源",
                             icon: "arrow.left.arrow.right") {
                showBookPanel = false
                showSwitchSource = true
            },
            ReaderBookAction(id: "purify", label: "替换净化", textIcon: "A→B") {
                showBookPanel = false
                settingsInitialSection = .purify
                withAnimation(.easeOut(duration: 0.25)) { showSettings = true }
            },
            ReaderBookAction(id: "bookmarks", label: "书签列表", icon: "bookmark") {
                showBookPanel = false
                showBookmarks = true
            },
            ReaderBookAction(id: "browser", label: "浏览器打开", icon: "globe",
                             enabled: browserUrl != nil) {
                showBookPanel = false
                if let browserUrl, let url = URL(string: browserUrl) {
                    openURL(url)
                }
            },
        ]
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            withAnimation { if toastText == text { toastText = nil } }
        }
    }

    /// 刷新目录：真拉书源目录替换当前目录，失败如实报，不动正在读的正文。
    private func refreshTOC() async {
        guard let source = store.source(for: currentBook) else {
            showToast("找不到这本书的书源")
            return
        }
        do {
            let engine = store.engine
            let book = currentBook
            let toc = try await Task.detached(priority: .userInitiated) {
                try await engine.toc(source: source, book: book)
            }.value
            guard !toc.isEmpty else {
                showToast("刷新目录失败：书源返回空目录")
                return
            }
            liveChapters = toc.enumerated().map { i, c in
                var c = c; c.index = i; return c
            }
            chapterIndex = min(chapterIndex, toc.count - 1)
            showToast("目录已刷新，共 \(toc.count) 章")
        } catch {
            showToast("刷新目录失败：\(AppStore.classify(error))")
        }
    }

    /// 清缓存刷新：清该书目录/详情缓存与网络缓存后重拉目录 + 本章正文。
    private func clearCacheAndRefresh() async {
        guard let source = store.source(for: currentBook) else {
            showToast("找不到这本书的书源")
            return
        }
        SwiftSuiteEngineAdapter.shared.clearBookCache(source: source, book: currentBook)
        await refreshTOC()
        await loadChapter(restorePage: false, restorePageIndex: pageIndex)
    }

    /// 换源落点：拉新源目录后原地切书切章（保持章序），失败留在原源如实报。
    private func switchSource(to picked: Book) async {
        guard let source = store.source(for: picked) else {
            showToast("换源失败：找不到目标书源")
            return
        }
        do {
            let engine = store.engine
            let toc = try await Task.detached(priority: .userInitiated) {
                try await engine.toc(source: source, book: picked)
            }.value
            guard !toc.isEmpty else {
                showToast("换源失败：该源目录为空")
                return
            }
            liveBook = picked
            liveChapters = toc.enumerated().map { i, c in
                var c = c; c.index = i; return c
            }
            chapterIndex = min(chapterIndex, toc.count - 1)
            bookmarks = ReaderBookmarkStore.list(bookId: picked.id)
            lastPaginateSignature = nil
            await loadChapter(restorePage: false)
            showToast("已换到「\(source.bookSourceName)」")
        } catch {
            showToast("换源失败：\(AppStore.classify(error))")
        }
    }


    // MARK: 长按选字菜单动作（书签/高亮/替换净化，真实落盘）

    private var textActions: ReaderTextActions {
        ReaderTextActions(
            bookId: currentBook.id,
            onBookmark: { _ in
                if isBookmarked {
                    showToast("本页已有书签")
                } else {
                    toggleBookmark()
                    showToast("已加书签")
                }
            },
            onHighlight: { selected in
                let keyword = String(selected.prefix(40))
                if store.readerSettings.highlightRules.contains(where: { $0.keyword == keyword }) {
                    showToast("已有这条高亮规则")
                } else {
                    store.readerSettings.highlightRules.append(
                        HighlightRule(keyword: keyword))
                    showToast("已高亮「\(keyword)」")
                }
            },
            onPurifyRequest: { selected in
                purifyFind = String(selected.prefix(60))
                purifyReplace = ""
                showPurifyAlert = true
            },
            onToast: { showToast($0) },
            onTap: { windowLocation in
                let location = CGPoint(
                    x: windowLocation.x - pageGlobalOrigin.x,
                    y: windowLocation.y - pageGlobalOrigin.y)
                if settings.pageMode == 2 || rawText.contains("[[fuye-image:") {
                    handleScrollTap(at: location)
                } else {
                    handleTap(at: location, width: viewport.width)
                }
            })
    }

    private func addPurifyRule() {
        let find = purifyFind.trimmingCharacters(in: .whitespaces)
        guard !find.isEmpty else { return }
        store.readerSettings.replaceRules.append(
            PurifyRule(find: find, replace: purifyReplace))
        showToast(purifyReplace.isEmpty
                  ? "已净化删除「\(find)」"
                  : "已替换「\(find)」→「\(purifyReplace)」")
    }

    private func toggleBookmark() {
        if isBookmarked {
            bookmarks.removeAll { $0.chapterIndex == chapterIndex && $0.pageIndex == pageIndex }
        } else {
            bookmarks.append(ReaderBookmark(chapterIndex: chapterIndex,
                                            chapterTitle: chapter?.title ?? "",
                                            pageIndex: pageIndex))
        }
        ReaderBookmarkStore.save(bookmarks, bookId: currentBook.id)
    }

    // MARK: 目录 / 书签 / 更多

    private var tocSheet: some View {
        ReaderTOCSheet(
            titles: allChapters.map(\.title), currentIndex: chapterIndex,
            inkColor: inkColor, secondaryColor: secondaryColor,
            bookmarks: $bookmarks, bookmarkBookId: currentBook.id,
            onPickBookmark: { mark in
                showTOC = false
                Task {
                    if mark.chapterIndex != chapterIndex {
                        await goChapter(mark.chapterIndex)
                    }
                    pageIndex = min(mark.pageIndex, max(pages.count - 1, 0))
                    saveProgress()
                }
            }) { i in
            showTOC = false
            if i != chapterIndex { Task { await goChapter(i) } }
        }
    }

    private var bookmarksSheet: some View {
        ReaderBookmarksSheet(
            bookId: currentBook.id, bookmarks: $bookmarks,
            isCurrentBookmarked: isBookmarked,
            onToggleCurrent: { toggleBookmark() }) { mark in
            showBookmarks = false
            Task {
                if mark.chapterIndex != chapterIndex {
                    await goChapter(mark.chapterIndex)
                }
                pageIndex = min(mark.pageIndex, max(pages.count - 1, 0))
                saveProgress()
            }
        }
    }

    // MARK: 评论面板

    /// 段评面板：只显示该段真实条目，不混本章说/热评；
    /// 条目加载不到时面板根本不开（见 openParagraph），无占位。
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
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(entries) { entry in
                        commentRow(entry, isAuthorNote: false, contentLineLimit: nil)
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 24)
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

    // MARK: 加载 / 分页 / 翻页

    private func loadChapter(restorePage: Bool, restorePageIndex: Int? = nil) async {
        guard let chapter, let source = store.source(for: currentBook) else {
            loading = false; error = "找不到这本书的书源"; return
        }
        loadGeneration += 1
        let generation = loadGeneration
        loading = true; error = nil
        // 先清掉上一章评论，避免串章显示。评论在正文回来后再拉：
        // 并行拉会与正文抢同一书源会话、重复拉同一章，拖慢正文。
        comments = .empty
        commentsChapterUrl = chapter.url
        do {
            // 正文拉取 45 秒真超时：书源 WebView/JS 卡住时界面能报错退出，
            // 不无限转圈困住用户（超时后迟到结果按代号丢弃）。
            let engine = store.engine
            let book = currentBook
            let text = try await Self.withHardTimeout(seconds: 45) {
                // 脱离 MainActor：引擎同步段（规则解码/解析）绝不占主线程。
                try await Task.detached(priority: .userInitiated) {
                    try await engine.content(source: source, book: book, chapter: chapter)
                }.value
            }
            guard generation == loadGeneration else { return }
            ReaderWatchdog.shared.checkpoint("contentLoaded chars=\(text.count)")
            startCommentsLoad(source: source, chapter: chapter)
            // 预取上一/下一章正文，翻章秒开（失败静默）。
            for neighbor in [chapterIndex - 1, chapterIndex + 1]
            where allChapters.indices.contains(neighbor) {
                store.engine.prefetchContent(
                    source: source, book: book, chapter: allChapters[neighbor])
            }
            rawText = text
            if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw EngineError.failed("章节正文为空")
            }
            await repaginate(keepPage: false)
            ReaderWatchdog.shared.checkpoint("paginated pages=\(pages.count)")
            guard generation == loadGeneration else { return }
            if let restorePageIndex {
                pageIndex = min(restorePageIndex, max(pages.count - 1, 0))
            } else if restorePage,
               let saved = store.progress(for: currentBook),
               saved.chapterIndex == chapterIndex {
                pageIndex = min(saved.pageIndex, max(pages.count - 1, 0))
            } else {
                pageIndex = 0
            }
            saveProgress()
        } catch {
            guard generation == loadGeneration else { return }
            if !(error is CancellationError) {
                self.error = "正文加载失败：\(error.localizedDescription)"
            }
        }
        if generation == loadGeneration { loading = false }
    }

    /// 硬超时：continuation 只恢复一次，超时即抛错返回；
    /// 不用任务组（组会等忽略取消的 JS/WebView 任务结束，超时等于没超时）。
    nonisolated private static func withHardTimeout<T>(
        seconds: Double,
        operation: @escaping () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resume(_ result: Result<T, Error>) {
                lock.lock()
                if resumed { lock.unlock(); return }
                resumed = true
                lock.unlock()
                continuation.resume(with: result)
            }
            let work = Task {
                do { resume(.success(try await operation())) }
                catch { resume(.failure(error)) }
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: UInt64(seconds * 1_000_000_000))
                work.cancel()
                resume(.failure(EngineError.failed(
                    "正文加载超时（\(Int(seconds)) 秒），书源可能卡住了，可重试或换源")))
            }
        }
    }

    /// 评论加载：任何失败都落为空（整块不显示），不报错、不挡正文；切章后旧结果丢弃。
    private func startCommentsLoad(source: BookSource, chapter: Chapter) {
        commentsTask?.cancel()
        let book = currentBook
        let engine = store.engine
        let token = chapter.url
        commentsTask = Task { @MainActor in
            let result = (try? await Task.detached(priority: .utility) {
                try await engine.chapterComments(
                    source: source, book: book, chapter: chapter)
            }.value) ?? .empty
            guard !Task.isCancelled, commentsChapterUrl == token else { return }
            comments = result
            if !rawText.isEmpty, showBubbles || showChapterEnd { await repaginate(keepPage: true) }
        }
    }

    /// 分页在后台算（切段/净化/测高整章），主线程只收结果：
    /// 大章/整本一章也不卡界面；代号防旧结果覆盖。
    private func repaginate(keepPage: Bool) async {
        guard viewport.width > 0, !rawText.isEmpty else { return }
        paginateGeneration += 1
        let generation = paginateGeneration
        let width = viewport.width - settings.horizontalMargin * 2
        // 预留章首大标题（仅第一页）与页脚高度，宁可少一行不裁字。
        let height = viewport.height - ReaderV18.topInset - ReaderV18.bottomInset - settings.topMargin - settings.bottomMargin - 28
        let raw = rawText
        let settingsSnapshot = settings
        var bubbleCounts: [Int: Int] = [:]
        if showBubbles {
            for pc in comments.paragraphComments
            where pc.paragraphIndex >= 0 && pc.displayCount > 0 {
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
                        hasNote: false)))
            }
            if !shownHotComments.isEmpty {
                sections.append(ReaderEndSection(
                    kind: .hotComments,
                    height: ReaderPaginator.commentCardHeight(
                        entries: shownHotComments, width: width,
                        hasMore: validHotComments.count > shownHotComments.count, hasNote: false)))
            }
        }
        let counts = bubbleCounts
        let endSections = sections
        var hasher = Hasher()
        hasher.combine(raw.count); hasher.combine(raw.hashValue)
        hasher.combine(settingsSnapshot); hasher.combine(width); hasher.combine(height)
        hasher.combine(counts); hasher.combine(endSections.count)
        hasher.combine(showBubbles); hasher.combine(showChapterEnd)
        hasher.combine(validChapterComments.count); hasher.combine(validAuthorNotes.count)
        hasher.combine(validHotComments.count)
        hasher.combine(validChapterComments.first?.content)
        hasher.combine(validAuthorNotes.first?.content)
        let signature = hasher.finalize()
        if signature == lastPaginateSignature, !pages.isEmpty { return }
        lastPaginateSignature = signature
        // 合并连发重分页（设置/尺寸/气泡连变）：取消上一轮后台测高，
        // 不让多轮整章分页同时抢 CPU 把界面拖卡。
        paginateTask?.cancel()
        let task = Task.detached(priority: .userInitiated) {
            let paras = Self.splitParagraphs(raw, settings: settingsSnapshot, bookId: currentBook.id)
            let validCounts = counts.filter { paras.indices.contains($0.key) }
            let paged = ReaderPaginator.paginate(
                paragraphs: paras,
                bubbleCounts: validCounts,
                endSections: endSections,
                width: width, height: height,
                settings: settingsSnapshot,
                firstPageExtraHeight: settingsSnapshot.showChapterTitle
                    ? ReaderV18.chapterHeaderExtra : 0,
                shouldCancel: { Task.isCancelled })
            return (paras, paged)
        }
        paginateTask = task
        let result = await task.value
        guard generation == paginateGeneration, !task.isCancelled else { return }
        if displayParagraphs != result.0 { displayParagraphs = result.0 }
        let samePages = pages.count == result.1.count && zip(pages, result.1).allSatisfy {
            $0.count == $1.count && zip($0, $1).allSatisfy { $0.id == $1.id && $0.text == $1.text }
        }
        if !samePages { pages = result.1 }
        if keepPage {
            pageIndex = min(pageIndex, max(pages.count - 1, 0))
        }
    }

    /// 点按与九宫格联动（每次点按读最新 tapZones，改了立即生效）：
    /// 设为「菜单」的区域呼出/收回按钮；点无按钮处逐级收回
    /// （先收面板、再收按钮、最后全隐），收回那一下不执行区域动作。
    /// 同一次点按可能被文本视图与 SwiftUI 手势各报一次，去重防连跳。
    private func isDuplicateTap(at location: CGPoint) -> Bool {
        let now = Date()
        defer {
            lastTapAt = now
            lastTapLocation = location
        }
        guard let lastTapAt, let lastTapLocation,
              now.timeIntervalSince(lastTapAt) < 0.35,
              hypot(location.x - lastTapLocation.x,
                    location.y - lastTapLocation.y) < 24
        else { return false }
        return true
    }

    /// 滚动模式点按：九宫格「菜单」区呼出/收回按钮，逐级收回。
    private func handleScrollTap(at location: CGPoint) {
        guard !isDuplicateTap(at: location) else { return }
        if showBookPanel {
            withAnimation(.easeOut(duration: 0.2)) { showBookPanel = false }
            return
        }
        if showSettings {
            closeSettings()
            return
        }
        let col = min(2, max(0, Int(location.x / max(viewport.width, 1) * 3)))
        let row = min(2, max(0, Int(location.y / max(viewport.height, 1) * 3)))
        let zones = store.readerSettings.tapZones
        let zone = row * 3 + col
        let action = zones.indices.contains(zone) ? zones[zone] : 3
        withAnimation(.easeOut(duration: 0.22)) {
            if action == 3 {
                showChrome.toggle()
            } else {
                showChrome = false
            }
        }
    }

    private func handleTap(at location: CGPoint, width: CGFloat) {
        guard !isDuplicateTap(at: location) else { return }
        // 逐级收回第一级：面板。
        if showBookPanel {
            withAnimation(.easeOut(duration: 0.2)) { showBookPanel = false }
            return
        }
        if showSettings {
            closeSettings()
            return
        }
        let col = min(2, max(0, Int(location.x / max(width, 1) * 3)))
        let row = min(2, max(0, Int(location.y / max(viewport.height, 1) * 3)))
        let zone = row * 3 + col
        let zones = store.readerSettings.tapZones
        let action = zones.indices.contains(zone) ? zones[zone] : 3
        // 逐级收回第二级：按钮显示时点非菜单区，先只收按钮。
        if showChrome && action != 3 {
            hideChrome()
            return
        }
        if let index = bubbleIndex(at: location) {
            openParagraph(index)
            return
        }
        switch action {
        case 3: withAnimation(.easeOut(duration: 0.22)) { showChrome.toggle() }
        case 1: turnPage(-1)
        case 2: turnPage(1)
        case 4: showTOC = true
        case 5:
            settingsInitialSection = nil
            withAnimation(.easeOut(duration: 0.25)) { showSettings = true }
        case 6: toggleBookmark()
        default: break
        }
    }

    /// 气泡命中：扩大 12pt 命中区，重叠时取中心最近者。
    private func bubbleIndex(at location: CGPoint) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for (index, frame) in bubbleBox.frames
        where frame.insetBy(dx: -12, dy: -12).contains(location) {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            let distance = hypot(location.x - center.x, location.y - center.y)
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best?.index
    }

    /// 阅读按钮不常驻：点中间显示，点正文/翻页自动隐藏。
    private func hideChrome() {
        if showChrome {
            withAnimation(.easeOut(duration: 0.22)) { showChrome = false }
        }
    }

    private func turnPage(_ delta: Int) {
        hideChrome()
        turnDirection = delta >= 0 ? 1 : -1
        if settings.pageMode == 4 {
            guard !curlActive, !curlAnimating else { return }
            curlDirection = turnDirection
            curlTouchY = 0.72
            curlProgress = 0
            curlActive = true
            settleCurl(commit: true)
            return
        }
        let next = pageIndex + delta
        if next < 0 {
            Task { await goChapter(chapterIndex - 1, toLastPage: true) }
        } else if next >= pages.count {
            Task { await goChapter(chapterIndex + 1) }
        } else {
            withAnimation(ReaderPageTurn.animation(mode: settings.pageMode)) {
                pageIndex = next
            }
            saveProgress()
        }
    }

    private func goChapter(_ index: Int, toLastPage: Bool = false) async {
        guard allChapters.indices.contains(index) else { return }
        chapterIndex = index
        await loadChapter(restorePage: false)
        if toLastPage { pageIndex = max(pages.count - 1, 0) }
        saveProgress()
    }

    private func saveProgress() {
        guard let chapter else { return }
        store.recordProgress(book: currentBook, progress: ReadingProgress(
            chapterIndex: chapterIndex,
            chapterTitle: chapter.title,
            pageIndex: pageIndex,
            totalChapters: allChapters.count,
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

/// 气泡 frame 非观察存储：进 @State 会与 layout 互相点火自激。
final class BubbleFrameBox { var frames: [Int: CGRect] = [:] }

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
                         settings: ReaderSettings, firstPageExtraHeight: CGFloat,
                         shouldCancel: () -> Bool = { false }) -> [ReaderPage] {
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
            if shouldCancel() { return pages.isEmpty ? [[]] : pages }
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
                // 超大段（整本一章/无换行）先按字数估：明显放不下就
                // 直接走拆分，不对剩余全文反复 boundingRect（平方级卡死）。
                let fitLinesCap = max(Int(remaining / max(lineHeight, 1)), 0)
                let charCap = fitLinesCap
                    * max(Int(width / max(CGFloat(settings.fontSize) * 0.3, 1)), 1)
                    + 64
                let full = rest.count > charCap
                    ? remaining + 1
                    : textHeight(rest) + reserve
                if full <= remaining {
                    appendText(rest, paragraphIndex: index, bubbleCount: count, layout: layout)
                    used += spacing + full
                    rest = ""
                } else {
                    // 剩余高度放得下一行就拆一行填满页底，不整段推走留空白
                    let fitLines = Int(remaining / lineHeight)
                    if fitLines < 1 {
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
        // 二分上界封顶到一页字数量级：超大段不拿全文前缀反复测高。
        let charCap = maxLines
            * max(Int(width / max(font.pointSize * 0.3, 1)), 1) + 64
        var lo = 1, hi = min(text.count, charCap), best = 0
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

// MARK: - 两端对齐文本（UILabel 承载，SwiftUI Text 无两端对齐）

struct JustifiedText: UIViewRepresentable {
    var text: AttributedString
    var font: UIFont
    var color: UIColor
    var lineSpacing: Double

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.required, for: .vertical)
        return label
    }
    func updateUIView(_ label: UILabel, context: Context) {
        // 相等守卫：无条件回写 attributedText 会失效 intrinsic size，
        // 在高频失效下整页 layout 饱和主线程。
        let incoming = NSAttributedString(text)
        if let current = label.attributedText,
           current.string == incoming.string,
           current.attribute(.font, at: 0, effectiveRange: nil) as? UIFont == font {
            return
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .justified
        style.lineSpacing = lineSpacing
        let mutable = NSMutableAttributedString(attributedString: NSAttributedString(text))
        let full = NSRange(location: 0, length: mutable.length)
        mutable.addAttribute(.font, value: font, range: full)
        mutable.addAttribute(.foregroundColor, value: color, range: full)
        mutable.addAttribute(.paragraphStyle, value: style, range: full)
        label.attributedText = mutable
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }
}
