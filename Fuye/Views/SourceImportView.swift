import SwiftUI
import UniformTypeIdentifiers
import UIKit
import WebKit

// MARK: - 小徽标（类型 / 分组 / 需登录 / 能力）

struct SourceBadge: View {
    var text: String
    var tint: Color = Yueli.accent
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
            .lineLimit(1)
    }
}

extension BookSource {
    @ViewBuilder var badges: some View {
        HStack(spacing: 5) {
            SourceBadge(text: mediaType.label)
            if isAggregate { SourceBadge(text: "聚合") }
            if needsLogin { SourceBadge(text: "需登录", tint: .orange) }
            if !group.isEmpty { SourceBadge(text: group, tint: Yueli.secondary) }
            if !hasSearch { SourceBadge(text: "无搜索", tint: Yueli.secondary) }
            if !hasExplore { SourceBadge(text: "无发现", tint: Yueli.secondary) }
        }
    }

    var checkStatusColor: Color {
        switch lastCheckStatus {
        case .ok: return Yueli.accent
        case .partial: return .orange
        case .failed: return .red
        case .unknown: return Yueli.secondary.opacity(0.5)
        }
    }

    var checkSummaryText: String? {
        guard lastCheckStatus != .unknown else { return nil }
        var parts = [lastCheckStatus.label]
        if let ms = lastCheckLatencyMs { parts.append("\(ms)ms") }
        if let message = lastCheckMessage, lastCheckStatus != .ok {
            parts.append(message)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 导入识别页

/// 书源导入识别页：链接 / JSON 粘贴 / 剪贴板 / 文件 → 解析 → 并发检测 → 勾选后添加，不直接入库。
///
/// 几百源不卡的四件事：
/// 1. 解析/读文件在后台任务做（parseSourcesAsync / detached 读文件），主线程只接结果；
/// 2. 列表 LazyVStack 懒加载，只建可见行；行视图 Equatable，未变的行不重绘；
/// 3. 检测结果攒批刷新（约每 0.3 秒或 24 条整表赋值一次），不再每条结果全表重绘；
/// 4. 已选/可用计数随批维护，不在每次渲染时 filter 全表。
/// 操作区（全选/全不选/只选可用/重新检测/添加）吸顶在列表前面，滚多远都能操作。
struct SourceImportView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    /// 外部打开文件 / 藏书误选书源时带入的文本，进页直接识别。
    var initialText: String?

    enum ProbeState: Equatable {
        case pending, probing
        case done(SourceCheckStatus, Int, String) // 状态 / 延迟 / 摘要
    }

    struct Item: Identifiable, Equatable {
        var id: String { source.bookSourceUrl }
        var source: BookSource
        var alreadyAdded: Bool
        var checked: Bool
        var touched: Bool = false
        var state: ProbeState = .pending
    }

    @State private var inputText = ""
    @State private var linkText = ""
    @State private var items: [Item] = []
    @State private var invalidCount = 0
    @State private var duplicateCount = 0
    @State private var updateExisting = false
    @State private var probing = false
    @State private var parsing = false
    @State private var message: String?
    @State private var showFilePicker = false
    @State private var fetchingLink = false
    @State private var probeTask: Task<Void, Never>?
    /// 随批维护的计数，渲染时直接读，不 filter 全表。
    @State private var checkedCount = 0
    @State private var usableCount = 0
    @State private var probedCount = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if items.isEmpty {
                        entrySection
                    } else {
                        previewHeader
                        ForEach(items) { item in
                            ImportItemRow(item: item, updateExisting: updateExisting) {
                                toggle(item.id)
                            }
                            .equatable()
                        }
                    }
                    if let message {
                        Text(message).font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                }
                .padding(18).padding(.bottom, 40)
            }
            .background(DawnBackground())
            .safeAreaInset(edge: .top, spacing: 0) {
                if !items.isEmpty { actionBar }
            }
            .navigationTitle("识别书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { probeTask?.cancel(); dismiss() }
                }
            }
            .sheet(isPresented: $showFilePicker) {
                DocumentPicker(allowsMultipleSelection: true) { urls in
                    showFilePicker = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        readFiles(urls)
                    }
                } onCancel: { showFilePicker = false }
                .ignoresSafeArea()
            }
            .task {
                if let initialText, items.isEmpty, !parsing {
                    beginPreview(initialText)
                }
            }
            .onDisappear { probeTask?.cancel() }
        }
    }

    // MARK: 顶部操作区（列表前面，吸顶）

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("识别到 \(items.count) 个 · 已选 \(checkedCount) · 可用/部分可用 \(usableCount)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Button("返回") {
                    probeTask?.cancel()
                    probing = false
                    items = []
                    message = nil
                }
                .font(.subheadline)
            }
            if probing {
                HStack(spacing: 8) {
                    ProgressView(value: Double(probedCount),
                                 total: Double(max(items.count, 1)))
                        .tint(Yueli.accent)
                    Text("检测中 \(probedCount)/\(items.count)")
                        .font(.caption).foregroundStyle(Yueli.secondary)
                        .fixedSize()
                    Button("停止") { probeTask?.cancel(); probing = false }
                        .font(.caption.weight(.semibold))
                }
            }
            HStack(spacing: 8) {
                actionChip("全选") { setChecked { !$0.alreadyAdded || updateExisting } }
                actionChip("全不选") { setChecked { _ in false } }
                actionChip("只选可用") {
                    setChecked { item in
                        guard !item.alreadyAdded || updateExisting else { return false }
                        if case .done(let status, _, _) = item.state {
                            return status == .ok || status == .partial
                        }
                        return false
                    }
                }
                actionChip("重新检测") { startProbe() }
                    .disabled(probing)
                Spacer()
            }
            HStack(spacing: 10) {
                Button("全部添加") {
                    add(items.filter { !$0.alreadyAdded || updateExisting })
                }
                .systemGlassButton()
                Button("添加所选（\(checkedCount)）") {
                    add(items.filter(\.checked))
                }
                .systemGlassButton(prominent: true)
                .disabled(checkedCount == 0)
                Spacer()
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Yueli.border).frame(height: 0.5)
        }
    }

    private func actionChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 13).padding(.vertical, 7)
            .yueliGlass(.capsule, interactive: true)
            .foregroundStyle(Yueli.ink)
            .buttonStyle(.plain)
    }

    private var previewHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if invalidCount > 0 || duplicateCount > 0 {
                Text("跳过 \(invalidCount) 条无效条目（缺书源名/地址）\(duplicateCount > 0 ? "，文件内重复 \(duplicateCount) 条" : "")")
                    .font(.footnote).foregroundStyle(Yueli.secondary)
            }
            if items.contains(where: \.alreadyAdded) {
                Toggle("已存在的书源覆盖更新（保留启用状态）", isOn: $updateExisting)
                    .font(.subheadline).tint(Yueli.accent)
            }
            Text("检测完成且可用的会自动勾选（手动改过的不会被覆盖）；操作按钮在顶部，列表可直接滚动。")
                .font(.footnote).foregroundStyle(Yueli.secondary)
        }
    }

    // MARK: 入口

    private var entrySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if parsing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在解析书源…").font(.subheadline).foregroundStyle(Yueli.secondary)
                }
            }
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("文件导入").font(.headline)
                    Text("选书源 JSON / TXT 文件，可多选。文件会先复制到应用内再识别，微信、网盘转存的文件也能选。")
                        .font(.footnote).foregroundStyle(Yueli.secondary)
                    Button {
                        showFilePicker = true
                    } label: {
                        Label("选择文件", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .systemGlassButton(prominent: true)
                    .disabled(parsing)
                }.padding(16)
            }
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("链接导入").font(.headline)
                    HStack {
                        TextField("书源 JSON 链接", text: $linkText)
                            .glassField()
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                        Button(fetchingLink ? "拉取中" : "识别") { Task { await fetchLink() } }
                            .systemGlassButton(prominent: true)
                            .disabled(fetchingLink || parsing
                                      || linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }.padding(16)
            }
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("JSON 粘贴导入").font(.headline)
                        Spacer()
                        Button("粘贴剪贴板") {
                            if let text = UIPasteboard.general.string, !text.isEmpty {
                                inputText = text
                                beginPreview(text)
                            } else {
                                message = "剪贴板里没有文本"
                            }
                        }.font(.subheadline)
                    }
                    TextEditor(text: $inputText)
                        .frame(height: 140)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Yueli.border))
                    Button(parsing ? "解析中…" : "识别") { beginPreview(inputText) }
                        .systemGlassButton(prominent: true)
                        .disabled(parsing
                                  || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(16)
            }
            Text("导入先进入识别页检测，由你勾选后再添加，不会直接入库。检测项在「书源管理-检测设置」里调。")
                .font(.footnote).foregroundStyle(Yueli.secondary)
        }
    }

    private func readFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !parsing else { return }
        parsing = true
        message = nil
        Task {
            // 读文件 + 解析都在后台：几百源的 JSON 可达数 MB，主线程读会冻住界面。
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> (AppStore.ParsedSources, [String]) in
                var merged = AppStore.ParsedSources()
                var failures: [String] = []
                var seen = Set<String>()
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url),
                          let text = TextDecoding.decode(data), !text.isEmpty else {
                        failures.append(url.lastPathComponent)
                        continue
                    }
                    let parsed = AppStore.parseSourcesDetailed(fromJSON: text)
                    merged.invalidCount += parsed.invalidCount
                    merged.duplicateCount += parsed.duplicateCount
                    for source in parsed.sources {
                        if seen.contains(source.bookSourceUrl) {
                            merged.duplicateCount += 1
                        } else {
                            seen.insert(source.bookSourceUrl)
                            merged.sources.append(source)
                        }
                    }
                }
                return (merged, failures)
            }.value
            parsing = false
            let (parsed, failures) = outcome
            guard !parsed.sources.isEmpty else {
                message = failures.isEmpty
                    ? "没有识别到书源，请确认是 Legado 3.0 书源 JSON（单个或数组）"
                    : "文件读取失败（\(failures.joined(separator: "、"))），请确认是书源 JSON 文件"
                return
            }
            beginPreview(sources: parsed.sources,
                         invalid: parsed.invalidCount + failures.count,
                         duplicates: parsed.duplicateCount)
        }
    }

    private func fetchLink() async {
        var link = linkText.trimmingCharacters(in: .whitespaces)
        // legado://import/... 形式的分享链接提取里面的真实地址。
        if link.lowercased().hasPrefix("legado://"),
           let range = link.range(of: "http") {
            link = String(link[range.lowerBound...])
                .removingPercentEncoding ?? link
        }
        guard let url = URL(string: link), url.host != nil else {
            message = "链接格式不对"; return
        }
        fetchingLink = true
        defer { fetchingLink = false }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.sourceSites.sourceData(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                message = "链接拉取失败：HTTP \(http.statusCode)"
                return
            }
            guard let text = TextDecoding.decode(data), !text.isEmpty else {
                message = "链接内容不是文本"; return
            }
            beginPreview(text)
        } catch {
            message = "链接拉取失败：\(AppStore.classify(error))"
        }
    }

    // MARK: 识别预览 + 检测

    private func toggle(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        guard !items[i].alreadyAdded || updateExisting else { return }
        items[i].checked.toggle()
        items[i].touched = true
        checkedCount += items[i].checked ? 1 : -1
    }

    private func setChecked(_ rule: (Item) -> Bool) {
        var next = items
        var count = 0
        for i in next.indices {
            next[i].checked = rule(next[i])
            next[i].touched = true
            if next[i].checked { count += 1 }
        }
        items = next
        checkedCount = count
    }

    private func beginPreview(_ text: String) {
        guard !parsing else { return }
        parsing = true
        message = nil
        Task {
            let parsed = await AppStore.parseSourcesAsync(fromJSON: text)
            parsing = false
            guard !parsed.sources.isEmpty else {
                message = "没有识别到书源，请确认是 Legado 3.0 书源 JSON（单个或数组）"
                return
            }
            beginPreview(sources: parsed.sources,
                         invalid: parsed.invalidCount, duplicates: parsed.duplicateCount)
        }
    }

    private func beginPreview(sources: [BookSource], invalid: Int, duplicates: Int) {
        message = nil
        invalidCount = invalid
        duplicateCount = duplicates
        // 已添加判定走集合，不逐条 contains 全表（几百×几百）。
        let existing = Set(store.sources.map(\.bookSourceUrl))
        var seen = Set<String>()
        seen.reserveCapacity(sources.count)
        items = sources.compactMap { source in
            guard seen.insert(source.bookSourceUrl).inserted else { return nil }
            return Item(source: source,
                        alreadyAdded: existing.contains(source.bookSourceUrl),
                        checked: false)
        }
        checkedCount = 0
        usableCount = 0
        probedCount = 0
        startProbe()
    }

    private func startProbe() {
        probeTask?.cancel()
        probing = true
        probedCount = 0
        usableCount = 0
        var reset = items
        for i in reset.indices { reset[i].state = .pending }
        items = reset
        let concurrency = max(1, min(store.checkConfig.concurrency, 16))
        probeTask = Task {
            var index = 0
            var pending: [(Int, AppStore.ProbeResult)] = []
            var lastFlush = Date()
            // 攒批落到 items：整表只赋值一次，未变行靠 Equatable 跳过重绘。
            func flush() {
                guard !pending.isEmpty else { return }
                var next = items
                var usable = usableCount
                var checked = checkedCount
                for (i, result) in pending where i < next.count {
                    next[i].state = .done(result.status, result.latencyMs, result.summary)
                    if result.status == .ok || result.status == .partial {
                        usable += 1
                        if (!next[i].alreadyAdded || updateExisting)
                            && !next[i].touched && !next[i].checked {
                            next[i].checked = true
                            checked += 1
                        }
                    }
                }
                pending.removeAll(keepingCapacity: true)
                items = next
                usableCount = usable
                checkedCount = checked
                lastFlush = Date()
            }
            var finished = 0
            await withTaskGroup(of: (Int, AppStore.ProbeResult).self) { group in
                func enqueueNext() {
                    guard index < items.count else { return }
                    let i = index
                    index += 1
                    let source = items[i].source
                    group.addTask {
                        (i, await store.probeDetailed(source))
                    }
                }
                for _ in 0..<min(concurrency, items.count) { enqueueNext() }
                for await result in group {
                    if Task.isCancelled { break }
                    pending.append(result)
                    finished += 1
                    if pending.count >= 24
                        || Date().timeIntervalSince(lastFlush) >= 0.3 {
                        probedCount = finished
                        flush()
                    }
                    enqueueNext()
                }
            }
            probedCount = finished
            flush()
            probing = false
        }
    }

    private func add(_ selected: [Item]) {
        probeTask?.cancel()
        probing = false
        // 把识别页检测结果一并写入，管理页立刻有状态点（字典回查，不逐条 first 全表扫）。
        let withResults = selected.map { item -> BookSource in
            var source = item.source
            if case .done(let status, let ms, let summary) = item.state {
                source.lastCheckStatus = status
                source.lastCheckLatencyMs = ms
                source.lastCheckMessage = summary
                source.lastCheckAt = Date()
            }
            return source
        }
        _ = store.addSources(withResults, updateExisting: updateExisting)
        dismiss()
    }
}

