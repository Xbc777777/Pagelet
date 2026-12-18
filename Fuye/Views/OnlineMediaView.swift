import SwiftUI
import AVKit
import Combine

/// 在线漫画阅读：正文规则抽出的图片地址逐页加载（带书源 Referer 防盗链），
/// 抽不到如实提示，不拿封面冒充漫画页。
struct OnlineComicView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var book: Book
    var chapters: [Chapter]
    var startIndex: Int

    @State private var chapterIndex: Int = 0
    @State private var pageUrls: [URL] = []
    @State private var loading = true
    @State private var error: String?
    @State private var showMore = false
    @State private var showTOC = false

    private var islandInk: Color { Color(red: 0.969, green: 0.945, blue: 0.898) }
    private var islandSecondary: Color { Color.white.opacity(0.62) }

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
                    }
                    .padding(.top, 76).padding(.bottom, 128)
                }
            }
            islands
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showTOC) { tocSheet.glassSheet() }
        .sheet(isPresented: $showMore) { moreSheet.glassSheet() }
        .task {
            chapterIndex = min(max(startIndex, 0), max(chapters.count - 1, 0))
            await load()
        }
    }

    // MARK: v18 铬层（左下目录胶囊 / 右下齿轮胶囊，与本地漫画同风格）

    private var islands: some View {
        MediaReaderChromeV18(
            book: book, inkColor: islandInk, secondaryColor: islandSecondary,
            captionText: chapters.indices.contains(chapterIndex)
                ? "\(chapterIndex + 1) / \(max(chapters.count, 1)) 话 · \(chapters[chapterIndex].title)"
                : "",
            onDismiss: { dismiss() },
            onAvatar: { showMore = true },
            onTOC: { showTOC = true },
            onGear: { showMore = true })
    }

    private var tocSheet: some View {
        ReaderTOCSheet(titles: chapters.map(\.title), currentIndex: chapterIndex,
                       inkColor: Color.primary, secondaryColor: Color.secondary) { i in
            showTOC = false
            if i != chapterIndex {
                chapterIndex = i
                Task { await load() }
            }
        }
    }

    private var moreSheet: some View {
        ReaderMoreSheet(
            book: book,
            canPrevChapter: chapterIndex > 0,
            canNextChapter: chapterIndex < chapters.count - 1,
            onTOC: { showMore = false; showTOC = true },
            onBookmarks: {}, onSettings: {}, onThemeWorkshop: {},
            onPrevChapter: { step(-1) },
            onNextChapter: { step(1) },
            showsReaderActions: false,
            tocLabel: "话目录", prevLabel: "上一话", nextLabel: "下一话")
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
            if let (data, _) = try? await URLSession.sourceSites.sourceData(for: request),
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
    @State private var statusCancellable: AnyCancellable?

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
                if let error, player != nil {
                    HStack(spacing: 10) {
                        Text(error).font(.subheadline).foregroundStyle(.red)
                        Button("重试") { Task { await load() } }
                            .systemGlassButton(prominent: true)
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
        .onDisappear { player?.pause(); statusCancellable?.cancel() }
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
        statusCancellable?.cancel()
        do {
            let content = try await store.engine.content(
                source: source, book: book, chapter: chapters[chapterIndex],
                isVideoEpisode: true)
            var extracted = Self.extractPlayUrl(content, base: chapters[chapterIndex].url)
            if extracted == nil {
                // 正文只交回播放页地址（startBrowser 交接）：带书源头抓页面再抽流。
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if let pageUrl = URL(string: trimmed),
                   pageUrl.scheme?.hasPrefix("http") == true {
                    var request = URLRequest(url: pageUrl)
                    request.timeoutInterval = 20
                    let pageHeaders = await store.engine.playbackHeaders(
                        source: source, streamUrl: pageUrl,
                        referer: chapters[chapterIndex].url)
                    for (key, value) in pageHeaders {
                        request.setValue(value, forHTTPHeaderField: key)
                    }
                    if let (data, _) = try? await URLSession.sourceSites.sourceData(for: request),
                       let html = String(data: data, encoding: .utf8) {
                        extracted = Self.extractPlayUrl(html, base: trimmed)
                    }
                }
            }
            playUrl = extracted?.url
            if let extracted {
                // 带书源请求头 + cookie 建 asset：CDN 查 Referer/UA，
                // 裸 AVPlayer(url:) 会被拒黑屏。地址自带 ,{headers} 选项优先。
                var headers = await store.engine.playbackHeaders(
                    source: source, streamUrl: extracted.url,
                    referer: chapters[chapterIndex].url)
                for (key, value) in extracted.headers { headers[key] = value }
                let asset = AVURLAsset(
                    url: extracted.url,
                    options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                let item = AVPlayerItem(asset: asset)
                let newPlayer = AVPlayer(playerItem: item)
                player = newPlayer
                // 播放失败如实报错给重试，不留黑屏装能播。
                statusCancellable = item.publisher(for: \.status)
                    .receive(on: DispatchQueue.main)
                    .sink { status in
                        if status == .failed {
                            error = "播放失败：\(item.error?.localizedDescription ?? "流地址被拒或已过期")"
                        }
                    }
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                newPlayer.play()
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

    /// 抽播放地址：还原 JSON 转义（\\/、\\u0026、\\u002f），认相对/协议相对地址，
    /// 地址尾巴的 Legado 选项 `,{\"headers\":{…}}` 拆出来当请求头（不拆会把
    /// 选项粘进 URL 查不到流）；多个候选优先 m3u8、避开 preview/sample 预览片。
    static func extractPlayUrl(_ content: String, base: String = "")
        -> (url: URL, headers: [String: String])? {
        let unescaped = content
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u002f", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
        let pattern = #"(?:https?:)?//[^\s\"'<>\\\\,]+?\.(?:m3u8|mp4)(?:\?[^\s\"'<>\\\\,]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.caseInsensitive]) else { return nil }
        var candidates: [(url: URL, headers: [String: String], score: Int)] = []
        let range = NSRange(unescaped.startIndex..., in: unescaped)
        for match in regex.matches(in: unescaped, range: range) {
            guard let r = Range(match.range, in: unescaped) else { continue }
            var raw = String(unescaped[r])
            if raw.hasPrefix("//") { raw = "https:" + raw }
            guard let url = URL(string: raw), url.host != nil else { continue }
            // 地址后紧跟 ,{...} 是 Legado 请求选项，里面的 headers 要带上。
            var headers: [String: String] = [:]
            let tail = unescaped[r.upperBound...]
            if tail.hasPrefix(",{") {
                // 按括号配平找选项结尾（headers 是嵌套对象，首个 } 不是结尾）。
                var depth = 0
                var close: String.Index?
                var inString = false
                var escaped = false
                for index in tail.indices.dropFirst() {
                    let ch = tail[index]
                    if escaped { escaped = false; continue }
                    if ch == "\\" { escaped = true; continue }
                    if ch == "\"" { inString.toggle(); continue }
                    if inString { continue }
                    if ch == "{" { depth += 1 }
                    if ch == "}" {
                        depth -= 1
                        if depth == 0 { close = index; break }
                    }
                }
                if let close {
                let optionText = String(tail[tail.index(after: tail.startIndex)...close])
                if let data = optionText.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let map = object["headers"] as? [String: Any] {
                        headers = map.reduce(into: [:]) { $0[$1.key] = "\($1.value)" }
                    } else if let text = object["headers"] as? String,
                              let inner = text.data(using: .utf8),
                              let map = try? JSONSerialization.jsonObject(with: inner) as? [String: Any] {
                        headers = map.reduce(into: [:]) { $0[$1.key] = "\($1.value)" }
                    }
                }
                }
            }
            var score = url.path.lowercased().hasSuffix(".m3u8") ? 2 : 1
            let lowered = raw.lowercased()
            if lowered.contains("preview") || lowered.contains("sample")
                || lowered.contains("trailer") { score -= 2 }
            candidates.append((url, headers, score))
        }
        if let best = candidates.max(by: { $0.score < $1.score }) {
            return (best.url, best.headers)
        }
        // 相对地址兜底：/path/x.m3u8 按章节页补全。
        let relativePattern = #"/[^\s\"'<>\\\\,]+?\.(?:m3u8|mp4)(?:\?[^\s\"'<>\\\\,]*)?"#
        if let regex = try? NSRegularExpression(pattern: relativePattern,
                                                options: [.caseInsensitive]),
           let match = regex.firstMatch(in: unescaped, range: range),
           let r = Range(match.range, in: unescaped),
           let url = URL(string: String(unescaped[r]),
                         relativeTo: URL(string: base))?.absoluteURL {
            return (url, [:])
        }
        return nil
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
