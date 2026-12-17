import SwiftUI
import AVKit

/// 在线漫画阅读：正文规则抽出的图片地址逐页加载（带书源 Referer 防盗链），
/// 抽不到如实提示，不拿封面冒充漫画页。
struct OnlineComicView: View {
    @EnvironmentObject var store: AppStore
    var book: Book
    var chapters: [Chapter]
    var startIndex: Int

    @State private var chapterIndex: Int = 0
    @State private var pageUrls: [URL] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if loading {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("加载漫画页…").foregroundStyle(.white.opacity(0.8))
                }
            } else if let error {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 30)).foregroundStyle(.white.opacity(0.7))
                    Text(error)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("重试") { Task { await load() } }
                        .systemGlassButton(prominent: true)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(pageUrls.enumerated()), id: \.offset) { _, url in
                            OnlineComicPage(url: url, referer: book.sourceUrl)
                        }
                        chapterFooter
                    }
                }
            }
        }
        .navigationTitle(chapters.indices.contains(chapterIndex)
                         ? chapters[chapterIndex].title : book.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            chapterIndex = min(max(startIndex, 0), max(chapters.count - 1, 0))
            await load()
        }
    }

    private var chapterFooter: some View {
        HStack(spacing: 14) {
            Button("上一话") { step(-1) }
                .systemGlassButton()
                .disabled(chapterIndex <= 0)
            Button("下一话") { step(1) }
                .systemGlassButton(prominent: true)
                .disabled(chapterIndex >= chapters.count - 1)
        }
        .padding(.vertical, 28)
    }

    private func step(_ delta: Int) {
        let next = chapterIndex + delta
        guard chapters.indices.contains(next) else { return }
        chapterIndex = next
        Task { await load() }
    }

    private func load() async {
        guard chapters.indices.contains(chapterIndex),
              let source = store.source(for: book) else {
            loading = false
            error = "找不到这本书的书源"
            return
        }
        loading = true
        error = nil
        do {
            let content = try await store.engine.content(
                source: source, book: book, chapter: chapters[chapterIndex])
            pageUrls = Self.extractImageUrls(content, base: chapters[chapterIndex].url)
            if pageUrls.isEmpty {
                error = "这一话没抽到图片页，可能是书源需要登录或规则已失效。"
            } else {
                store.recordProgress(
                    book: book,
                    progress: ReadingProgress(
                        chapterIndex: chapterIndex,
                        chapterTitle: chapters[chapterIndex].title,
                        pageIndex: 0,
                        totalChapters: chapters.count,
                        lastReadAt: Date()))
            }
        } catch {
            self.error = "加载失败：\(AppStore.classify(error))"
        }
        loading = false
    }

    /// 从正文内容抽图片地址：<img src> 与裸图片链接都认，相对地址按章节页补全。
    static func extractImageUrls(_ content: String, base: String) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        let patterns = [
            #"(?:src|data-src|data-original)\s*=\s*["']([^"']+)["']"#,
            #"https?://[^\s"'<>]+\.(?:jpg|jpeg|png|webp|gif)(?:\?[^\s"'<>]*)?"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern,
                                                       options: [.caseInsensitive]) else { continue }
            let range = NSRange(content.startIndex..., in: content)
            for match in regex.matches(in: content, range: range) {
                let group = match.numberOfRanges > 1 ? 1 : 0
                guard let r = Range(match.range(at: group), in: content) else { continue }
                var raw = String(content[r])
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .trimmingCharacters(in: .whitespaces)
                if raw.hasPrefix("//") { raw = "https:" + raw }
                let resolved = URL(string: raw, relativeTo: URL(string: base))?.absoluteURL
                guard let resolved, resolved.scheme?.hasPrefix("http") == true,
                      !seen.contains(resolved.absoluteString) else { continue }
                seen.insert(resolved.absoluteString)
                urls.append(resolved)
            }
            if !urls.isEmpty { break }
        }
        return urls
    }
}