/// 识别列表行：Equatable，未变行在攒批刷新时跳过重绘（几百行时关键）。
private struct ImportItemRow: View, Equatable {
    var item: SourceImportView.Item
    var updateExisting: Bool
    var onToggle: () -> Void

    static func == (lhs: ImportItemRow, rhs: ImportItemRow) -> Bool {
        lhs.item == rhs.item && lhs.updateExisting == rhs.updateExisting
    }

    var body: some View {
        GlassCard {
            HStack(spacing: 12) {
                Button(action: onToggle) {
                    Image(systemName: item.alreadyAdded && !updateExisting
                          ? "checkmark.circle.fill"
                          : item.checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 20))
                        .foregroundStyle(item.alreadyAdded && !updateExisting
                                         ? Yueli.secondary : Yueli.accent)
                }.buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(item.source.bookSourceName)
                            .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        if item.alreadyAdded {
                            Text(updateExisting ? "已添加·将更新" : "已添加")
                                .font(.caption2).foregroundStyle(Yueli.secondary)
                        }
                    }
                    item.source.badges
                    Text(stateText).font(.caption)
                        .foregroundStyle(stateColor).lineLimit(3)
                }
                Spacer()
            }.padding(14)
        }
    }

    private var stateText: String {
        switch item.state {
        case .pending: return "待检测"
        case .probing: return "检测中…"
        case .done(_, _, let summary): return summary
        }
    }

    private var stateColor: Color {
        switch item.state {
        case .done(.ok, _, _): return Yueli.accent
        case .done(.partial, _, _): return .orange
        case .done(.failed, _, _): return .red
        default: return Yueli.secondary
        }
    }
}

