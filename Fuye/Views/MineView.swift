import SwiftUI
import UIKit

/// 我的（对齐 Flutter 版 mine_screen）：本地资料（昵称/头像可编辑）、真实阅读统计、
/// 个性化（应用主题/书源管理/我的订阅/离线下载/阅读设置）、数据（清理本地数据/检测设置）。
/// Flutter 版订阅与离线下载是模拟提示，这里做成真功能：订阅追更真查目录更新，
/// 离线下载列真实本地导入文件与占用；统计只用真实活动记录与藏书进度，不编造。
struct MineView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var themeStore = ThemePackStore.shared
    @State private var showProfileEditor = false
    @State private var profileVersion = 0 // 资料保存后刷新头像/昵称

    private var pack: ThemePack { themeStore.current }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Text("我的")
                        .font(.system(size: 26, weight: .bold, design: .serif))
                        .foregroundStyle(Yueli.ink)
                    profileCard
                    statsCard
                    sectionHeader("个性化")
                    NavigationLink { ThemeWorkshopView() } label: {
                        entryCard(icon: "paintpalette",
                                  title: "应用主题",
                                  subtitle: "当前「\(pack.name)」· 图标/配色/纸纹整套替换")
                    }.buttonStyle(.plain)
                    NavigationLink { SourcesView() } label: {
                        entryCard(icon: "books.vertical",
                                  title: "书源管理",
                                  subtitle: "当前「\(store.currentSource?.bookSourceName ?? "未选择")」· 共 \(store.sources.count) 个，导入走识别页检测勾选")
                    }.buttonStyle(.plain)
                    NavigationLink { SubscriptionsView() } label: {
                        entryCard(icon: "bell.badge",
                                  title: "我的订阅",
                                  subtitle: "追更的书一键查更新，未读章节如实显示")
                    }.buttonStyle(.plain)
                    NavigationLink { OfflineDownloadsView() } label: {
                        entryCard(icon: "arrow.down.circle",
                                  title: "离线下载",
                                  subtitle: "本地导入的书与文件占用，可删除")
                    }.buttonStyle(.plain)
                    NavigationLink { ReaderSettingsPage() } label: {
                        entryCard(icon: "textformat.size",
                                  title: "阅读设置",
                                  subtitle: "当前「\(store.readerSettings.preset.label)」· 字号/纸面/排版与阅读页同步")
                    }.buttonStyle(.plain)
                    sectionHeader("数据")
                    NavigationLink { StorageCleanupView() } label: {
                        entryCard(icon: "trash",
                                  title: "清理本地数据",
                                  subtitle: "逐项勾选缓存与数据，先统计再清理")
                    }.buttonStyle(.plain)
                    NavigationLink { SourceCheckConfigView() } label: {
                        entryCard(icon: "checkmark.shield",
                                  title: "书源检测设置",
                                  subtitle: "\(store.checkConfig.enabledSteps.joined(separator: "/")) · \(store.checkConfig.concurrency) 并发 · \(Int(store.checkConfig.timeoutSeconds)) 秒超时")
                    }.buttonStyle(.plain)
                    Text(versionLabel)
                        .font(.footnote).foregroundStyle(Yueli.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 6)
                }
                .padding(18).padding(.bottom, 110)
            }
            .background(DawnBackground())
            .sheet(isPresented: $showProfileEditor) {
                ProfileEditorView { profileVersion += 1 }
                    .glassSheet()
            }
        }
    }

    private var versionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return version.isEmpty
            ? "浮页 · Swift 原生"
            : "浮页 v\(version) (build \(build)) · Swift 原生"
    }

    // MARK: 本地资料

    private var profileCard: some View {
        Button { showProfileEditor = true } label: {
            GlassCard {
                HStack(spacing: 12) {
                    ProfileAvatar(size: 52)
                        .id(profileVersion)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(LocalProfile.nickname.isEmpty
                             ? "点击设置昵称与头像" : LocalProfile.nickname)
                            .font(.headline).foregroundStyle(Yueli.ink)
                        Text(LocalProfile.nickname.isEmpty
                             ? "本地资料，仅保存在本机"
                             : "藏书 \(store.shelf.count) 本 · 书源 \(store.sources.count) 个")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(Yueli.secondary)
                }.padding(16)
            }
        }.buttonStyle(.plain)
    }

    // MARK: 真实统计（活动记录 + 藏书进度）

    private var statsCard: some View {
        let activity = ReadingActivityStore.load()
        let calendar = Calendar.current
        var weekSeconds: Double = 0
        for offset in 0..<7 {
            if let day = calendar.date(byAdding: .day, value: -offset, to: Date()) {
                weekSeconds += ReadingActivityStore.seconds(on: day, in: activity)
            }
        }
        let todayMinutes = Int(ReadingActivityStore.seconds(on: Date(), in: activity) / 60)
        let streak = ReadingActivityStore.streak(activity: activity, shelf: store.shelf)
        let finished = store.shelf.filter { entry in
            guard let p = entry.progress, p.totalChapters > 0 else { return false }
            return p.chapterIndex + 1 >= p.totalChapters
        }.count
        return GlassCard {
            HStack(spacing: 0) {
                stat(value: String(format: "%.1f小时", weekSeconds / 3600), label: "本周阅读")
                stat(value: "\(todayMinutes)分钟", label: "今日已读")
                stat(value: "\(streak)天", label: "连读")
                stat(value: "\(finished)本", label: "读完")
            }.padding(.vertical, 14)
        }
    }

    private func stat(value: String, label: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.system(size: 16, weight: .semibold)).foregroundStyle(Yueli.ink)
            Text(label).font(.caption).foregroundStyle(Yueli.secondary)
        }.frame(maxWidth: .infinity)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(Yueli.secondary)
            .padding(.top, 6)
    }

    private func entryCard(icon: String, title: String, subtitle: String) -> some View {
        GlassCard {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(Yueli.accent)
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Yueli.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).foregroundStyle(Yueli.ink)
                    Text(subtitle)
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Yueli.secondary)
            }.padding(16)
        }
    }
}

