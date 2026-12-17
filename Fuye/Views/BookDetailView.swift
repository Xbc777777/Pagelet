import SwiftUI

/// 详情：信息补全（封面不被空值冲掉）、目录卡首章/最新/展开、加入藏书、开始/继续阅读。
struct BookDetailView: View {
    @EnvironmentObject var store: AppStore
    var book: Book
    @State private var detail: Book?
    @State private var chapters: [Chapter] = []
    @State private var expanded = false
    @State private var loading = true
    @State private var error: String?
    @State private var readerChapter: Chapter?
    @State private var showSwitchSource = false
    @State private var loginSource: BookSource?
    @State private var switchedBook: Book?

    private var shown: Book { detail ?? book }
    private var progress: ReadingProgress? {
        store.shelf.first { $0.id == book.id }?.progress
    }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    BookCell(book: shown).frame(width: 104)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(shown.title).font(.system(size: 20, weight: .bold, design: .serif))
                        Text(shown.author).foregroundStyle(Yueli.secondary)
                        if let kind = shown.kind, !kind.isEmpty {
                            Text(kind).font(.subheadline).foregroundStyle(Yueli.secondary)
                        }
                        if let latest = shown.latestChapter, !latest.isEmpty {
                            Text("最新：\(latest)").font(.subheadline).foregroundStyle(Yueli.secondary)
                        }
                        if let p = progress {
                            Text("读至第 \(p.chapterIndex + 1) 章").font(.subheadline).foregroundStyle(Yueli.accent)
                        }
                    }
                    Spacer()
                }
                HStack(spacing: 12) {
                    Button {
                        if chapters.isEmpty { return }
                        let index = min(progress?.chapterIndex ?? 0, chapters.count - 1)
                        readerChapter = chapters[index]
                    } label: {
                        Text(progress == nil
                             ? (shown.mediaType == .video ? "开始播放" : "开始阅读")
                             : (shown.mediaType == .video ? "继续播放" : "继续阅读"))
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .systemGlassButton(prominent: true)
                    .disabled(chapters.isEmpty)
                    Button {
                        store.toggleShelf(shown)
                    } label: {
                        Label(store.isOnShelf(shown) ? "已在藏书" : "加入藏书",
                              systemImage: store.isOnShelf(shown) ? "checkmark" : "bookmark")
                            .padding(.vertical, 6)
                    }
                    .systemGlassButton()
                }
                HStack(spacing: 10) {
                    Button {
                        showSwitchSource = true
                    } label: {
                        Label("换源", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .systemGlassButton()
                    if let source = store.source(for: shown), source.needsLogin {
                        Button {
                            loginSource = source
                        } label: {
                            Label("书源登录", systemImage: "person.crop.circle.badge.checkmark")
                        }
                        .systemGlassButton()
                    }
                    if let source = store.source(for: shown) {
                        Text(source.bookSourceName)
                            .font(.caption).foregroundStyle(Yueli.secondary).lineLimit(1)
                    }
                    Spacer()
                }
                if let error {
                    GlassCard { Text(error).font(.subheadline).foregroundStyle(Yueli.secondary).padding(16) }
                }
                if !shown.intro.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("简介").font(.headline)
                        GlassCard {
                            Text(shown.intro).font(.subheadline)
                                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                tocCard
            }.padding(18).padding(.bottom, 40)
        }
        .background(DawnBackground())
        .navigationTitle("书籍详情")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: Binding(get: { readerChapter != nil }, set: { if !$0 { readerChapter = nil } })) {
            if let chapter = readerChapter {
                switch shown.mediaType {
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

    private var tocCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("目录", systemImage: "list.bullet").font(.headline)
                    Spacer()
                    Button {
                        withAnimation { expanded.toggle() }
                    } label: {
                        Text(chapters.isEmpty ? (loading ? "加载中…" : "无目录")
                             : "共 \(chapters.count) 章 \(expanded ? "⌄" : "›")")
                            .foregroundStyle(Yueli.accent).font(.subheadline.weight(.semibold))
                    }.buttonStyle(.plain).disabled(chapters.count <= 2)
                }
                if expanded {
                    ForEach(chapters) { chapter in
                        Button { readerChapter = chapter } label: {
                            HStack {
                                Text(chapter.title).font(.subheadline).lineLimit(1)
                                    .foregroundStyle(Yueli.ink)
                                Spacer()
                            }.padding(.vertical, 4)
                        }.buttonStyle(.plain)
                        Divider()
                    }
                    Button("收起目录") { withAnimation { expanded = false } }
                        .font(.subheadline).foregroundStyle(Yueli.accent)
                } else {
                    if let first = chapters.first {
                        tocRow(tag: "首章", chapter: first, highlighted: false)
                    }
                    if let last = chapters.last, chapters.count > 1 {
                        Divider()
                        tocRow(tag: "最新", chapter: last, highlighted: true)
                    }
                }
                if let updateTime = shown.updateTime, !updateTime.isEmpty {
                    Text("更新于 \(updateTime)").font(.caption).foregroundStyle(Yueli.secondary)
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func tocRow(tag: String, chapter: Chapter, highlighted: Bool) -> some View {
        Button { readerChapter = chapter } label: {
            HStack(spacing: 10) {
                Text(tag).font(.caption2.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(highlighted ? Yueli.accent.opacity(0.16) : Color.gray.opacity(0.14),
                                in: Capsule())
                    .foregroundStyle(highlighted ? Yueli.accent : Yueli.secondary)
                Text(chapter.title).font(.subheadline).lineLimit(1).foregroundStyle(Yueli.ink)
                Spacer()
            }
        }.buttonStyle(.plain)
    }

    private func load() async {
        guard let source = store.source(for: book) else {
            loading = false
            error = "找不到这本书的书源"
            return
        }
        // 详情与目录并行；详情封面为空时保留列表封面，不冲掉。
        async let infoTask = try? store.engine.bookInfo(source: source, book: book)
        async let tocTask = try? store.engine.toc(source: source, book: book)
        if var info = await infoTask {
            if (info.coverUrl ?? "").isEmpty { info.coverUrl = book.coverUrl }
            if info.intro.isEmpty { info.intro = book.intro }
            detail = info
        }
        if let toc = await tocTask {
            chapters = toc.enumerated().map { i, c in
                var c = c; c.index = i; return c
            }
        }
        loading = false
        if chapters.isEmpty {
            error = "目录加载失败，可能是书源需要登录或规则已失效"
        }
    }
}