// MARK: - 书源管理

/// 书源管理：搜索/筛选/分组、启停、设为当前、单源与批量检测、登录、
/// 编辑 JSON、导出、删除确认、检测配置入口。
struct SourcesView: View {
    @EnvironmentObject var store: AppStore
    @State private var showImport = false
    @State private var showCheckConfig = false
    @State private var searchText = ""
    @State private var filter: SourceFilter = .all
    @State private var loginSource: BookSource?
    @State private var editSource: BookSource?
    @State private var deleteSource: BookSource?
    @State private var exportText: String?
    @State private var checkingId: String?
    @State private var batchTask: Task<Void, Never>?

    enum SourceFilter: String, CaseIterable {
        case all = "全部", enabled = "启用", disabled = "停用"
        case login = "需登录", failed = "不可用"
        case novel = "小说", comic = "漫画", video = "视频", audio = "音频"
    }

    private var visible: [BookSource] {
        store.sources.filter { source in
            if !searchText.isEmpty,
               !source.bookSourceName.localizedCaseInsensitiveContains(searchText),
               !source.group.localizedCaseInsensitiveContains(searchText) {
                return false
            }
            switch filter {
            case .all: return true
            case .enabled: return source.enabled
            case .disabled: return !source.enabled
            case .login: return source.needsLogin
            case .failed: return source.lastCheckStatus == .failed
            case .novel: return source.mediaType == .novel || source.mediaType == .ebook
            case .comic: return source.mediaType == .comic
            case .video: return source.mediaType == .video
            case .audio: return source.mediaType == .audio
            }
        }
        .sorted {
            if $0.customOrder != $1.customOrder { return $0.customOrder < $1.customOrder }
            return $0.bookSourceName < $1.bookSourceName
        }
    }