// MARK: - 本地资料（昵称/头像，仅存本机）

enum LocalProfile {
    private static let nicknameKey = "fuye.profile.nickname"
    private static let colorKey = "fuye.profile.avatarColor"
    static var nickname: String {
        get { UserDefaults.standard.string(forKey: nicknameKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: nicknameKey) }
    }
    static var avatarColorHex: String {
        get { UserDefaults.standard.string(forKey: colorKey) ?? "#2E9E7B" }
        set { UserDefaults.standard.set(newValue, forKey: colorKey) }
    }
    static var avatarFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("fuye", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("profile-avatar.jpg")
    }
    static var avatarImage: UIImage? {
        UIImage(contentsOfFile: avatarFileURL.path)
    }
}

struct ProfileAvatar: View {
    var size: CGFloat = 52
    var body: some View {
        Group {
            if let image = LocalProfile.avatarImage {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color(themeHex: LocalProfile.avatarColorHex)
                    Text(LocalProfile.nickname.isEmpty
                         ? "+" : String(LocalProfile.nickname.prefix(1)))
                        .font(.system(size: size * 0.38, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct ProfileEditorView: View {
    @Environment(\.dismiss) private var dismiss
    var onSaved: () -> Void
    @State private var nickname = LocalProfile.nickname
    @State private var colorHex = LocalProfile.avatarColorHex
    @State private var pickedImage: UIImage?
    @State private var clearAvatar = false
    @State private var showPicker = false

    private let presetColors = ["#2E9E7B", "#3E7C6B", "#D99A4E", "#B06A3B",
                                "#7A5FA0", "#4A6FA5", "#C25E6E", "#5A6B5D"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("仅保存在本机，不联网、不注册账号；书源登录请到书源管理。")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                    HStack(spacing: 14) {
                        previewAvatar
                        TextField("昵称（最多 12 字）", text: $nickname)
                            .glassField()
                            .onChange(of: nickname) { value in
                                if value.count > 12 {
                                    nickname = String(value.prefix(12))
                                }
                            }
                    }
                    HStack(spacing: 10) {
                        ForEach(presetColors, id: \.self) { hex in
                            Button {
                                colorHex = hex
                                clearAvatar = true
                                pickedImage = nil
                            } label: {
                                Circle().fill(Color(themeHex: hex))
                                    .frame(width: 30, height: 30)
                                    .overlay(Circle().stroke(
                                        colorHex == hex && pickedImage == nil && clearAvatar
                                            ? Yueli.accent : Color.clear, lineWidth: 2))
                            }.buttonStyle(.plain)
                        }
                    }
                    HStack(spacing: 10) {
                        Button("从文件选头像") { showPicker = true }
                            .systemGlassButton()
                        if LocalProfile.avatarImage != nil || pickedImage != nil {
                            Button("移除头像") {
                                clearAvatar = true
                                pickedImage = nil
                            }
                            .systemGlassButton()
                        }
                        Spacer()
                    }
                }
                .padding(18)
            }
            .background(DawnBackground())
            .navigationTitle("本地资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .sheet(isPresented: $showPicker) {
                DocumentPicker(allowsMultipleSelection: false) { urls in
                    showPicker = false
                    if let url = urls.first,
                       let data = try? Data(contentsOf: url),
                       let image = UIImage(data: data) {
                        pickedImage = image
                        clearAvatar = false
                    }
                } onCancel: { showPicker = false }
                .ignoresSafeArea()
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var previewAvatar: some View {
        Group {
            if let pickedImage {
                Image(uiImage: pickedImage).resizable().scaledToFill()
            } else if !clearAvatar, let image = LocalProfile.avatarImage {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color(themeHex: colorHex)
                    Text(nickname.trimmingCharacters(in: .whitespaces).isEmpty
                         ? "+" : String(nickname.trimmingCharacters(in: .whitespaces).prefix(1)))
                        .font(.system(size: 22, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: 60, height: 60)
        .clipShape(Circle())
    }

    private func save() {
        LocalProfile.nickname = nickname.trimmingCharacters(in: .whitespaces)
        LocalProfile.avatarColorHex = colorHex
        if let pickedImage {
            // 缩到最长边 512 再存 JPEG，避免原图几 MB 占地方。
            let maxSide: CGFloat = 512
            let scale = min(1, maxSide / max(pickedImage.size.width, pickedImage.size.height))
            let target = CGSize(width: pickedImage.size.width * scale,
                                height: pickedImage.size.height * scale)
            let renderer = UIGraphicsImageRenderer(size: target)
            let resized = renderer.image { _ in
                pickedImage.draw(in: CGRect(origin: .zero, size: target))
            }
            if let data = resized.jpegData(compressionQuality: 0.85) {
                try? data.write(to: LocalProfile.avatarFileURL, options: .atomic)
            }
        } else if clearAvatar {
            try? FileManager.default.removeItem(at: LocalProfile.avatarFileURL)
        }
        onSaved()
        dismiss()
    }
}

// MARK: - 我的订阅（追更查更新，真查目录）

struct SubscriptionsView: View {
    @EnvironmentObject var store: AppStore
    @State private var subscribed: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "fuye.subscribedBookIds") ?? [])
    @State private var checking = false
    @State private var results: [String: String] = [:]

    private var onlineEntries: [ShelfEntry] {
        store.shelf.filter { !LocalLibrary.isLocal($0.book) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text("订阅 \(subscribed.count) 本")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Yueli.ink)
                    Spacer()
                    Button(checking ? "检查中…" : "检查更新") {
                        Task { await checkUpdates() }
                    }
                    .systemGlassButton(prominent: true)
                    .disabled(checking || subscribed.isEmpty)
                }
                Text("订阅的书点「检查更新」会逐本拉真实目录，未读数 = 目录总章 − 已知总章/已读位置，没有更新就如实说没有。")
                    .font(.footnote).foregroundStyle(Yueli.secondary)
                if onlineEntries.isEmpty {
                    GlassCard {
                        Text("藏书里还没有在线书。去发现页加书后，回来点铃铛订阅追更。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(onlineEntries) { entry in
                    GlassCard {
                        HStack(spacing: 12) {
                            CoverImageView(book: entry.book).frame(width: 46)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.book.title)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Yueli.ink).lineLimit(1)
                                Text(subtitle(entry))
                                    .font(.caption).foregroundStyle(Yueli.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button {
                                toggle(entry.id)
                            } label: {
                                Image(systemName: subscribed.contains(entry.id)
                                      ? "bell.fill" : "bell")
                                    .font(.system(size: 18))
                                    .foregroundStyle(subscribed.contains(entry.id)
                                                     ? Yueli.accent : Yueli.secondary)
                            }.buttonStyle(.plain)
                        }.padding(14)
                    }
                }
            }
            .padding(18).padding(.bottom, 110)
        }
        .background(DawnBackground())
        .navigationTitle("我的订阅")
        .navigationBarTitleDisplayMode(.inline)
        .hidesTabBar()
    }

    private func subtitle(_ entry: ShelfEntry) -> String {
        if let result = results[entry.id] { return result }
        if let latest = entry.book.latestChapter, !latest.isEmpty {
            return "最新：\(latest)"
        }
        return entry.book.author.isEmpty ? "尚未检查更新" : entry.book.author
    }

    private func toggle(_ id: String) {
        if subscribed.contains(id) { subscribed.remove(id) } else { subscribed.insert(id) }
        UserDefaults.standard.set(Array(subscribed), forKey: "fuye.subscribedBookIds")
    }

    private func checkUpdates() async {
        checking = true
        defer { checking = false }
        let targets = onlineEntries.filter { subscribed.contains($0.id) }
        var shelfUpdates: [String: (latest: String?, total: Int)] = [:]
        for entry in targets {
            guard let source = store.source(for: entry.book) else {
                results[entry.id] = "找不到书源，无法检查"
                continue
            }
            do {
                let toc = try await store.engine.toc(source: source, book: entry.book)
                let knownTotal = entry.progress?.totalChapters ?? 0
                let readIndex = entry.progress?.chapterIndex ?? -1
                let unread = max(toc.count - 1 - readIndex, 0)
                if knownTotal > 0, toc.count > knownTotal {
                    results[entry.id] = "更新了 \(toc.count - knownTotal) 章 · 未读 \(unread) 章"
                } else if unread > 0 {
                    results[entry.id] = "未读 \(unread) 章 · 共 \(toc.count) 章"
                } else {
                    results[entry.id] = "已读到最新 · 共 \(toc.count) 章"
                }
                shelfUpdates[entry.id] = (toc.last?.title, toc.count)
            } catch {
                results[entry.id] = "检查失败：\(AppStore.classify(error))"
            }
        }
        // 最新章/总章数攒批写回藏书，只赋值一次。
        if !shelfUpdates.isEmpty {
            var next = store.shelf
            for i in next.indices {
                guard let update = shelfUpdates[next[i].id] else { continue }
                if let latest = update.latest { next[i].book.latestChapter = latest }
                if next[i].progress != nil {
                    next[i].progress?.totalChapters = update.total
                }
            }
            store.shelf = next
        }
    }
}

// MARK: - 离线下载（真实本地导入文件）

struct OfflineDownloadsView: View {
    @EnvironmentObject var store: AppStore
    @State private var records: [LocalBookRecord] = []
    @State private var sizes: [String: Int64] = [:]
    @State private var pendingDelete: LocalBookRecord?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text("已下载 \(records.count) 本 · 共 \(StorageFormat.bytes(sizes.values.reduce(0, +)))")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Yueli.ink)
                Text("这里是导入到应用内的本地文件（EPUB/TXT/漫画/视频），断网可读；m3u8 链接为在线流，不占本地空间。")
                    .font(.footnote).foregroundStyle(Yueli.secondary)
                if records.isEmpty {
                    GlassCard {
                        Text("还没有本地文件。到藏书页右上角菜单「导入文件」添加。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(records) { record in
                    GlassCard {
                        HStack(spacing: 12) {
                            CoverImageView(book: record.book).frame(width: 46)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.book.title)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Yueli.ink).lineLimit(1)
                                Text("\(record.format) · \(StorageFormat.bytes(sizes[record.id] ?? 0)) · \(record.originalFileName)")
                                    .font(.caption).foregroundStyle(Yueli.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                pendingDelete = record
                            } label: {
                                Image(systemName: "trash")
                            }.buttonStyle(.plain)
                        }.padding(14)
                    }
                }
            }
            .padding(18).padding(.bottom, 110)
        }
        .background(DawnBackground())
        .navigationTitle("离线下载")
        .navigationBarTitleDisplayMode(.inline)
        .hidesTabBar()
        .task { await reload() }
        .confirmationDialog(
            "删除《\(pendingDelete?.book.title ?? "")》的本地文件？",
            isPresented: Binding(get: { pendingDelete != nil },
                                 set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除文件并移出藏书", role: .destructive) {
                if let record = pendingDelete {
                    LocalLibrary.remove(record)
                    store.shelf.removeAll { $0.id == record.book.id }
                }
                pendingDelete = nil
                Task { await reload() }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("删除后不可恢复，需要重新导入原文件。")
        }
    }

    private func reload() async {
        let loaded = LocalLibrary.loadRecords()
        records = loaded
        // 目录大小后台统计，不堵界面。
        let computed = await Task.detached(priority: .utility) {
            var map: [String: Int64] = [:]
            for record in loaded {
                map[record.id] = StorageFormat.directorySize(
                    LocalLibrary.directory(for: record))
            }
            return map
        }.value
        sizes = computed
    }
}

// MARK: - 阅读设置（复用阅读页同一面板，改动即时同步）

struct ReaderSettingsPage: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var showBubbles = true
    @State private var showChapterEnd = true
    @State private var showThemeWorkshop = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("与阅读页「设置」同一套参数，改完打开任意一本书即生效。")
                    .font(.footnote).foregroundStyle(Yueli.secondary)
                ReaderSettingsPanel(
                    showBubbles: $showBubbles,
                    showChapterEnd: $showChapterEnd,
                    chapterTitle: store.continueReading?.progress?.chapterTitle ?? "阅读设置预览",
                    chapterText: "浮页把字排在纸上，行距与页边都由你决定。\n\n这一段是设置预览，字号、字体、纸面与排版的改动会立刻反映在这里，也会同步到正在读的书。",
                    showsCommentOptions: false,
                    onClose: { dismiss() },
                    onThemeWorkshop: { showThemeWorkshop = true })
            }
            .padding(18).padding(.bottom, 110)
        }
        .background(DawnBackground())
        .navigationTitle("阅读设置")
        .navigationBarTitleDisplayMode(.inline)
        .hidesTabBar()
        .navigationDestination(isPresented: $showThemeWorkshop) {
            ThemeWorkshopView()
        }
    }
}

