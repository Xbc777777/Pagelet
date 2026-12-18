import SwiftUI

/// 搜索：流式聚合，先回先显，同书多源合并成一组可选版本，进度可取消。
/// 滚动性能：LazyVStack 只渲染可见行；行卡 Equatable（组数据不变不重绘）；
/// 行卡不用逐行液态玻璃（glassEffect 在长列表里逐行折射是掉帧主因），
/// 改纸面底 + 描边；封面走 CoverArt 小尺寸降采样 + 内存缓存；
/// 流式更新节流合并（≤4 次/秒），避免每个源回包就整表重排重绘。
struct SearchView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    /// 作为 Tab 呈现时由 RootView 传入（切回原 Tab）；sheet 呈现时为 nil，走 dismiss。
    var onClose: (() -> Void)? = nil
    @State private var keyword = ""
    @State private var update: AppStore.SearchUpdate?
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var history: [String] = Persistence.load([String].self, name: "searchHistory", fallback: [])

    private let hotGenres = ["玄幻", "都市", "仙侠", "历史", "科幻", "言情",
                             "悬疑", "武侠", "奇幻", "军事", "游戏", "轻小说"]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    HStack {
                        TextField("书名 / 作者", text: $keyword)
                            .glassField()
                            .submitLabel(.search)
                            .onSubmit { startSearch(keyword) }
                        Button("搜索") { startSearch(keyword) }
                            .systemGlassButton(prominent: true)
                            .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if searching, let update {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("已搜 \(update.doneSources)/\(update.totalSources) 个书源")
                                        .font(.subheadline)
                                    Spacer()
                                    Button("取消") { searchTask?.cancel(); searching = false }
                                        .font(.subheadline)
                                }
                                ProgressView(value: Double(update.doneSources),
                                             total: Double(max(update.totalSources, 1)))
                                    .tint(Yueli.accent)
                            }.padding(14)
                        }
                    }
                    if let update, !update.groups.isEmpty {
                        if update.finished && update.failedSources > 0 {
                            Text("有 \(update.failedSources) 个书源没响应，已用其余书源的结果")
                                .font(.footnote).foregroundStyle(Yueli.secondary)
                        }
                        ForEach(update.groups) { group in
                            SearchGroupCard(group: group,
                                            themeId: ThemePackStore.shared.current.id)
                                .equatable()
                        }
                    } else if let update, update.finished {
                        GlassCard {
                            Text(update.totalSources == 0
                                 ? "没有启用的书源，先到书源管理添加并启用。"
                                 : "没有搜到，换个关键词或检查书源登录状态。")
                                .font(.subheadline).foregroundStyle(Yueli.secondary)
                                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        if !history.isEmpty {
                            HStack {
                                Text("搜索历史").font(.headline)
                                Spacer()
                                Button("清空") {
                                    history = []
                                    Persistence.save(history, name: "searchHistory")
                                }.font(.subheadline)
                            }
                            FlowLayout(spacing: 8) {
                                ForEach(history, id: \.self) { word in
                                    chip(word) { keyword = word; startSearch(word) }
                                }
                            }
                        }
                        Text("热门题材").font(.headline)
                        FlowLayout(spacing: 8) {
                            ForEach(hotGenres, id: \.self) { word in
                                chip(word) { keyword = word; startSearch(word) }
                            }
                        }
                    }
                }
                .padding(18)
            }
            .background(DawnBackground())
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { close() }
                }
            }
        }
    }

    /// 关闭：Tab 态切回原 Tab（dismiss 对 Tab 无效，原来点了没反应）；
    /// sheet 态走 dismiss 回上一页。
    private func close() {
        searchTask?.cancel()
        searching = false
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func chip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .yueliGlass(.capsule, interactive: true)
                .foregroundStyle(Yueli.ink)
        }.buttonStyle(.plain)
    }

    private func startSearch(_ raw: String) {
        let word = raw.trimmingCharacters(in: .whitespaces)
        guard !word.isEmpty else { return }
        history.removeAll { $0 == word }
        history.insert(word, at: 0)
        history = Array(history.prefix(12))
        Persistence.save(history, name: "searchHistory")
        searchTask?.cancel()
        searching = true
        update = AppStore.SearchUpdate()
        searchTask = Task {
            // 节流：几百源陆续回包时若每次都赋值，整表每秒重排重绘几十次，
            // 滚动必卡。合并到最多每 250ms 应用一次最新结果，finished 立即应用。
            var pending: AppStore.SearchUpdate?
            var lastApplied = Date.distantPast
            for await next in store.searchStream(keyword: word) {
                if Task.isCancelled { break }
                pending = next
                if next.finished || Date().timeIntervalSince(lastApplied) >= 0.25 {
                    update = next
                    pending = nil
                    lastApplied = Date()
                    if next.finished { searching = false }
                }
            }
            if !Task.isCancelled, let pending {
                update = pending
                if pending.finished { searching = false }
            }
        }
    }
}

/// 搜索结果组行卡：Equatable，组内书目与主题不变时 SwiftUI 跳过重绘
/// （流式追加新组/进度变化不再连带已显示行全表重绘）。
/// 卡面用纸面底 + 描边，不用逐行液态玻璃；封面固定 56×75 小图降采样。
private struct SearchGroupCard: View, Equatable {
    var group: AppStore.SearchGroup
    var themeId: String

    static func == (lhs: SearchGroupCard, rhs: SearchGroupCard) -> Bool {
        lhs.themeId == rhs.themeId && lhs.group == rhs.group
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                if let first = group.books.first {
                    CoverArt(book: first, maxPixel: 180)
                        .frame(width: 56, height: 75)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title).font(.system(size: 16, weight: .semibold, design: .serif)).lineLimit(2)
                    Text(group.author).font(.subheadline).foregroundStyle(Yueli.secondary)
                    if group.books.count > 1 {
                        Text("\(group.books.count) 个来源").font(.caption).foregroundStyle(Yueli.accent)
                    }
                }
                Spacer(minLength: 0)
            }
            // 多源版本胶囊：点哪个进哪个源的详情
            FlowLayout(spacing: 8) {
                ForEach(group.books) { book in
                    NavigationLink { BookDetailView(book: book) } label: {
                        Text(book.sourceName.isEmpty ? "书源" : book.sourceName)
                            .font(.caption.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Yueli.accent.opacity(0.14), in: Capsule())
                            .foregroundStyle(Yueli.accent)
                    }.buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Yueli.paper, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(Yueli.border, lineWidth: 0.8))
    }
}