    private var grouped: [(String, [BookSource])] {
        var order: [String] = []
        var map: [String: [BookSource]] = [:]
        for source in visible {
            let key = source.group.isEmpty ? "未分组" : source.group
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(source)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Button {
                    showImport = true
                } label: {
                    Label("添加书源", systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .systemGlassButton(prominent: true)

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Yueli.secondary)
                    TextField("搜书源名 / 分组", text: $searchText)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Yueli.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .glassField()

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(SourceFilter.allCases, id: \.self) { item in
                            Button(item.rawValue) { filter = item }
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 13).padding(.vertical, 7)
                                .yueliGlass(.capsule, tint: filter == item ? Yueli.accent : nil,
                                            interactive: true)
                                .foregroundStyle(filter == item ? .white : Yueli.ink)
                                .buttonStyle(.plain)
                        }
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        showCheckConfig = true
                    } label: {
                        Label("检测设置", systemImage: "slider.horizontal.3")
                    }
                    if store.isBatchChecking {
                        ProgressView()
                        Text("检测中 \(store.batchCheckDone)/\(store.batchCheckTotal)")
                            .font(.footnote).foregroundStyle(Yueli.secondary)
                        Button("停止") { batchTask?.cancel() }
                    } else {
                        Button {
                            batchTask = Task { await store.batchCheckSources() }
                        } label: {
                            Label("检测全部启用源", systemImage: "checkmark.shield")
                        }
                        .disabled(store.sources.filter(\.enabled).isEmpty)
                    }
                    Spacer()
                    Menu {
                        Button("全部启用") { store.setAllSourcesEnabled(true) }
                        Button("全部停用") { store.setAllSourcesEnabled(false) }
                        Button("导出全部书源 JSON") { exportText = store.exportSourcesJSON() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 18)).foregroundStyle(Yueli.ink)
                    }
                }
                .font(.subheadline)

                Text("检测：\(store.checkConfig.enabledSteps.joined(separator: "/")) · 关键词「\(store.checkConfig.keyword)」· \(store.checkConfig.concurrency) 并发 · \(Int(store.checkConfig.timeoutSeconds)) 秒超时")
                    .font(.footnote).foregroundStyle(Yueli.secondary)

                if store.sources.isEmpty {
                    GlassCard {
                        Text("还没有书源，点上面添加。导入先检测勾选，不直接入库。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if visible.isEmpty {
                    GlassCard {
                        Text("当前筛选下没有书源。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(grouped, id: \.0) { group, sources in
                    if grouped.count > 1 {
                        Text(group).font(.subheadline.weight(.bold))
                            .foregroundStyle(Yueli.secondary)
                            .padding(.top, 4)
                    }
                    ForEach(sources) { source in
                        sourceCard(source)
                    }
                }
            }
            .padding(18).padding(.bottom, 110)
        }
        .background(DawnBackground())
        .navigationTitle("书源管理")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImport) { SourceImportView().glassSheet() }
        .sheet(isPresented: $showCheckConfig) { SourceCheckConfigView().glassSheet() }
        .sheet(item: $loginSource) { source in SourceLoginView(source: source).glassSheet() }
        .sheet(item: $editSource) { source in SourceEditView(source: source).glassSheet() }
        .sheet(isPresented: Binding(get: { exportText != nil },
                                     set: { if !$0 { exportText = nil } })) {
            NavigationStack {
                ScrollView {
                    Text(exportText ?? "")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .navigationTitle("导出书源")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("复制") { UIPasteboard.general.string = exportText }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { exportText = nil }
                    }
                }
            }
        }
        .confirmationDialog(
            "删除书源「\(deleteSource?.bookSourceName ?? "")」？",
            isPresented: Binding(get: { deleteSource != nil },
                                 set: { if !$0 { deleteSource = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let source = deleteSource { store.deleteSource(source) }
                deleteSource = nil
            }
            Button("取消", role: .cancel) { deleteSource = nil }
        } message: {
            Text("藏书里用这个源的书不会被删，但将无法再拉取新章节。")
        }
    }

    private func sourceCard(_ source: BookSource) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(source.checkStatusColor).frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.bookSourceName)
                            .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        source.badges
                    }
                    Spacer()
                    if store.currentSource?.id == source.id {
                        Text("当前").font(.caption2.weight(.bold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Yueli.accent, in: Capsule()).foregroundStyle(.white)
                    }
                    Toggle("", isOn: Binding(
                        get: { source.enabled },
                        set: { store.setSourceEnabled(source, $0) }))
                        .labelsHidden().tint(Yueli.accent)
                }
                if checkingId == source.id {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.8)
                        Text("检测中…").font(.caption).foregroundStyle(Yueli.secondary)
                    }
                } else if let summary = source.checkSummaryText {
                    Text(summary).font(.caption)
                        .foregroundStyle(source.checkStatusColor).lineLimit(2)
                }
                HStack(spacing: 14) {
                    Button("设为当前") {
                        Task { await store.switchSource(source) }
                    }
                    .disabled(!source.enabled)
                    Button("检测") {
                        checkingId = source.id
                        Task {
                            _ = await store.probeAndRecord(source)
                            checkingId = nil
                        }
                    }
                    .disabled(checkingId != nil)
                    if source.needsLogin {
                        Button("登录") { loginSource = source }
                    }
                    Button("编辑") { editSource = source }
                    Spacer()
                    Button("删除", role: .destructive) { deleteSource = source }
                }.font(.subheadline)
            }.padding(14)
        }
        .opacity(source.enabled ? 1 : 0.55)
    }
}