// MARK: - 清理本地数据（对照 Flutter 版 storage_cleanup_screen 设计对齐重做）
//
// 版式与 Flutter 版一致：副标题 → 总览卡（环图 + 图例 + 释放提示）→
// 单张分组卡逐项行（彩色图标瓷砖 / 标题 / 明细 / 大小 / 圆形勾选）→
// 危险区卡（粉色底 +「危险区」徽标，勾选前先单独确认）→ 底部悬浮栏
// （已选 N 项 · 共 / 大字字节 / 清理所选）。
// 项目与默认勾选同 Flutter 版九项；大小按 Swift 侧真实文件/缓存统计，
// 无落盘的项（段评、书源网页）如实显示 0，不编造。配色走四页共用主题
// （Yueli），不自带一套底色；环图分段与图标瓷砖保留 Flutter 的分类色。

enum StorageFormat {
    /// 与 Flutter 版 formatBytes 一致：0 B / B / KB / MB / GB。
    static func bytes(_ value: Int64) -> String {
        if value <= 0 { return "0 B" }
        if value < 1024 { return "\(value) B" }
        if value < 1024 * 1024 {
            return String(format: "%.1f KB", Double(value) / 1024)
        }
        if value < 1024 * 1024 * 1024 {
            let mb = Double(value) / (1024 * 1024)
            return mb >= 100
                ? String(format: "%.0f MB", mb)
                : String(format: "%.1f MB", mb)
        }
        return String(format: "%.2f GB", Double(value) / (1024 * 1024 * 1024))
    }
    static func directorySize(_ url: URL) -> Int64 {
        directoryStat(url).bytes
    }
    /// 目录真实占用 + 文件数（不存在为 0）。
    static func directoryStat(_ url: URL) -> (bytes: Int64, count: Int) {
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return (0, 0) }
        var total: Int64 = 0
        var count = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.fileSize ?? 0)
            count += 1
        }
        return (total, count)
    }
}

