import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ShelfView: View {
    @EnvironmentObject var store: AppStore
    @State private var filter: MediaType?
    @State private var showImporter = false
    @State private var showStreamSheet = false
    @State private var importing = false
    @State private var importAlert: String?
    @State private var pendingLocalDelete: ShelfEntry?
    @State private var showSourceImport = false
    @State private var pendingSourceImportText: String?
    // 藏书设置（移植自 Flutter 版，全部落盘即时生效）
    @AppStorage("fuye.shelfLayout") private var layout = 0 // 0 网格 / 1 封面卡片 / 2 列表
    @AppStorage("fuye.shelfColumns") private var columns = 3
    @AppStorage("fuye.shelfSort") private var sortMode = 0 // 0 最近阅读 / 1 加入时间 / 2 书名 / 3 作者 / 4 手动
    @AppStorage("fuye.shelfChapterMark") private var chapterMark = 0 // 0 章节名 / 1 进度 / 2 不显示 / 3 最新章节 / 4 未读章节
    @AppStorage("fuye.shelfUpdateHint") private var updateHint = true // 未读角标提示
    @AppStorage("fuye.shelfContinueStyle") private var continueStyle = 0 // 0 立体大卡 / 1 横滑小卡 / 2 封面模糊 / 3 极简文字 / 4 隐藏
    @AppStorage("fuye.shelfShowCategory") private var showCategory = true
    @AppStorage("fuye.shelfCoverInfo") private var coverInfo = 0 // 0 书名+作者 / 1 仅书名 / 2 不显示文字
    @State private var refreshing = false
    @State private var refreshLabel: String?
    @State private var coverTarget: ShelfEntry?
    @State private var showCoverPicker = false
    @State private var selecting = false
    @State private var selectedIds: Set<String> = []
    @State private var confirmBatchDelete = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    continueSection
                    if showCategory { filterChips }
                    if store.shelf.isEmpty {
                        emptyState
                    } else {
                        shelfGrid
                    }
                }
                .padding(18).padding(.bottom, 110)
            }
            .overlay(alignment: .bottom) {
                if selecting { selectionBar }
            }
            .overlay {
                if importing {
                    VStack(spacing: 12) {
                        ProgressView().scaleEffect(1.2)
                        Text("正在导入…").font(.subheadline).foregroundStyle(Yueli.ink)
                    }
                    .padding(22)
                    .yueliGlass(.rounded(20), interactive: true)
                }
            }
            .sheet(isPresented: $showImporter) {
                DocumentPicker(allowsMultipleSelection: true) { urls in
                    showImporter = false
                    // 等选择器完全收起再导入+弹结果，避免呈现时序冲突吞掉弹窗。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        handlePicked(urls)
                    }
                } onCancel: {
                    showImporter = false
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showCoverPicker) {
                DocumentPicker(allowsMultipleSelection: false) { urls in
                    showCoverPicker = false
                    if let url = urls.first, let entry = coverTarget {
                        applyCustomCover(entry, imageURL: url)
                    }
                    coverTarget = nil
                } onCancel: {
                    showCoverPicker = false
                    coverTarget = nil
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showStreamSheet) {
                StreamImportSheet { title, urlString in
                    do {
                        let outcome = try LocalImporter.importStream(
                            title: title, urlString: urlString)
                        insertImported(outcome.book)
                        importAlert = outcome.message
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }
            }
            .sheet(isPresented: $showSourceImport) {
                SourceImportView(initialText: pendingSourceImportText)
            }
            .alert("导入结果", isPresented: Binding(
                get: { importAlert != nil },
                set: { if !$0 { importAlert = nil } })
            ) {
                Button("好", role: .cancel) { importAlert = nil }
            } message: {
                Text(importAlert ?? "")
            }
            .confirmationDialog(
                "移出所选 \(selectedIds.count) 本？",
                isPresented: $confirmBatchDelete,
                titleVisibility: .visible
            ) {
                Button("移出藏书", role: .destructive) {
                    store.shelf.removeAll { selectedIds.contains($0.id) }
                    selectedIds = []
                    selecting = false
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("本地文件保留在应用内，重新导入同一文件可恢复。")
            }
            .confirmationDialog(
                "删除本地文件？",
                isPresented: Binding(
                    get: { pendingLocalDelete != nil },
                    set: { if !$0 { pendingLocalDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除文件并移出藏书", role: .destructive) {
                    if let entry = pendingLocalDelete {
                        if let record = LocalLibrary.record(for: entry.book) {
                            LocalLibrary.remove(record)
                        }
                        store.shelf.removeAll { $0.id == entry.id }
                    }
                    pendingLocalDelete = nil
                }
                Button("仅移出藏书（保留本地文件）") {
                    if let entry = pendingLocalDelete {
                        store.shelf.removeAll { $0.id == entry.id }
                    }
                    pendingLocalDelete = nil
                }
                Button("取消", role: .cancel) { pendingLocalDelete = nil }
            } message: {
                Text("删除文件后《\(pendingLocalDelete?.book.title ?? "")》不可恢复；仅移出藏书则保留文件，重新导入同一文件可恢复。")
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("藏书").font(.system(size: 26, weight: .bold, design: .serif))
                    .foregroundStyle(Yueli.ink)
                Text(refreshLabel ?? (store.shelf.isEmpty ? "书架还是空的" : "共 \(store.shelf.count) 本"))
                    .font(.subheadline).foregroundStyle(Yueli.secondary)
            }
            Spacer()
            if selecting {
                Button("完成") {
                    selecting = false
                    selectedIds = []
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Yueli.ink)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .yueliGlass(.capsule, interactive: true)
            } else {
                settingsMenu
            }
        }
    }

    /// 右上菜单：无开关控件——子菜单打勾选，分类整行点按切换（定版规则）。
    private var settingsMenu: some View {
        Menu {
            Menu {
                checkItem("网格", selected: layout == 0) { layout = 0 }
                checkItem("封面卡片", selected: layout == 1) { layout = 1 }
                checkItem("列表", selected: layout == 2) { layout = 2 }
            } label: { Label("排版", systemImage: "square.grid.2x2") }
            Menu {
                checkItem("2 列", selected: columns == 2) { columns = 2 }
                checkItem("3 列", selected: columns == 3) { columns = 3 }
                checkItem("4 列", selected: columns == 4) { columns = 4 }
            } label: { Label("列数", systemImage: "rectangle.split.3x1") }
            Menu {
                checkItem("最近阅读", selected: sortMode == 0) { sortMode = 0 }
                checkItem("加入时间", selected: sortMode == 1) { sortMode = 1 }
                checkItem("书名排序", selected: sortMode == 2) { sortMode = 2 }
                checkItem("作者排序", selected: sortMode == 3) { sortMode = 3 }
                checkItem("手动排序（长按上移/下移）", selected: sortMode == 4) { sortMode = 4 }
            } label: { Label("排序", systemImage: "arrow.up.arrow.down") }
            Button {
                Task { await refreshShelf() }
            } label: {
                Label(refreshing ? "刷新中…" : "刷新藏书（查更新）", systemImage: "arrow.clockwise")
            }
            .disabled(refreshing || store.shelf.isEmpty)
            Menu {
                checkItem("章节名", selected: chapterMark == 0) { chapterMark = 0 }
                checkItem("阅读进度", selected: chapterMark == 1) { chapterMark = 1 }
                checkItem("最新章节", selected: chapterMark == 3) { chapterMark = 3 }
                checkItem("未读章节", selected: chapterMark == 4) { chapterMark = 4 }
                checkItem("不显示", selected: chapterMark == 2) { chapterMark = 2 }
                Divider()
                // 更新提示整行点按切换并打勾，不用开关控件（定版规则）。
                checkItem("书籍更新提示", selected: updateHint) { updateHint.toggle() }
            } label: { Label("章节标识", systemImage: "bookmark") }
            Menu {
                checkItem("立体大卡", selected: continueStyle == 0) { continueStyle = 0 }
                checkItem("横滑小卡", selected: continueStyle == 1) { continueStyle = 1 }
                checkItem("封面模糊", selected: continueStyle == 2) { continueStyle = 2 }
                checkItem("极简文字", selected: continueStyle == 3) { continueStyle = 3 }
                checkItem("隐藏", selected: continueStyle == 4) { continueStyle = 4 }
            } label: { Label("接着读样式", systemImage: "play.rectangle") }
            Menu {
                checkItem("书名 + 作者", selected: coverInfo == 0) { coverInfo = 0 }
                checkItem("仅书名", selected: coverInfo == 1) { coverInfo = 1 }
                checkItem("不显示文字", selected: coverInfo == 2) { coverInfo = 2 }
            } label: { Label("封面信息", systemImage: "photo") }
            Button {
                showCategory.toggle()
                if !showCategory { filter = nil }
            } label: {
                Label(showCategory ? "关闭分类" : "显示分类", systemImage: "tag")
            }
            Divider()
            Button {
                selecting = true
                selectedIds = []
            } label: { Label("多选管理", systemImage: "checkmark.circle") }
            .disabled(store.shelf.isEmpty)
            Button { showImporter = true } label: {
                Label("导入文件（EPUB/TXT/漫画/视频）", systemImage: "doc.badge.plus")
            }
            Button { showStreamSheet = true } label: {
                Label("添加视频链接（m3u8/mp4）", systemImage: "link.badge.plus")
            }
            Text("长按任意一本书可更换封面 / 多选管理")
                .font(.caption)
        } label: {
            Label("设置", systemImage: "slider.horizontal.3")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Yueli.ink)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .yueliGlass(.capsule, interactive: true)
        }
        .disabled(importing)
    }

    private func checkItem(_ title: String, selected: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            Button(selectedIds.count == visibleEntries.count && !visibleEntries.isEmpty
                   ? "取消全选" : "全选") {
                if selectedIds.count == visibleEntries.count {
                    selectedIds = []
                } else {
                    selectedIds = Set(visibleEntries.map(\.id))
                }
            }
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(Yueli.ink)
            Spacer()
            Text("已选 \(selectedIds.count) 本")
                .font(.subheadline).foregroundStyle(Yueli.secondary)
            Spacer()
            Button(role: .destructive) {
                confirmBatchDelete = true
            } label: {
                Text("移出藏书").font(.system(size: 14, weight: .semibold))
            }
            .disabled(selectedIds.isEmpty)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .yueliGlass(.capsule, interactive: true)
        .padding(.horizontal, 16).padding(.bottom, 96)
    }

    /// 当前分类过滤 + 排序后的可见条目。
    private var visibleEntries: [ShelfEntry] {
        let filtered = store.shelf.filter { entry in
            guard let filter, showCategory else { return true }
            if filter == .ebook {
                return entry.book.mediaType == .ebook || entry.book.mediaType == .novel
            }
            return entry.book.mediaType == filter
        }
        switch sortMode {
        case 1:
            return filtered.sorted { $0.addedAt > $1.addedAt }
        case 2:
            return filtered.sorted {
                $0.book.title.localizedCompare($1.book.title) == .orderedAscending
            }
        case 3:
            return filtered.sorted {
                let byAuthor = $0.book.author.localizedCompare($1.book.author)
                if byAuthor != .orderedSame { return byAuthor == .orderedAscending }
                return $0.book.title.localizedCompare($1.book.title) == .orderedAscending
            }
        case 4:
            // 手动排序：藏书数组顺序即用户顺序，长按上移/下移/置顶调整。
            return filtered
        default:
            return filtered.sorted {
                ($0.progress?.lastReadAt ?? $0.addedAt) > ($1.progress?.lastReadAt ?? $1.addedAt)
            }
        }
    }

    /// 章节标识行：真实进度才显示，没有整行不出现。
    /// 未读章数：真实总章 − 已读位置；没进度/不知总章为 nil，不编造。
    private func unreadCount(_ entry: ShelfEntry) -> Int? {
        guard let progress = entry.progress, progress.totalChapters > 0 else { return nil }
        return max(progress.totalChapters - 1 - progress.chapterIndex, 0)
    }

    private func chapterMarkText(_ entry: ShelfEntry) -> String? {
        if chapterMark == 3 {
            if let latest = entry.book.latestChapter, !latest.isEmpty {
                return "最新章节 · \(latest)"
            }
            if let progress = entry.progress, progress.totalChapters > 0 {
                return "最新章节 · 第 \(progress.totalChapters) 章"
            }
            return nil
        }
        if chapterMark == 4 {
            guard let unread = unreadCount(entry) else { return nil }
            return unread > 0 ? "未读 \(unread) 章" : "已读到最新"
        }
        guard chapterMark != 2, let progress = entry.progress else { return nil }
        if chapterMark == 0 {
            return progress.chapterTitle.isEmpty ? nil : progress.chapterTitle
        }
        if progress.totalChapters > 0 {
            let percent = Int((Double(progress.chapterIndex + 1)
                               / Double(progress.totalChapters) * 100).rounded())
            return "已读 \(percent)%"
        }
        return progressSummary(book: entry.book, progress: progress)
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("全部", selected: filter == nil) { filter = nil }
                // 定版分类：全部/电子书/漫画/视频/音频。小说并入电子书，不单列。
                ForEach([MediaType.ebook, .comic, .video, .audio], id: \.self) { type in
                    chip(type.label, selected: filter == type) { filter = type }
                }
            }
        }
    }

    private var emptyState: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("书架是空的，去发现页找书，或导入本地文件。")
                    .font(.subheadline).foregroundStyle(Yueli.secondary)
                HStack(spacing: 10) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入文件", systemImage: "doc.badge.plus")
                            .font(.subheadline.weight(.semibold))
                    }
                    .systemGlassButton(prominent: true)
                    Button {
                        showStreamSheet = true
                    } label: {
                        Label("视频链接", systemImage: "link")
                            .font(.subheadline.weight(.semibold))
                    }
                    .systemGlassButton()
                }
                Text("支持 EPUB / TXT / CBZ·ZIP 漫画 / MP4·MOV，文件会复制到应用内。")
                    .font(.caption).foregroundStyle(Yueli.secondary)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var shelfGrid: some View {
        let visible = visibleEntries
        return Group {
            if visible.isEmpty {
                GlassCard {
                    Text("这个分类下还没有书。")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if layout == 2 {
                LazyVStack(spacing: 10) {
                    ForEach(visible) { entry in shelfListRow(entry) }
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14),
                                         count: max(columns, 1)),
                          spacing: 16) {
                    ForEach(visible) { entry in
                        if layout == 1 {
                            shelfCardCell(entry)
                        } else {
                            shelfGridCell(entry)
                        }
                    }
                }
            }
        }
    }

    /// 网格单元：封面 + 封面信息设置 + 章节标识；多选时点按切换勾选。
    @ViewBuilder
    private func shelfGridCell(_ entry: ShelfEntry) -> some View {
        let cell = VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                CoverImageView(book: entry.book)
                if selecting { selectionBadge(entry) }
                else if updateHint, let unread = unreadCount(entry), unread > 0 {
                    Text("\(unread) 未读")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Yueli.accent, in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            if coverInfo != 2 {
                Text(entry.book.title).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Yueli.ink).lineLimit(1)
                if coverInfo == 0 && !entry.book.author.isEmpty {
                    Text(entry.book.author)
                        .font(.system(size: 11)).foregroundStyle(Yueli.secondary).lineLimit(1)
                }
            }
            if let mark = chapterMarkText(entry) {
                Text(mark).font(.system(size: 11)).foregroundStyle(Yueli.accent).lineLimit(1)
            }
        }
        if selecting {
            Button { toggleSelection(entry) } label: { cell }.buttonStyle(.plain)
        } else {
            BookLink(book: entry.book) { cell }
                .contextMenu { shelfContextMenu(entry) }
        }
    }

    /// 封面卡片：玻璃卡承载封面与信息，带真实进度条（有进度才显示）。
    @ViewBuilder
    private func shelfCardCell(_ entry: ShelfEntry) -> some View {
        let cell = VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                CoverImageView(book: entry.book)
                if selecting { selectionBadge(entry) }
                else if updateHint, let unread = unreadCount(entry), unread > 0 {
                    Text("\(unread) 未读")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Yueli.accent, in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            if coverInfo != 2 {
                Text(entry.book.title).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Yueli.ink).lineLimit(1)
                if coverInfo == 0 && !entry.book.author.isEmpty {
                    Text(entry.book.author)
                        .font(.system(size: 11)).foregroundStyle(Yueli.secondary).lineLimit(1)
                }
            }
            if let mark = chapterMarkText(entry) {
                Text(mark).font(.system(size: 11)).foregroundStyle(Yueli.accent).lineLimit(1)
            }
            if let progress = entry.progress, progress.totalChapters > 0 {
                ProgressView(value: Double(progress.chapterIndex + 1),
                             total: Double(progress.totalChapters))
                    .tint(Yueli.accent)
            }
        }
        .padding(10)
        .yueliGlass(.rounded(18))
        if selecting {
            Button { toggleSelection(entry) } label: { cell }.buttonStyle(.plain)
        } else {
            BookLink(book: entry.book) { cell }
                .contextMenu { shelfContextMenu(entry) }
        }
    }

    /// 列表行：小封面 + 书名作者 + 章节标识。
    @ViewBuilder
    private func shelfListRow(_ entry: ShelfEntry) -> some View {
        let row = HStack(spacing: 12) {
            CoverImageView(book: entry.book).frame(width: 46)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.book.title).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Yueli.ink).lineLimit(1)
                if coverInfo == 0 && !entry.book.author.isEmpty {
                    Text(entry.book.author)
                        .font(.system(size: 12)).foregroundStyle(Yueli.secondary).lineLimit(1)
                }
                if let mark = chapterMarkText(entry) {
                    Text(mark).font(.system(size: 12)).foregroundStyle(Yueli.accent).lineLimit(1)
                }
            }
            Spacer()
            if selecting {
                selectionBadge(entry)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Yueli.secondary)
            }
        }
        .padding(10)
        .yueliGlass(.rounded(16))
        if selecting {
            Button { toggleSelection(entry) } label: { row }.buttonStyle(.plain)
        } else {
            BookLink(book: entry.book) { row }
                .contextMenu { shelfContextMenu(entry) }
        }
    }

    private func selectionBadge(_ entry: ShelfEntry) -> some View {
        Image(systemName: selectedIds.contains(entry.id)
              ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 22))
            .foregroundStyle(selectedIds.contains(entry.id) ? Yueli.accent : Yueli.secondary)
            .background(Circle().fill(Color(.systemBackground).opacity(0.85)))
            .padding(6)
    }

    private func toggleSelection(_ entry: ShelfEntry) {
        if selectedIds.contains(entry.id) {
            selectedIds.remove(entry.id)
        } else {
            selectedIds.insert(entry.id)
        }
    }

    @ViewBuilder
    private func shelfContextMenu(_ entry: ShelfEntry) -> some View {
        Button("更换封面…") {
            coverTarget = entry
            showCoverPicker = true
        }
        if hasCustomCover(entry) {
            Button("恢复默认封面") { restoreCover(entry) }
        }
        if sortMode == 4 {
            Button("置顶") { moveEntry(entry, toTop: true) }
            Button("上移") { moveEntry(entry, offset: -1) }
            Button("下移") { moveEntry(entry, offset: 1) }
        }
        Button("多选管理") {
            selecting = true
            selectedIds = [entry.id]
        }
        Divider()
        if LocalLibrary.isLocal(entry.book) {
            Button("仅移出藏书") {
                store.shelf.removeAll { $0.id == entry.id }
            }
            Button("删除本地文件…", role: .destructive) {
                pendingLocalDelete = entry
            }
        } else {
            Button("移出藏书", role: .destructive) {
                store.shelf.removeAll { $0.id == entry.id }
            }
        }
    }

    // MARK: 手动排序 / 自定义封面 / 刷新

    private func moveEntry(_ entry: ShelfEntry, offset: Int = 0, toTop: Bool = false) {
        guard let index = store.shelf.firstIndex(where: { $0.id == entry.id }) else { return }
        var next = store.shelf
        let item = next.remove(at: index)
        let target = toTop ? 0 : min(max(index + offset, 0), next.count)
        next.insert(item, at: target)
        store.shelf = next
    }

    private var coverBackup: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "fuye.coverBackup") as? [String: String] ?? [:] }
    }

    private func hasCustomCover(_ entry: ShelfEntry) -> Bool {
        coverBackup[entry.id] != nil
    }

    /// 换封面：图片缩存到应用内 covers/，原封面备份以便恢复；藏书整表赋值一次。
    private func applyCustomCover(_ entry: ShelfEntry, imageURL: URL) {
        Task {
            let savedPath = await Task.detached(priority: .userInitiated) {
                () -> String? in
                guard let data = try? Data(contentsOf: imageURL),
                      let image = UIImage(data: data) else { return nil }
                let maxSide: CGFloat = 600
                let scale = min(1, maxSide / max(image.size.width, image.size.height))
                let target = CGSize(width: image.size.width * scale,
                                    height: image.size.height * scale)
                let resized = UIGraphicsImageRenderer(size: target).image { _ in
                    image.draw(in: CGRect(origin: .zero, size: target))
                }
                guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return nil }
                let base = FileManager.default.urls(
                    for: .applicationSupportDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let dir = base.appendingPathComponent("fuye/covers", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent(
                    "cover-\(entry.id.utf8.reduce(5381) { $0 &* 33 &+ Int($1) }).jpg")
                do {
                    try jpeg.write(to: file, options: .atomic)
                    return file.path
                } catch { return nil }
            }.value
            guard let savedPath else {
                importAlert = "封面更换失败：选的不是可用图片"
                return
            }
            var backup = coverBackup
            if backup[entry.id] == nil {
                backup[entry.id] = entry.book.coverUrl ?? ""
                UserDefaults.standard.set(backup, forKey: "fuye.coverBackup")
            }
            var next = store.shelf
            if let i = next.firstIndex(where: { $0.id == entry.id }) {
                next[i].book.coverUrl = URL(fileURLWithPath: savedPath).absoluteString
                store.shelf = next
            }
        }
    }

    private func restoreCover(_ entry: ShelfEntry) {
        var backup = coverBackup
        let original = backup.removeValue(forKey: entry.id)
        UserDefaults.standard.set(backup, forKey: "fuye.coverBackup")
        var next = store.shelf
        if let i = next.firstIndex(where: { $0.id == entry.id }) {
            next[i].book.coverUrl = (original?.isEmpty == true) ? nil : original
            store.shelf = next
        }
    }

    /// 刷新藏书：在线书并发拉目录更新最新章节/总章数（未读随之更新），
    /// 结果攒批整表写回一次；本地书跳过。失败如实计数。
    private func refreshShelf() async {
        let targets = store.shelf.filter { !LocalLibrary.isLocal($0.book) }
        guard !targets.isEmpty else {
            refreshLabel = "没有在线藏书可刷新"
            return
        }
        refreshing = true
        defer { refreshing = false }
        var updates: [String: (latest: String?, total: Int)] = [:]
        var done = 0
        var failed = 0
        var index = 0
        let engine = store.engine
        let sourceByBookId = Dictionary(
            uniqueKeysWithValues: targets.compactMap { entry in
                store.source(for: entry.book).map { (entry.id, $0) }
            })
        await withTaskGroup(of: (String, String?, Int, Bool).self) { group in
            func enqueueNext() {
                guard index < targets.count else { return }
                let entry = targets[index]
                index += 1
                group.addTask {
                    guard let source = sourceByBookId[entry.id] else {
                        return (entry.id, nil, 0, false)
                    }
                    do {
                        let toc = try await engine.toc(
                            source: source, book: entry.book)
                        return (entry.id, toc.last?.title, toc.count, !toc.isEmpty)
                    } catch {
                        return (entry.id, nil, 0, false)
                    }
                }
            }
            for _ in 0..<min(6, targets.count) { enqueueNext() }
            for await (id, latest, total, ok) in group {
                done += 1
                if ok { updates[id] = (latest, total) } else { failed += 1 }
                refreshLabel = "刷新 \(done)/\(targets.count)"
                enqueueNext()
            }
        }
        if !updates.isEmpty {
            var next = store.shelf
            for i in next.indices {
                guard let update = updates[next[i].id] else { continue }
                if let latest = update.latest { next[i].book.latestChapter = latest }
                if next[i].progress != nil {
                    next[i].progress?.totalChapters = update.total
                }
            }
            store.shelf = next
        }
        refreshLabel = failed == 0
            ? "已刷新 \(updates.count) 本，未读数已更新"
            : "刷新完成：成功 \(updates.count) 本，失败 \(failed) 本"
    }

    // MARK: 接着读（五种样式）

    @ViewBuilder
    private var continueSection: some View {
        if continueStyle != 4, let entry = store.continueReading,
           let progress = entry.progress {
            switch continueStyle {
            case 1:
                continueRail
            case 2:
                BookLink(book: entry.book) {
                    ZStack(alignment: .leading) {
                        CoverImageView(book: entry.book)
                            .frame(height: 120)
                            .clipped()
                            .blur(radius: 18)
                            .overlay(Color.black.opacity(0.25))
                        HStack(spacing: 14) {
                            CoverImageView(book: entry.book).frame(width: 62)
                            continueText(entry, progress, onDark: true)
                            Spacer()
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 30)).foregroundStyle(.white)
                        }
                        .padding(14)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            case 3:
                BookLink(book: entry.book) {
                    HStack(spacing: 8) {
                        Text("接着读").font(.caption.weight(.bold))
                            .foregroundStyle(Yueli.accent)
                        Text(entry.book.title)
                            .font(.system(size: 15, weight: .semibold, design: .serif))
                            .foregroundStyle(Yueli.ink).lineLimit(1)
                        Text(progressSummary(book: entry.book, progress: progress))
                            .font(.caption).foregroundStyle(Yueli.secondary).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Yueli.secondary)
                    }
                    .padding(.vertical, 6)
                }
            default:
                BookLink(book: entry.book) {
                    GlassCard {
                        HStack(spacing: 14) {
                            CoverImageView(book: entry.book).frame(width: 62)
                            continueText(entry, progress, onDark: false)
                            Spacer()
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 30)).foregroundStyle(Yueli.accent)
                        }
                        .padding(14)
                    }
                }
            }
        }
    }

    private func continueText(_ entry: ShelfEntry, _ progress: ReadingProgress,
                              onDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("接着读").font(.caption.weight(.bold))
                .foregroundStyle(onDark ? .white : Yueli.accent)
            Text(entry.book.title)
                .font(.system(size: 16, weight: .semibold, design: .serif))
                .foregroundStyle(onDark ? .white : Yueli.ink).lineLimit(1)
            Text(progressSummary(book: entry.book, progress: progress))
                .font(.subheadline)
                .foregroundStyle(onDark ? .white.opacity(0.85) : Yueli.secondary)
                .lineLimit(1)
        }
    }

    /// 横滑小卡：最近读过的书横向滑动，点任意一本接着读。
    private var continueRail: some View {
        let recent = store.shelf
            .filter { $0.progress != nil }
            .sorted {
                ($0.progress?.lastReadAt ?? .distantPast)
                    > ($1.progress?.lastReadAt ?? .distantPast)
            }
            .prefix(10)
        return VStack(alignment: .leading, spacing: 8) {
            Text("接着读").font(.subheadline.weight(.bold)).foregroundStyle(Yueli.ink)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(Array(recent)) { entry in
                        BookLink(book: entry.book) {
                            VStack(alignment: .leading, spacing: 6) {
                                CoverImageView(book: entry.book).frame(width: 84)
                                Text(entry.book.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Yueli.ink).lineLimit(1)
                                if let progress = entry.progress {
                                    Text(progressSummary(book: entry.book, progress: progress))
                                        .font(.caption2).foregroundStyle(Yueli.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: 84)
                        }
                    }
                }
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .yueliGlass(.capsule, tint: selected ? Yueli.accent : nil, interactive: true)
                .foregroundStyle(selected ? .white : Yueli.ink)
        }
        .buttonStyle(.plain)
    }

    // MARK: 导入处理

    private func handlePicked(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        importing = true
        Task {
            var messages: [String] = []
            for url in urls {
                // 书源 JSON 误选到藏书导入时不报错丢弃：识别出来走书源添加，
                // 结果在弹窗里说清（仍经检测勾选的正规入口在「我的-书源管理」）。
                if let text = LocalImporter.sourceJSONText(at: url) {
                    let parsed = await AppStore.parseSourcesAsync(fromJSON: text)
                    if !parsed.sources.isEmpty {
                        pendingSourceImportText = text
                        messages.append("\(url.lastPathComponent)：识别为书源文件（\(parsed.sources.count) 个），已打开书源识别页")
                        continue
                    }
                }
                do {
                    let outcome = try await LocalImporter.importFile(at: url)
                    insertImported(outcome.book)
                    messages.append(outcome.message)
                } catch {
                    messages.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            importing = false
            if pendingSourceImportText != nil {
                showSourceImport = true
            } else {
                importAlert = messages.joined(separator: "\n")
            }
        }
    }

    /// 导入后进藏书置顶；已在架上只更新书籍信息、保留进度。
    private func insertImported(_ book: Book) {
        if let index = store.shelf.firstIndex(where: { $0.id == book.id }) {
            store.shelf[index].book = book
            let entry = store.shelf.remove(at: index)
            store.shelf.insert(entry, at: 0)
        } else {
            store.shelf.insert(ShelfEntry(book: book), at: 0)
        }
    }
}

// MARK: - m3u8 链接导入表单

struct StreamImportSheet: View {
    @Environment(\.dismiss) var dismiss
    /// 返回 nil 表示成功（表单关闭），返回字符串为错误提示。
    var onImport: (String, String) -> String?
    @State private var title = ""
    @State private var urlString = ""
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("视频链接") {
                    TextField("标题（可空，默认取链接文件名）", text: $title)
                    TextField("https://…/index.m3u8 或 .mp4", text: $urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let errorText {
                    Section {
                        Text(errorText).font(.subheadline).foregroundStyle(.red)
                    }
                }
                Section {
                    Text("视频链接为在线流，播放需联网；支持倍速、全屏与续播。链接失效后需重新添加。")
                        .font(.caption).foregroundStyle(Yueli.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DawnBackground())
            .navigationTitle("添加视频链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        if let error = onImport(title, urlString) {
                            errorText = error
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(urlString.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 封面（远程图 / 本地文件图 / 占位）

/// 通用封面（藏书/详情/我的/首页共用）：与发现页同一 CoverArt 加载链
/// （相对路径补全、请求头、防盗链重试、缓存），不再用无头的 AsyncImage，
/// 占位也不再是系统蓝渐变。
struct CoverImageView: View {
    var book: Book

    var body: some View {
        CoverArt(book: book)
            .aspectRatio(3 / 4, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct BookCell: View {
    var book: Book
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImageView(book: book)
            Text(book.title).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Yueli.ink).lineLimit(1)
            // 单源书单不重复源名：作者为空就只显示真实状态行，没有就整行不出现。
            if !book.author.isEmpty {
                Text(book.author)
                    .font(.system(size: 11)).foregroundStyle(Yueli.secondary).lineLimit(1)
            }
            BookMetaLine(book: book)
        }
    }
}