// MARK: - 检测配置

struct SourceCheckConfigView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("检测参数") {
                    HStack {
                        Text("关键词")
                        Spacer()
                        TextField("搜索关键词", text: $store.checkConfig.keyword)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 160)
                    }
                    Stepper("单步超时 \(Int(store.checkConfig.timeoutSeconds)) 秒",
                            value: $store.checkConfig.timeoutSeconds, in: 3...60, step: 1)
                    Stepper("并发 \(store.checkConfig.concurrency)",
                            value: $store.checkConfig.concurrency, in: 1...16)
                }
                Section {
                    Toggle("域名", isOn: $store.checkConfig.checkDomain)
                    Toggle("搜索", isOn: $store.checkConfig.checkSearch)
                    Toggle("发现", isOn: $store.checkConfig.checkDiscover)
                    Toggle("详情", isOn: $store.checkConfig.checkInfo)
                    Toggle("目录", isOn: $store.checkConfig.checkToc)
                    Toggle("正文", isOn: $store.checkConfig.checkContent)
                } header: {
                    Text("检测项")
                } footer: {
                    Text("默认只测搜索求快；全开是端到端验证，能抓出「检测可用、实际不可用」的源，但慢。详情/目录/正文依赖搜索先拿到书。")
                }
                Section {
                    Button("恢复默认（只测搜索 · 8 并发 · 10 秒）") {
                        store.checkConfig = SourceCheckConfig()
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DawnBackground())
            .navigationTitle("检测设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 书源登录

/// 书源登录：按 loginUi 渲染表单（字段/按钮），按钮走引擎 source.login 执行。
/// loginUi 是 JS 生成时引擎 rows 兜底；引擎未接入如实提示，不假装登录成功。
struct SourceLoginView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var source: BookSource

    struct Field: Identifiable {
        var id: String { name }
        var name: String
        var label: String
        var type: String
        var isPassword: Bool
        var defaultValue: String
        var options: [String] = []
    }
    struct ActionButton: Identifiable {
        var id: String { name }
        var name: String
        var action: String
    }

    @State private var fields: [Field] = []
    @State private var buttons: [ActionButton] = []
    @State private var values: [String: String] = [:]
    @State private var message: String?
    @State private var running: String?
    @State private var loaded = false
    @State private var showWebLogin = false

    /// 纯 URL 型 loginUrl = 网页登录入口。
    private var webLoginURL: URL? {
        let raw = source.loginUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("http") else { return nil }
        return URL(string: raw)
    }

    @ViewBuilder
    private func fieldControl(_ field: Field) -> some View {
        switch field.type {
        case "toggle" where field.options.count == 2:
            Toggle(field.label, isOn: Binding(
                get: { (values[field.name] ?? field.defaultValue) == field.options[1] },
                set: { values[field.name] = $0 ? field.options[1] : field.options[0] }))
                .glassField()
        case "select" where !field.options.isEmpty:
            Picker(field.label, selection: binding(field.name)) {
                ForEach(field.options, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .pickerStyle(.menu)
            .glassField()
        default:
            Group {
                if field.isPassword {
                    SecureField(field.label, text: binding(field.name))
                } else {
                    TextField(field.label, text: binding(field.name))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
            }
            .glassField()
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(source.bookSourceName).font(.headline)
                    if !loaded {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("加载登录界面…").foregroundStyle(Yueli.secondary)
                        }
                    } else if fields.isEmpty && buttons.isEmpty {
                        if let webURL = webLoginURL {
                            Text("这个书源是网页登录型：在网页里登录后，cookie 会保存下来供搜索/正文使用。")
                                .font(.subheadline).foregroundStyle(Yueli.secondary)
                            Button("打开网页登录") { showWebLogin = true }
                                .systemGlassButton(prominent: true)
                                .sheet(isPresented: $showWebLogin) {
                                    SourceWebLoginView(url: webURL) {
                                        message = "网页 cookie 已保存。回到书源管理点「检测」确认是否登录成功。"
                                    }
                                }
                        } else {
                            Text("这个书源没有可渲染的登录表单，也没有网页登录地址。")
                                .font(.subheadline).foregroundStyle(Yueli.secondary)
                        }
                    } else {
                        ForEach(fields) { field in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(field.label).font(.subheadline.weight(.semibold))
                                fieldControl(field)
                            }
                        }
                        // 按钮紧凑胶囊网格，不一行一个大条。
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 96), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(buttons) { button in
                                Button {
                                    run(button)
                                } label: {
                                    HStack(spacing: 5) {
                                        if running == button.name {
                                            ProgressView().controlSize(.small)
                                        }
                                        Text(button.name)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 3)
                                }
                                .systemGlassButton(
                                    prominent: button.action.contains("login"))
                                .disabled(running != nil)
                            }
                            if buttons.isEmpty {
                                Button {
                                    run(ActionButton(name: "登录", action: "login"))
                                } label: {
                                    HStack(spacing: 5) {
                                        if running == "登录" {
                                            ProgressView().controlSize(.small)
                                        }
                                        Text("登录")
                                            .font(.subheadline.weight(.medium))
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 3)
                                }
                                .systemGlassButton(prominent: true)
                                .disabled(running != nil)
                            }
                        }
                    }
                    if let message {
                        Text(message).font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                    Text("账号密码只交给书源自己的登录脚本在本机执行，不上传到其他地方。")
                        .font(.footnote).foregroundStyle(Yueli.secondary)
                }
                .padding(18)
            }
            .background(DawnBackground())
            .navigationTitle("书源登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func binding(_ name: String) -> Binding<String> {
        Binding(get: { values[name] ?? "" }, set: { values[name] = $0 })
    }

    private func load() async {
        // 统一走适配器：容错解析 loginUi、JS 动态表单求值、已存值回填。
        if let adapter = store.engine as? SwiftSuiteEngineAdapter,
           let rows = try? await adapter.loginRows(source: source) {
            apply(items: rows)
        }
        loaded = true
    }

    private func apply(items: [[String: Any]]) {
        for item in items {
            let name = (item["name"] as? String) ?? ""
            guard !name.isEmpty else { continue }
            let type = (item["type"] as? String) ?? "text"
            if type == "button" {
                buttons.append(ActionButton(
                    name: name,
                    action: (item["action"] as? String) ?? "login"))
            } else {
                fields.append(Field(
                    name: name,
                    label: (item["label"] as? String) ?? name,
                    type: type,
                    isPassword: type == "password",
                    defaultValue: (item["default"] as? String) ?? "",
                    options: (item["chars"] as? [String]) ?? []))
                if let stored = item["value"] as? String {
                    values[name] = stored
                }
            }
        }
        for field in fields where values[field.name] == nil {
            values[field.name] = field.type == "select"
                ? (field.options.first ?? field.defaultValue)
                : field.defaultValue
        }
    }

    private func run(_ button: ActionButton) {
        guard let adapter = store.engine as? SwiftSuiteEngineAdapter else {
            message = "引擎不可用，无法执行登录"
            return
        }
        running = button.name
        message = nil
        Task {
            do {
                let toasts = try await adapter.loginAction(
                    source: source, action: button.action, values: values)
                message = toasts.isEmpty
                    ? "已执行「\(button.name)」。回到书源管理点「检测」确认是否登录成功。"
                    : toasts.joined(separator: "\n")
                // 登录态已变：发现分类/书单按新登录态重拉，不留未登录空结果。
                await store.invalidateDiscoverAndReload(source: source)
            } catch {
                message = "执行失败：\(AppStore.classify(error))"
            }
            running = nil
        }
    }
}

/// 网页登录型书源：WKWebView 打开 loginUrl，登录产生的 cookie
/// 回写共享 HTTPCookieStorage，搜索/正文请求直接带上。
struct SourceWebLoginView: View {
    @Environment(\.dismiss) private var dismiss
    var url: URL
    var onSaved: () -> Void

    var body: some View {
        NavigationStack {
            WebLoginPage(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("网页登录")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            Task {
                                await Self.syncCookies()
                                onSaved()
                                dismiss()
                            }
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                }
        }
    }

    private static func syncCookies() async {
        let cookies = await WKWebsiteDataStore.default()
            .httpCookieStore.allCookies()
        for cookie in cookies {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }
}

private struct WebLoginPage: UIViewRepresentable {
    var url: URL

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero)
        // 先把已有 cookie 灌进去，免得每次都重新登录。
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in HTTPCookieStorage.shared.cookies ?? [] {
            store.setCookie(cookie)
        }
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}

// MARK: - 编辑书源 JSON

struct SourceEditView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var source: BookSource
    @State private var text: String = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("直接编辑书源 JSON，保存时校验书源名与地址。改坏了可以重新导入覆盖。")
                    .font(.footnote).foregroundStyle(Yueli.secondary)
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Yueli.border))
                if let error {
                    Text(error).font(.subheadline)
                        .foregroundStyle(.red)
                }
            }
            .padding(18)
            .background(DawnBackground())
            .navigationTitle("编辑书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if store.updateSource(source, withJSON: text) {
                            dismiss()
                        } else {
                            error = "JSON 不合法或缺 bookSourceName / bookSourceUrl"
                        }
                    }
                }
            }
            .onAppear {
                if text.isEmpty {
                    // 美化显示原始 JSON。
                    if let data = source.rawJSON.data(using: .utf8),
                       let object = try? JSONSerialization.jsonObject(with: data),
                       let pretty = try? JSONSerialization.data(
                           withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                       let prettyText = String(data: pretty, encoding: .utf8) {
                        text = prettyText
                    } else {
                        text = source.rawJSON
                    }
                }
            }
        }
    }
}