struct StorageCleanupView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var themeStore = ThemePackStore.shared

    /// 与 Flutter 版 CleanupItem 一一对应（标题/默认勾选/危险标记一致）。
    enum Item: String, CaseIterable, Identifiable {
        case coverCache, chapterCache, commentCache, sourceWebCache
        case searchDiscoverCache, importedFonts, themeResources, logsTemp
        case dangerData
        var id: String { rawValue }
        var title: String {
            switch self {
            case .coverCache: return "封面图片缓存"
            case .chapterCache: return "章节正文缓存"
            case .commentCache: return "段评与评论缓存"
            case .sourceWebCache: return "书源网页缓存"
            case .searchDiscoverCache: return "搜索与发现缓存"
            case .importedFonts: return "下载的字体"
            case .themeResources: return "主题包资源"
            case .logsTemp: return "日志与临时文件"
            case .dangerData: return "阅读记录与书架数据"
            }
        }
        var icon: String {
            switch self {
            case .coverCache: return "photo"
            case .chapterCache: return "book"
            case .commentCache: return "bubble.left"
            case .sourceWebCache: return "globe"
            case .searchDiscoverCache: return "magnifyingglass"
            case .importedFonts: return "textformat"
            case .themeResources: return "paintpalette"
            case .logsTemp: return "doc.text"
            case .dangerData: return "lock"
            }
        }
        /// Flutter 版分类色（环图分段 + 图标瓷砖共用）。
        var color: Color {
            switch self {
            case .coverCache: return Color(red: 0.184, green: 0.659, blue: 0.310)
            case .chapterCache: return Color(red: 0.341, green: 0.725, blue: 0.420)
            case .commentCache: return Color(red: 0.561, green: 0.816, blue: 0.627)
            case .sourceWebCache: return Color(red: 0.890, green: 0.784, blue: 0.471)
            case .searchDiscoverCache: return Color(red: 0.498, green: 0.722, blue: 0.847)
            case .importedFonts: return Color(red: 0.910, green: 0.659, blue: 0.486)
            case .themeResources: return Color(red: 0.765, green: 0.608, blue: 0.827)
            case .logsTemp: return Color(red: 0.718, green: 0.788, blue: 0.659)
            case .dangerData: return Color(red: 0.898, green: 0.451, blue: 0.451)
            }
        }
        /// 默认只勾安全缓存；字体/主题/危险区默认不勾（同 Flutter）。
        var defaultChecked: Bool {
            switch self {
            case .coverCache, .chapterCache, .commentCache,
                 .searchDiscoverCache, .logsTemp:
                return true
            case .sourceWebCache, .importedFonts, .themeResources, .dangerData:
                return false
            }
        }
        var isDanger: Bool { self == .dangerData }
    }

    @State private var sizes: [Item: Int64] = [:]
    @State private var details: [Item: String] = [:]
    @State private var checked: Set<Item> = Set(
        Item.allCases.filter(\.defaultChecked))
    @State private var loading = true
    @State private var clearing = false
    @State private var showDangerConfirm = false
    @State private var message: String?

    private var totalBytes: Int64 { sizes.values.reduce(0, +) }
    private var checkedBytes: Int64 {
        checked.reduce(0) { $0 + (sizes[$1] ?? 0) }
    }
    private var safeCheckedBytes: Int64 {
        checked.filter { !$0.isDanger }
            .reduce(0) { $0 + (sizes[$1] ?? 0) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text("选择要清理的项目，不影响书架与阅读进度")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Yueli.secondary)
                    .frame(maxWidth: .infinity)
                if let message {
                    Text(message)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Yueli.accent)
                        .frame(maxWidth: .infinity)
                }
                if loading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在统计占用…")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    overviewCard
                    groupedCard
                    dangerCard
                }
            }
            .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 16)
        }
        .background(DawnBackground())
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .navigationTitle("清理本地数据")
        .navigationBarTitleDisplayMode(.inline)
        .hidesTabBar()
        .task { await reload() }
        .confirmationDialog(
            "确认清理阅读记录与书架数据？",
            isPresented: $showDangerConfirm, titleVisibility: .visible
        ) {
            Button("确认勾选", role: .destructive) {
                checked.insert(.dangerData)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除导入的本地书及其文件、阅读位置、书架与个人资料，清理后不可恢复。确定勾选吗？")
        }
    }

    // MARK: 总览卡（环图 + 图例 + 释放提示）

    private var overviewCard: some View {
        let sorted = Item.allCases.sorted {
            (sizes[$0] ?? 0) > (sizes[$1] ?? 0)
        }
        return GlassCard {
            VStack(spacing: 12) {
                HStack(spacing: 16) {
                    ringChart
                    VStack(spacing: 0) {
                        legendRow("可清理缓存", bytes: safeCheckedBytes,
                                  color: Item.coverCache.color)
                        ForEach(Array(sorted.prefix(3))) { item in
                            legendRow(item.title, bytes: sizes[item] ?? 0,
                                      color: item.color)
                        }
                        legendRow("其他未选项目",
                                  bytes: max(totalBytes - checkedBytes, 0),
                                  color: Color(red: 0.847, green: 0.804, blue: 0.698))
                    }
                }
                HStack(spacing: 5) {
                    Image(systemName: "leaf")
                        .font(.system(size: 13))
                        .foregroundStyle(Item.coverCache.color)
                    Text("清理后将释放 \(StorageFormat.bytes(checkedBytes)) 空间")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Yueli.secondary)
                    Spacer()
                    Text("共 \(StorageFormat.bytes(totalBytes))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Item.coverCache.color)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(
                            Item.coverCache.color.opacity(0.14)))
                }
            }
            .padding(16)
        }
    }

    private var ringChart: some View {
        ZStack {
            Canvas { context, size in
                let stroke: CGFloat = 17
                let rect = CGRect(origin: .zero, size: size)
                    .insetBy(dx: stroke / 2, dy: stroke / 2)
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .color(Yueli.border.opacity(0.55)),
                    lineWidth: stroke)
                guard totalBytes > 0 else { return }
                var start = -90.0
                for item in Item.allCases {
                    let bytes = sizes[item] ?? 0
                    guard bytes > 0 else { continue }
                    let sweep = Double(bytes) / Double(totalBytes) * 360
                    var path = Path()
                    path.addArc(
                        center: CGPoint(x: size.width / 2, y: size.height / 2),
                        radius: (size.width - stroke) / 2,
                        startAngle: .degrees(start),
                        endAngle: .degrees(start + sweep),
                        clockwise: false)
                    context.stroke(path, with: .color(item.color),
                                   lineWidth: stroke)
                    start += sweep
                }
            }
            VStack(spacing: 1) {
                Text("总占用")
                    .font(.system(size: 11)).foregroundStyle(Yueli.secondary)
                Text(StorageFormat.bytes(totalBytes))
                    .font(.system(size: 22, weight: .heavy))
                    .foregroundStyle(Yueli.ink)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text("本地缓存数据")
                    .font(.system(size: 10.5)).foregroundStyle(Yueli.secondary)
            }
            .padding(.horizontal, 14)
        }
        .frame(width: 128, height: 128)
    }

    private func legendRow(_ label: String, bytes: Int64, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
                .font(.system(size: 12.5)).foregroundStyle(Yueli.ink)
                .lineLimit(1)
            Spacer()
            Text(StorageFormat.bytes(bytes))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Yueli.ink)
        }
        .padding(.vertical, 3)
    }

    // MARK: 分组卡（安全项单卡逐行）

    private var groupedCard: some View {
        let items = Item.allCases.filter { !$0.isDanger }
        return GlassCard {
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    itemRow(item)
                    if index < items.count - 1 {
                        Divider().padding(.leading, 68)
                    }
                }
            }
        }
    }

    private func itemRow(_ item: Item) -> some View {
        Button { toggle(item) } label: {
            HStack(spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 20))
                    .foregroundStyle(item.color)
                    .frame(width: 42, height: 42)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(item.color.opacity(0.16)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Yueli.ink)
                    Text(details[item] ?? "")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Yueli.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(StorageFormat.bytes(sizes[item] ?? 0))
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(Yueli.ink)
                checkCircle(checked.contains(item), danger: false)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 危险区卡

    private var dangerCard: some View {
        let item = Item.dangerData
        return Button { toggle(item) } label: {
            HStack(spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 20))
                    .foregroundStyle(Color(red: 0.851, green: 0.373, blue: 0.306))
                    .frame(width: 42, height: 42)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(Color.red.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Yueli.ink)
                    Text(details[item] ?? "")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(red: 0.769, green: 0.416, blue: 0.361))
                        .lineLimit(1)
                }
                Spacer()
                Text(StorageFormat.bytes(sizes[item] ?? 0))
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(Yueli.ink)
                checkCircle(checked.contains(item), danger: true)
            }
            .padding(.horizontal, 14).padding(.vertical, 13)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.red.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.red.opacity(0.32), lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                Text("危险区")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(red: 0.851, green: 0.373, blue: 0.306))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.red.opacity(0.13)))
                    .offset(x: -14, y: -9)
            }
        }
        .buttonStyle(.plain)
        .padding(.top, 9)
    }

    private func checkCircle(_ isChecked: Bool, danger: Bool) -> some View {
        ZStack {
            Circle()
                .fill(isChecked
                      ? (danger ? Item.dangerData.color : Yueli.accent)
                      : Color.clear)
                .frame(width: 27, height: 27)
            Circle()
                .stroke(isChecked ? Color.clear : Yueli.border, lineWidth: 1.6)
                .frame(width: 27, height: 27)
            if isChecked {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }

    // MARK: 底部悬浮栏

    private var bottomBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("已选 \(checked.count) 项 · 共")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Yueli.secondary)
                Text(StorageFormat.bytes(checkedBytes))
                    .font(.system(size: 21, weight: .heavy))
                    .foregroundStyle(Yueli.accent)
            }
            Spacer()
            Button(clearing ? "清理中…" : "清理所选") {
                Task { await clearSelected() }
            }
            .systemGlassButton(prominent: true)
            .disabled(checked.isEmpty || clearing)
        }
        .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 12)
        .yueliGlass(.rounded(22))
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 14)
    }

    // MARK: 勾选（危险区先单独确认，同 Flutter）

    private func toggle(_ item: Item) {
        if checked.contains(item) {
            checked.remove(item)
        } else if item.isDanger {
            showDangerConfirm = true
        } else {
            checked.insert(item)
        }
    }

    // MARK: 统计（真实文件/缓存，后台算）

    private func reload() async {
        loading = true
        let shelfCount = store.shelf.count
        let fontCount = ReaderFontStore.fonts.count
        let themeCount = themeStore.customPacks.count
        let historyCount = Persistence.load(
            [String].self, name: "searchHistory", fallback: []).count
        let computed = await Task.detached(priority: .utility) {
            () -> ([Item: Int64], [Item: String]) in
            var sizeMap: [Item: Int64] = [:]
            var detailMap: [Item: String] = [:]
            // 封面走 URLSession/AsyncImage 的 URLCache（磁盘+内存真实占用）。
            sizeMap[.coverCache] = Int64(URLCache.shared.currentDiskUsage
                                         + URLCache.shared.currentMemoryUsage)
            detailMap[.coverCache] = "封面与网络图片缓存，清理后重新加载"
            // 章节正文落盘在引擎 ChapterCache，章数按包文件（.json）数。
            let chapterDir = StorageLocations.chapterCache
            let chapterStat = StorageFormat.directoryStat(chapterDir)
            var chapterCount = 0
            if let enumerator = FileManager.default.enumerator(
                at: chapterDir, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]) {
                for case let file as URL in enumerator
                where file.pathExtension == "json" {
                    chapterCount += 1
                }
            }
            sizeMap[.chapterCache] = chapterStat.bytes
            detailMap[.chapterCache] = "已缓存 \(chapterCount) 章"
            // 段评实时拉取、只在内存，无落盘缓存：如实 0。
            sizeMap[.commentCache] = 0
            detailMap[.commentCache] = "评论实时拉取 · 无落盘缓存"
            // 书源登录状态保留，无网页磁盘缓存文件：如实 0（同 Flutter）。
            sizeMap[.sourceWebCache] = 0
            detailMap[.sourceWebCache] = "登录状态保留 · 无网页缓存文件"
            sizeMap[.searchDiscoverCache] =
                Persistence.fileSize(name: "searchHistory")
            detailMap[.searchDiscoverCache] = "\(historyCount) 条搜索历史"
            let fontsDir = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Fonts", isDirectory: true)
            sizeMap[.importedFonts] = StorageFormat.directorySize(fontsDir)
            detailMap[.importedFonts] = "\(fontCount) 款自导入字体"
            sizeMap[.themeResources] =
                Persistence.fileSize(name: "themeCustomPacks")
            detailMap[.themeResources] = "\(themeCount) 套自定义主题包"
            let tempStat = StorageFormat.directoryStat(
                FileManager.default.temporaryDirectory)
            sizeMap[.logsTemp] = tempStat.bytes
            detailMap[.logsTemp] = "\(tempStat.count) 个临时文件"
            // 危险区：本地导入文件 + 藏书/进度 + 阅读活动 + 个人资料。
            let avatarSize = (try? FileManager.default.attributesOfItem(
                atPath: LocalProfile.avatarFileURL.path))?[.size] as? NSNumber
            sizeMap[.dangerData] =
                StorageFormat.directorySize(LocalLibrary.baseDirectory)
                + Persistence.fileSize(name: "shelf")
                + Persistence.fileSize(name: "readingActivity")
                + (avatarSize?.int64Value ?? 0)
            detailMap[.dangerData] = "书架 \(shelfCount) 本 · 清理后不可恢复"
            return (sizeMap, detailMap)
        }.value
        sizes = computed.0
        details = computed.1
        loading = false
    }

    // MARK: 清理（只清勾选项；危险区勾选时已单独确认）

    private func clearSelected() async {
        guard !checked.isEmpty, !clearing else { return }
        clearing = true
        defer { clearing = false }
        let items = checked
        let released = items
            .filter { $0 != .commentCache && $0 != .sourceWebCache }
            .reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
        // 文件类清理后台做；状态类（藏书/主题/资料）在主线程整表赋值一次。
        await Task.detached(priority: .utility) {
            for item in items {
                switch item {
                case .coverCache:
                    URLCache.shared.removeAllCachedResponses()
                case .chapterCache:
                    let dir = StorageLocations.chapterCache
                    for url in (try? FileManager.default.contentsOfDirectory(
                        at: dir, includingPropertiesForKeys: nil)) ?? [] {
                        try? FileManager.default.removeItem(at: url)
                    }
                case .commentCache, .sourceWebCache:
                    break // 无落盘缓存，登录状态保留
                case .searchDiscoverCache:
                    Persistence.remove(name: "searchHistory")
                case .importedFonts:
                    let fontsDir = FileManager.default.urls(
                        for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("Fonts", isDirectory: true)
                    try? FileManager.default.removeItem(at: fontsDir)
                case .logsTemp:
                    let tmp = FileManager.default.temporaryDirectory
                    for url in (try? FileManager.default.contentsOfDirectory(
                        at: tmp, includingPropertiesForKeys: nil)) ?? [] {
                        try? FileManager.default.removeItem(at: url)
                    }
                case .dangerData:
                    for record in LocalLibrary.loadRecords() {
                        LocalLibrary.remove(record)
                    }
                    Persistence.remove(name: "readingActivity")
                    try? FileManager.default.removeItem(
                        at: LocalProfile.avatarFileURL)
                case .themeResources:
                    break // 主线程处理
                }
            }
        }.value
        if items.contains(.importedFonts) {
            ReaderFontStore.fonts = []
            if !store.readerSettings.fontName.isEmpty {
                store.readerSettings.fontName = ""
            }
        }
        if items.contains(.themeResources) {
            for pack in themeStore.customPacks {
                themeStore.delete(pack)
            }
        }
        if items.contains(.dangerData) {
            store.shelf = []
            store.clearProgressHistory()
            LocalProfile.nickname = ""
        }
        checked = []
        message = "清理完成，实际释放 \(StorageFormat.bytes(released))"
        await reload()
    }
}
