import SwiftUI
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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if let entry = store.continueReading, let progress = entry.progress {
                        BookLink(book: entry.book) {
                            GlassCard {
                                HStack(spacing: 14) {
                                    BookCell(book: entry.book).frame(width: 62)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text("接着读").font(.caption.weight(.bold))
                                            .foregroundStyle(Yueli.accent)
                                        Text(entry.book.title)
                                            .font(.system(size: 16, weight: .semibold, design: .serif))
                                            .foregroundStyle(Yueli.ink).lineLimit(1)
                                        Text(progressSummary(book: entry.book, progress: progress))
                                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "play.circle.fill")
                                        .font(.system(size: 30)).foregroundStyle(Yueli.accent)
                                }
                                .padding(14)
                            }
                        }
                    }
                    filterChips
                    if store.shelf.isEmpty {
                        emptyState
                    } else {
                        shelfGrid
                    }
                }
                .padding(18).padding(.bottom, 110)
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
                Text(store.shelf.isEmpty ? "书架还是空的" : "共 \(store.shelf.count) 本")
                    .font(.subheadline).foregroundStyle(Yueli.secondary)
            }
            Spacer()
            Menu {
                Button {
                    showImporter = true
                } label: {
                    Label("导入文件（EPUB/TXT/漫画/视频）", systemImage: "doc.badge.plus")
                }
                Button {
                    showStreamSheet = true
                } label: {
                    Label("添加 m3u8 链接", systemImage: "link.badge.plus")
                }
            } label: {
                Label("导入", systemImage: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Yueli.ink)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .yueliGlass(.capsule, interactive: true)
            }
            .disabled(importing)
        }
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
                        Label("m3u8 链接", systemImage: "link")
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
        let visible = store.shelf.filter { entry in
            guard let filter else { return true }
            // 电子书分类含在线小说与本地电子书，两者同属文字书。
            if filter == .ebook {
                return entry.book.mediaType == .ebook || entry.book.mediaType == .novel
            }
            return entry.book.mediaType == filter
        }
        return Group {
            if visible.isEmpty {
                GlassCard {
                    Text("这个分类下还没有书。")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3),
                          spacing: 16) {
                    ForEach(visible) { entry in
                        BookLink(book: entry.book) {
                            BookCell(book: entry.book)
                        }
                        .contextMenu {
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
                    let parsed = AppStore.parseSourcesDetailed(fromJSON: text)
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
                    TextField("https://…/index.m3u8", text: $urlString)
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
                    Text("m3u8 为在线流，播放需联网；支持倍速、全屏与续播。链接失效后需重新添加。")
                        .font(.caption).foregroundStyle(Yueli.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DawnBackground())
            .navigationTitle("添加 m3u8 链接")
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

struct CoverImageView: View {
    var book: Book

    var body: some View {
        Group {
            if let coverUrl = book.coverUrl, coverUrl.hasPrefix("file://"),
               let path = URL(string: coverUrl)?.path,
               let image = LocalImageLoader.image(atPath: path, maxPixel: 600) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let coverUrl = book.coverUrl, !coverUrl.isEmpty,
                      !coverUrl.hasPrefix("file://") {
                AsyncImage(url: URL(string: coverUrl)) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .aspectRatio(3 / 4, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            if LocalLibrary.isLocal(book) {
                Text("本地")
                    .font(.caption2.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Yueli.accent, in: Capsule())
                    .padding(6)
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Yueli.accent.opacity(0.75), Yueli.accent],
                           startPoint: .top, endPoint: .bottom)
            Text(book.title)
                .font(.system(size: 14, weight: .bold, design: .serif))
                .foregroundStyle(.white).padding(8)
                .multilineTextAlignment(.center)
        }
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
