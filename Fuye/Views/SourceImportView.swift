import SwiftUI
import UniformTypeIdentifiers

/// 书源导入识别页：链接 / JSON 粘贴 / 文件 → 解析 → 并发检测 → 勾选后添加，不直接入库。
struct SourceImportView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    enum ProbeState: Equatable {
        case pending, probing
        case ok(Int)          // 延迟 ms
        case failed(String)
    }

    struct Item: Identifiable {
        var id: String { source.bookSourceUrl }
        var source: BookSource
        var alreadyAdded: Bool
        var checked: Bool
        var touched: Bool = false   // 用户手动改过勾选后，检测结果不再自动勾
        var state: ProbeState = .pending
    }

    @State private var inputText = ""
    @State private var linkText = ""
    @State private var items: [Item] = []
    @State private var probing = false
    @State private var message: String?
    @State private var showFilePicker = false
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
                .padding(18)
            }
            .background(DawnBackground())
            .navigationTitle("识别书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { probeTask?.cancel(); dismiss() }
                }
            }
            .fileImporter(isPresented: $showFilePicker,
                          allowedContentTypes: [.json, .plainText]) { result in
                if case .success(let url) = result,
                   url.startAccessingSecurityScopedResource() {
                    defer { url.stopAccessingSecurityScopedResource() }
                    if let text = try? String(contentsOf: url, encoding: .utf8) {
                        beginPreview(text)
                    } else {
                        message = "文件读取失败，请确认是书源 JSON 文件"
                    }
                }
            }
        }
    }

    // MARK: 入口：链接 / 粘贴 / 文件

    private var entrySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("链接导入").font(.headline)
                    HStack {
                        TextField("书源 JSON 链接", text: $linkText)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button("识别") { Task { await fetchLink() } }
                            .buttonStyle(.borderedProminent).tint(Yueli.accent)
                            .disabled(linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }.padding(16)
            }
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("JSON 粘贴导入").font(.headline)
                    TextEditor(text: $inputText)
                        .frame(height: 140)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Yueli.border))
                    Button("识别") { beginPreview(inputText) }
                        .buttonStyle(.borderedProminent).tint(Yueli.accent)
                        .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(16)
            }
            Button {
                showFilePicker = true
            } label: {
                Label("文件导入（.json / .txt）", systemImage: "doc.badge.plus")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.bordered).tint(Yueli.accent)
            Text("导入先进入识别页检测，由你勾选后再添加，不会直接入库。")
                .font(.footnote).foregroundStyle(Yueli.secondary)
        }
    }

    private func fetchLink() async {
        let link = linkText.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: link) else { message = "链接格式不对"; return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let text = String(data: data, encoding: .utf8) else {
                message = "链接内容不是文本"; return
            }
            beginPreview(text)
        } catch {
            message = "链接拉取失败：\(error.localizedDescription)"
        }
    }

    // MARK: 识别预览 + 检测

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            let checked = items.filter(\.checked).count
            let usable = items.filter { if case .ok = $0.state { return true }; return false }.count
            Text("识别到 \(items.count) 个 · 已选 \(checked) 个 · 可用 \(usable) 个")
                .font(.subheadline.weight(.semibold))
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
                            guard !item.alreadyAdded else { return }
                            item.checked.toggle()
                            item.touched = true
                        } label: {
                            Image(systemName: item.alreadyAdded ? "checkmark.circle.fill"
                                  : item.checked ? "checkmark.square.fill" : "square")
                                .font(.system(size: 20))
                                .foregroundStyle(item.alreadyAdded ? Yueli.secondary : Yueli.accent)
                        }.buttonStyle(.plain)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.source.bookSourceName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                                Text(item.source.mediaType.label)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Yueli.accent.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Yueli.accent)
                                if item.alreadyAdded {
                                    Text("已添加").font(.caption2).foregroundStyle(Yueli.secondary)
                                }
                            }
                            Text(stateText(item.state)).font(.caption).foregroundStyle(stateColor(item.state))
                                .lineLimit(2)
                        }
                        Spacer()
                    }.padding(14)
                }
            }
            HStack(spacing: 10) {
                Button("全选") { setChecked { !$0.alreadyAdded } }
                Button("全不选") { setChecked { _ in false } }
                Button("只选可用") {
                    setChecked { item in
                        if case .ok = item.state { return !item.alreadyAdded }
                        return false
                    }
                }
                Spacer()
                Button("重新检测") { startProbe() }.disabled(probing)
            }.font(.subheadline)
            HStack(spacing: 10) {
                Button("全部添加") { add(items.filter { !$0.alreadyAdded }.map(\.source)) }
                    .buttonStyle(.bordered).tint(Yueli.accent)
                Button("添加所选（\(checked)）") { add(items.filter(\.checked).map(\.source)) }
                    .buttonStyle(.borderedProminent).tint(Yueli.accent)
                    .disabled(checked == 0)
            }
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
        case .ok(let ms): return "可用 · \(ms)ms"
        case .failed(let reason): return "失败 · \(reason)"
        }
    }

    private func stateColor(_ state: ProbeState) -> Color {
        switch state {
        case .ok: return Yueli.accent
        case .failed: return Color(red: 0.85, green: 0.23, blue: 0.24)
        default: return Yueli.secondary
        }
    }

    private func beginPreview(_ text: String) {
        let parsed = AppStore.parseSources(fromJSON: text)
        guard !parsed.isEmpty else {
            message = "没有识别到书源，请确认是 Legado 3.0 书源 JSON"
            return
        }
        message = nil
        items = parsed.map { source in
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
            await withTaskGroup(of: (Int, Bool, Int, String?).self) { group in
                func enqueueNext() {
                    guard index < items.count else { return }
                    let i = index
                    index += 1
                    let source = items[i].source
                    items[i].state = .probing
                    group.addTask {
                        let r = await store.probe(source)
                        return (i, r.ok, r.latencyMs, r.error)
                    }
                }
                for _ in 0..<min(concurrency, items.count) { enqueueNext() }
                for await (i, ok, ms, error) in group {
                    if Task.isCancelled { break }
                    items[i].state = ok ? .ok(ms) : .failed(error ?? "检测失败")
                    if ok && !items[i].alreadyAdded && !items[i].touched {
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
        let result = store.addSources(selected)
        message = "已添加 \(result.added) 个，跳过 \(result.skipped) 个已存在的"
        dismiss()
    }
}

/// 书源管理：启停 / 设为当前 / 删除 / 导入入口 / 检测配置摘要。
struct SourcesView: View {
    @EnvironmentObject var store: AppStore
    @State private var showImport = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    showImport = true
                } label: {
                    Label("添加书源", systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).tint(Yueli.accent)

                Text("检测设置 · 关键词「\(store.checkConfig.keyword)」· \(store.checkConfig.concurrency) 并发 · \(Int(store.checkConfig.timeoutSeconds)) 秒超时")
                    .font(.footnote).foregroundStyle(Yueli.secondary)

                if store.sources.isEmpty {
                    GlassCard {
                        Text("还没有书源，点上面添加。导入先检测勾选，不直接入库。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(store.sources) { source in
                    GlassCard {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(source.bookSourceName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                                    Text(source.mediaType.label).font(.caption).foregroundStyle(Yueli.secondary)
                                }
                                Spacer()
                                if store.currentSource?.id == source.id {
                                    Text("当前").font(.caption2.weight(.bold))
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(Yueli.accent, in: Capsule()).foregroundStyle(.white)
                                }
                                Toggle("", isOn: Binding(
                                    get: { source.enabled },
                                    set: { on in
                                        if let i = store.sources.firstIndex(where: { $0.id == source.id }) {
                                            store.sources[i].enabled = on
                                        }
                                    }))
                                    .labelsHidden().tint(Yueli.accent)
                            }
                            HStack(spacing: 14) {
                                Button("设为当前") { store.currentSourceUrl = source.bookSourceUrl }
                                Button("删除", role: .destructive) {
                                    store.sources.removeAll { $0.id == source.id }
                                }
                                Spacer()
                            }.font(.subheadline)
                        }.padding(14)
                    }
                }
            }
            .padding(18).padding(.bottom, 40)
        }
        .background(DawnBackground())
        .navigationTitle("书源管理")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImport) { SourceImportView() }
    }
}
