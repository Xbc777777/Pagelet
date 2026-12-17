import SwiftUI

/// 搜索：流式聚合，先回先显，同书多源合并成一组可选版本，进度可取消。
struct SearchView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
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
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        TextField("书名 / 作者", text: $keyword)
                            .textFieldStyle(.roundedBorder)
                            .submitLabel(.search)
                            .onSubmit { startSearch(keyword) }
                        Button("搜索") { startSearch(keyword) }
                            .buttonStyle(.borderedProminent).tint(Yueli.accent)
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
                            groupCard(group)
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
                    Button("关闭") { searchTask?.cancel(); dismiss() }
                }
            }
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

    @ViewBuilder
    private func groupCard(_ group: AppStore.SearchGroup) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    if let first = group.books.first {
                        BookCell(book: first).frame(width: 56)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title).font(.system(size: 16, weight: .semibold, design: .serif)).lineLimit(2)
                        Text(group.author).font(.subheadline).foregroundStyle(Yueli.secondary)
                        if group.books.count > 1 {
                            Text("\(group.books.count) 个来源").font(.caption).foregroundStyle(Yueli.accent)
                        }
                    }
                    Spacer()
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
            }.padding(14)
        }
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
            for await next in store.searchStream(keyword: word) {
                if Task.isCancelled { break }
                update = next
                if next.finished { searching = false }
            }
        }
    }
}
