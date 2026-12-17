import SwiftUI
import UniformTypeIdentifiers
import UIKit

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
struct SourceImportView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    /// 外部打开文件 / 藏书误选书源时带入的文本，进页直接识别。
    var initialText: String?

    enum ProbeState: Equatable {
        case pending, probing
        case done(SourceCheckStatus, Int, String) // 状态 / 延迟 / 摘要
    }

    struct Item: Identifiable {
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
    @State private var message: String?
    @State private var showFilePicker = false
    @State private var fetchingLink = false
    @State private var probeTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if items.isEmpty { entrySection } else { previewSection }
                    if let message {
                        Text(message).font(.subheadline).foregroundStyle(Yueli.secondary)
                    }
                }
                .padding(18).padding(.bottom, 40)
            }
            .background(DawnBackground())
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
                if let initialText, items.isEmpty {
                    beginPreview(initialText)
                }
            }
        }
    }

    // MARK: 入口

    private var entrySection: some View {
        VStack(alignment: .leading, spacing: 14) {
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
                            .disabled(fetchingLink || linkText.trimmingCharacters(in: .whitespaces).isEmpty)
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
                    Button("识别") { beginPreview(inputText) }
                        .systemGlassButton(prominent: true)
                        .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(16)
            }
            Text("导入先进入识别页检测，由你勾选后再添加，不会直接入库。检测项在「书源管理-检测设置」里调。")
                .font(.footnote).foregroundStyle(Yueli.secondary)
        }
    }

    private func readFiles(_ urls: [URL]) {
        var texts: [String] = []
        var failures: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url),
               let text = TextDecoding.decode(data), !text.isEmpty {
                texts.append(text)
            } else {
                failures.append(url.lastPathComponent)
            }
        }
        if texts.isEmpty {
            message = "文件读取失败（\(failures.joined(separator: "、"))），请确认是书源 JSON 文件"
            return
        }
        // 多个文件合并识别：各自解析后拼数组文本统一走识别+检测。
        if texts.count == 1 {
            beginPreview(texts[0])
        } else {
            var all: [BookSource] = []
            var invalid = 0
            for text in texts {
                let parsed = AppStore.parseSourcesDetailed(fromJSON: text)
                all.append(contentsOf: parsed.sources)
                invalid += parsed.invalidCount
            }
            beginPreview(sources: all, invalid: invalid + failures.count, duplicates: 0)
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
            let (data, response) = try await URLSession.shared.data(for: request)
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

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            let checked = items.filter(\.checked).count
            let usable = items.filter {
                if case .done(.ok, _, _) = $0.state { return true }
                if case .done(.partial, _, _) = $0.state { return true }
                return false
            }.count
            Text("识别到 \(items.count) 个 · 已选 \(checked) 个 · 可用/部分可用 \(usable) 个")
                .font(.subheadline.weight(.semibold))
            if invalidCount > 0 || duplicateCount > 0 {
                Text("跳过 \(invalidCount) 条无效条目（缺书源名/地址）\(duplicateCount > 0 ? "，文件内重复 \(duplicateCount) 条" : "")")
                    .font(.footnote).foregroundStyle(Yueli.secondary)
            }
            if items.contains(where: \.alreadyAdded) {
                Toggle("已存在的书源覆盖更新（保留启用状态）", isOn: $updateExisting)
                    .font(.subheadline).tint(Yueli.accent)
            }
            if probing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在检测…").font(.subheadline).foregroundStyle(Yueli.secondary)
                    Spacer()
                    Button("停止检测") { probeTask?.cancel(); probing = false }
                        .font(.subheadline)
                }
            }
            ForEach($items) { $item in
                GlassCard {
                    HStack(spacing: 12) {
                        Button {
                            guard !item.alreadyAdded || updateExisting else { return }
                            item.checked.toggle()
                            item.touched = true
                        } label: {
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
                            Text(stateText(item.state)).font(.caption)
                                .foregroundStyle(stateColor(item.state)).lineLimit(3)
                        }
                        Spacer()
                    }.padding(14)
                }
            }
            HStack(spacing: 10) {
                Button("全选") { setChecked { !$0.alreadyAdded || updateExisting } }
                Button("全不选") { setChecked { _ in false } }
                Button("只选可用") {
                    setChecked { item in
                        guard !item.alreadyAdded || updateExisting else { return false }
                        if case .done(let status, _, _) = item.state {
                            return status == .ok || status == .partial
                        }
                        return false
                    }
                }
                Spacer()
                Button("重新检测") { startProbe() }.disabled(probing)
            }.font(.subheadline)
            HStack(spacing: 10) {
                Button("全部添加") {
                    add(items.filter { !$0.alreadyAdded || updateExisting }.map(\.source))
                }
                .systemGlassButton()
                Button("添加所选（\(checked)）") { add(items.filter(\.checked).map(\.source)) }
                    .systemGlassButton(prominent: true)
                    .disabled(checked == 0)
            }
            Button("返回重新导入") {
                probeTask?.cancel()
                items = []
                message = nil
            }.font(.subheadline)
        }
    }

    private func setChecked(_ rule: (Item) -> Bool) {
        for i in items.indices {
            items[i].checked = rule(items[i])
            items[i].touched = true
        }
    }

    private func stateText(_ state: ProbeState) -> String {
        switch state {
        case .pending: return "待检测"
        case .probing: return "检测中…"
        case .done(_, _, let summary): return summary
        }
    }

    private func stateColor(_ state: ProbeState) -> Color {
        switch state {
        case .done(.ok, _, _): return Yueli.accent
        case .done(.partial, _, _): return .orange
        case .done(.failed, _, _): return .red
        default: return Yueli.secondary
        }
    }

    private func beginPreview(_ text: String) {
        let parsed = AppStore.parseSourcesDetailed(fromJSON: text)
        guard !parsed.sources.isEmpty else {
            message = "没有识别到书源，请确认是 Legado 3.0 书源 JSON（单个或数组）"
            return
        }
        beginPreview(sources: parsed.sources,
                     invalid: parsed.invalidCount, duplicates: parsed.duplicateCount)
    }

    private func beginPreview(sources: [BookSource], invalid: Int, duplicates: Int) {
        message = nil
        invalidCount = invalid
        duplicateCount = duplicates
        var seen = Set<String>()
        items = sources.compactMap { source in
            if seen.contains(source.bookSourceUrl) { return nil }
            seen.insert(source.bookSourceUrl)
            let added = store.sources.contains { $0.bookSourceUrl == source.bookSourceUrl }
            return Item(source: source, alreadyAdded: added, checked: false)
        }
        startProbe()
    }

    private func startProbe() {
        probeTask?.cancel()
        probing = true
        for i in items.indices { items[i].state = .pending }
        let concurrency = max(1, min(store.checkConfig.concurrency, 16))
        probeTask = Task {
            var index = 0
            await withTaskGroup(of: (Int, AppStore.ProbeResult).self) { group in
                func enqueueNext() {
                    guard index < items.count else { return }
                    let i = index
                    index += 1
                    let source = items[i].source
                    items[i].state = .probing
                    group.addTask {
                        (i, await store.probeDetailed(source))
                    }
                }
                for _ in 0..<min(concurrency, items.count) { enqueueNext() }
                for await (i, result) in group {
                    if Task.isCancelled { break }
                    items[i].state = .done(result.status, result.latencyMs, result.summary)
                    if (result.status == .ok || result.status == .partial)
                        && (!items[i].alreadyAdded || updateExisting)
                        && !items[i].touched {
                        items[i].checked = true
                    }
                    enqueueNext()
                }
            }
            probing = false
        }
    }

    private func add(_ selected: [BookSource]) {
        probeTask?.cancel()
        // 把识别页检测结果一并写入，管理页立刻有状态点。
        var withResults = selected
        for i in withResults.indices {
            if let item = items.first(where: { $0.id == withResults[i].id }),
               case .done(let status, let ms, let summary) = item.state {
                withResults[i].lastCheckStatus = status
                withResults[i].lastCheckLatencyMs = ms
                withResults[i].lastCheckMessage = summary
                withResults[i].lastCheckAt = Date()
            }
        }
        _ = store.addSources(withResults, updateExisting: updateExisting)
        dismiss()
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
            VStack(alignment: .leading, spacing: 12) {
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
        var isPassword: Bool
        var defaultValue: String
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
                        Text("这个书源没有可渲染的登录表单。可能是网页登录型书源，引擎接入后在此完成；当前无法登录时，搜索/正文可能无结果。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                    } else {
                        ForEach(fields) { field in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(field.name).font(.subheadline.weight(.semibold))
                                Group {
                                    if field.isPassword {
                                        SecureField(field.name, text: binding(field.name))
                                    } else {
                                        TextField(field.name, text: binding(field.name))
                                            .autocorrectionDisabled()
                                            .textInputAutocapitalization(.never)
                                    }
                                }
                                .glassField()
                            }
                        }
                        ForEach(buttons) { button in
                            Button {
                                run(button)
                            } label: {
                                HStack {
                                    if running == button.name { ProgressView() }
                                    Text(button.name)
                                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                                }
                            }
                            .systemGlassButton(prominent: true)
                            .disabled(running != nil)
                        }
                        if buttons.isEmpty {
                            Button("登录") {
                                run(ActionButton(name: "登录", action: "login"))
                            }
                            .systemGlassButton(prominent: true)
                            .disabled(running != nil)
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
        // 先解析 rawJSON 里的 loginUi（静态表单不需要引擎）。
        if let data = source.rawJSON.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let loginUi = object["loginUi"] as? String,
           let uiData = loginUi.data(using: .utf8),
           let items = try? JSONSerialization.jsonObject(with: uiData) as? [[String: Any]] {
            apply(items: items)
        }
        if fields.isEmpty && buttons.isEmpty,
           let adapter = store.engine as? LegadoJvmEngineAdapter,
           let rows = try? await adapter.loginRows(source: source) {
            apply(items: rows)
        }
        loaded = true
    }

    private func apply(items: [[String: Any]]) {
        for item in items {
            let name = (item["name"] as? String) ?? ""
            guard !name.isEmpty else { continue }
            switch (item["type"] as? String) ?? "text" {
            case "button":
                buttons.append(ActionButton(
                    name: name,
                    action: (item["action"] as? String) ?? name))
            case "password":
                fields.append(Field(name: name, isPassword: true,
                                    defaultValue: (item["default"] as? String) ?? ""))
            default:
                fields.append(Field(name: name, isPassword: false,
                                    defaultValue: (item["default"] as? String) ?? ""))
            }
        }
        for field in fields where values[field.name] == nil {
            values[field.name] = field.defaultValue
        }
    }

    private func run(_ button: ActionButton) {
        guard let adapter = store.engine as? LegadoJvmEngineAdapter else {
            message = "引擎未接入，无法执行登录"
            return
        }
        running = button.name
        message = nil
        Task {
            do {
                try await adapter.loginAction(
                    source: source, action: button.action, values: values)
                message = "已执行「\(button.name)」。回到书源管理点「检测」确认是否登录成功。"
            } catch {
                message = "执行失败：\(AppStore.classify(error))"
            }
            running = nil
        }
    }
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