private struct OnlineComicPage: View {
    var url: URL
    var referer: String
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if failed {
                VStack(spacing: 6) {
                    Image(systemName: "photo").foregroundStyle(.white.opacity(0.5))
                    Text("这一页加载失败").font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity).padding(.vertical, 40)
            } else {
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 60)
            }
        }
        .task(id: url) {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            if let source = URL(string: referer), let host = source.host {
                request.setValue("\(source.scheme ?? "https")://\(host)/",
                                 forHTTPHeaderField: "Referer")
            }
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await URLSession.shared.data(for: request),
               let loaded = UIImage(data: data) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

/// 在线视频播放：正文抽 m3u8/mp4 地址（含 JSON 转义），选集切换。
/// 抽不到如实提示，不假装能播。
struct OnlineVideoView: View {
    @EnvironmentObject var store: AppStore
    var book: Book
    var chapters: [Chapter]
    var startIndex: Int

    @State private var chapterIndex: Int = 0
    @State private var playUrl: URL?
    @State private var loading = true
    @State private var error: String?
    @State private var player: AVPlayer?

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Group {
                    if let player {
                        VideoPlayer(player: player)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.black.opacity(0.85))
                            if loading {
                                VStack(spacing: 10) {
                                    ProgressView().tint(.white)
                                    Text("解析播放地址…").foregroundStyle(.white.opacity(0.8))
                                }
                            } else {
                                VStack(spacing: 10) {
                                    Image(systemName: "play.slash")
                                        .font(.system(size: 28))
                                        .foregroundStyle(.white.opacity(0.7))
                                    Text(error ?? "没有可播放地址")
                                        .foregroundStyle(.white.opacity(0.85))
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 24)
                                    Button("重试") { Task { await load() } }
                                        .systemGlassButton(prominent: true)
                                }
                            }
                        }
                        .aspectRatio(16 / 9, contentMode: .fit)
                    }
                }
                Text(book.title)
                    .font(.system(size: 18, weight: .bold, design: .serif))
                    .foregroundStyle(Yueli.ink)
                if chapters.indices.contains(chapterIndex) {
                    Text(chapters[chapterIndex].title)
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                }
                Text("选集").font(.headline)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                          spacing: 10) {
                    ForEach(Array(chapters.enumerated()), id: \.element.id) { i, chapter in
                        Button {
                            chapterIndex = i
                            Task { await load() }
                        } label: {
                            Text(chapter.title.isEmpty ? "第\(i + 1)集" : chapter.title)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 9)
                                .frame(maxWidth: .infinity)
                                .yueliGlass(.rounded(12),
                                            tint: i == chapterIndex ? Yueli.accent : nil,
                                            interactive: true)
                                .foregroundStyle(i == chapterIndex ? .white : Yueli.ink)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(18).padding(.bottom, 110)
        }
        .background(DawnBackground())
        .navigationTitle("播放")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            chapterIndex = min(max(startIndex, 0), max(chapters.count - 1, 0))
            await load()
        }
        .onDisappear { player?.pause() }
    }

    private func load() async {
        guard chapters.indices.contains(chapterIndex),
              let source = store.source(for: book) else {
            loading = false
            error = "找不到这本书的书源"
            return
        }
        loading = true
        error = nil
        player?.pause()
        player = nil
        do {
            let content = try await store.engine.content(
                source: source, book: book, chapter: chapters[chapterIndex])
            playUrl = Self.extractPlayUrl(content)
            if let playUrl {
                player = AVPlayer(url: playUrl)
                player?.play()
                store.recordProgress(
                    book: book,
                    progress: ReadingProgress(
                        chapterIndex: chapterIndex,
                        chapterTitle: chapters[chapterIndex].title,
                        pageIndex: 0,
                        totalChapters: chapters.count,
                        lastReadAt: Date()))
            } else {
                error = "这一集没抽到播放地址，可能是书源需要登录或规则已失效。"
            }
        } catch {
            self.error = "解析失败：\(AppStore.classify(error))"
        }
        loading = false
    }

    /// 抽播放地址：先还原 JSON 转义（\/ 与 \u0026），再找 m3u8/mp4。
    static func extractPlayUrl(_ content: String) -> URL? {
        let unescaped = content
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "&amp;", with: "&")
        let pattern = #"https?://[^\s"'<>\\]+\.(?:m3u8|mp4)(?:\?[^\s"'<>\\]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.caseInsensitive]),
              let match = regex.firstMatch(
                  in: unescaped,
                  range: NSRange(unescaped.startIndex..., in: unescaped)),
              let range = Range(match.range, in: unescaped) else { return nil }
        return URL(string: String(unescaped[range]))
    }
}

/// 换源面板：用书名在全部启用源流式搜索，只列真正搜到这本书的源。
struct SwitchSourceView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var book: Book
    var onPick: (Book) -> Void

    @State private var matches: [AppStore.SourceMatch] = []
    @State private var searching = true
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        if searching { ProgressView() }
                        Text(searching
                             ? "正在全部启用源里找《\(book.title)》…"
                             : matches.isEmpty
                                 ? "其他启用源里没搜到这本书。"
                                 : "这些源有这本书，点选切换：")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                        Spacer()
                        if searching {
                            Button("停止") {
                                task?.cancel()
                                searching = false
                            }.font(.subheadline)
                        }
                    }
                    ForEach(matches) { match in
                        Button {
                            onPick(match.book)
                            dismiss()
                        } label: {
                            GlassCard {
                                HStack(spacing: 12) {
                                    Circle().fill(match.source.checkStatusColor)
                                        .frame(width: 9, height: 9)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(match.source.bookSourceName)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(Yueli.ink).lineLimit(1)
                                        match.source.badges
                                        if let latest = match.book.latestChapter, !latest.isEmpty {
                                            Text("最新：\(latest)")
                                                .font(.caption)
                                                .foregroundStyle(Yueli.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Yueli.secondary)
                                }
                                .padding(14)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(18).padding(.bottom, 40)
            }
            .background(DawnBackground())
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { task?.cancel(); dismiss() }
                }
            }
            .task {
                task = Task {
                    for await next in store.matchingSources(for: book) {
                        if Task.isCancelled { break }
                        matches = next
                    }
                    searching = false
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
