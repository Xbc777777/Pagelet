import SwiftUI

// MARK: - 首页小组件（布局持久化 + 真实数据，无数据就空状态不造假）
//
// 组件：为你推荐 / 追更 / 今日目标 / 阅读统计 / 今日一句 / 随机一本 /
// 阅读足迹 / 连读火焰。接着读不在首页（在藏书页）。
// 数据来源：藏书与进度（AppStore.shelf）、本地书真实章节（今日一句）、
// 本地阅读活动记录（ReadingActivityStore，由本地文本/漫画/视频阅读页写入）。
// 书源引擎未接入前，为你推荐与追更的新章检查如实标注，不编造书单/更新。

enum HomeWidgetKind: String, Codable, CaseIterable, Hashable {
    case recommend
    case updates
    case dailyGoal
    case streak
    case dailySentence
    case randomBook
    case stats
    case footprint

    var title: String {
        switch self {
        case .recommend: return "为你推荐"
        case .updates: return "追更"
        case .dailyGoal: return "今日目标"
        case .streak: return "连读火焰"
        case .dailySentence: return "今日一句"
        case .randomBook: return "随机一本"
        case .stats: return "阅读统计"
        case .footprint: return "阅读足迹"
        }
    }

    var icon: String {
        switch self {
        case .recommend: return "sparkles"
        case .updates: return "arrow.triangle.2.circlepath"
        case .dailyGoal: return "target"
        case .streak: return "flame.fill"
        case .dailySentence: return "quote.opening"
        case .randomBook: return "shuffle"
        case .stats: return "chart.bar.fill"
        case .footprint: return "shoeprints.fill"
        }
    }

    var defaultSize: HomeWidgetSize {
        switch self {
        case .recommend, .updates, .dailySentence, .footprint: return .large
        case .dailyGoal, .streak, .randomBook, .stats: return .small
        }
    }
}

enum HomeWidgetSize: String, Codable, Hashable {
    case small
    case large
    var label: String { self == .small ? "小" : "大" }
}

struct HomeWidgetItem: Codable, Hashable, Identifiable {
    var kind: HomeWidgetKind
    var size: HomeWidgetSize
    var id: String { kind.rawValue }
}

struct HomeLayout: Codable, Equatable {
    var items: [HomeWidgetItem]
    var dailyGoalMinutes: Int = 30

    static var `default`: HomeLayout {
        HomeLayout(items: HomeWidgetKind.allCases.map {
            HomeWidgetItem(kind: $0, size: $0.defaultSize)
        })
    }
}

enum HomeLayoutStore {
    static func load() -> HomeLayout {
        let layout = Persistence.load(HomeLayout.self, name: "homeWidgets", fallback: .default)
        // 去重并丢弃未知项（旧版本数据兼容），目标分钟数夹在合理区间。
        var seen: Set<HomeWidgetKind> = []
        var items: [HomeWidgetItem] = []
        for item in layout.items where !seen.contains(item.kind) {
            seen.insert(item.kind)
            items.append(item)
        }
        return HomeLayout(
            items: items,
            dailyGoalMinutes: min(max(layout.dailyGoalMinutes, 5), 240))
    }

    static func save(_ layout: HomeLayout) {
        Persistence.save(layout, name: "homeWidgets")
    }
}

// MARK: - 阅读活动记录（真实会话时长/页数）

struct ActivityRecord: Codable, Hashable {
    var seconds: Double = 0
    var pages: Int = 0
}

enum ReadingActivityStore {
    static func load() -> [String: ActivityRecord] {
        Persistence.load([String: ActivityRecord].self, name: "readingActivity", fallback: [:])
    }

    /// 本地文本/漫画/视频阅读页离开时写入真实会话时长；过短的打开不计。
    static func record(seconds: Double, pages: Int, date: Date = Date()) {
        guard seconds >= 10 || pages > 0 else { return }
        var all = load()
        let key = dayKey(for: date)
        var entry = all[key] ?? ActivityRecord()
        entry.seconds += max(seconds, 0)
        entry.pages += max(pages, 0)
        all[key] = entry
        Persistence.save(all, name: "readingActivity")
    }

    static func dayKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func seconds(on date: Date, in activity: [String: ActivityRecord]) -> Double {
        activity[dayKey(for: date)]?.seconds ?? 0
    }

    /// 活跃日 = 有活动记录的日子 + 藏书进度最后阅读日（书源阅读页暂未写活动记录，
    /// 用真实进度日期补齐，不编造）。
    static func activeDayKeys(activity: [String: ActivityRecord], shelf: [ShelfEntry]) -> Set<String> {
        var keys = Set(activity.filter { $0.value.seconds > 0 || $0.value.pages > 0 }.keys)
        for entry in shelf {
            if let progress = entry.progress {
                keys.insert(dayKey(for: progress.lastReadAt))
            }
        }
        return keys
    }

    /// 连读天数：从今天（今天没读则从昨天）往前连续活跃的天数。
    static func streak(activity: [String: ActivityRecord], shelf: [ShelfEntry]) -> Int {
        let keys = activeDayKeys(activity: activity, shelf: shelf)
        guard !keys.isEmpty else { return 0 }
        let calendar = Calendar.current
        var cursor = calendar.startOfDay(for: Date())
        if !keys.contains(dayKey(for: cursor)) {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: cursor),
                  keys.contains(dayKey(for: yesterday)) else { return 0 }
            cursor = yesterday
        }
        var count = 0
        while keys.contains(dayKey(for: cursor)), count < 3650 {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }
        return count
    }
}

// MARK: - 组件卡片外壳

struct HomeWidgetCard: View {
    @Binding var layout: HomeLayout
    var item: HomeWidgetItem
    var editing: Bool

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: item.kind.icon)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(item.kind == .streak
                            ? Color(red: 0.91, green: 0.42, blue: 0.17)
                            : Yueli.accent)
                    Text(item.kind.title)
                        .font(.system(size: 14, weight: .bold, design: .serif))
                        .foregroundStyle(Yueli.ink)
                    Spacer()
                    if editing {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Yueli.secondary)
                    }
                }
                content
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity,
               minHeight: item.size == .small ? 142 : 158,
               maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .recommend:
            RecommendWidget(size: item.size)
        case .updates:
            UpdatesWidget(size: item.size)
        case .dailyGoal:
            DailyGoalWidget(size: item.size, layout: $layout)
        case .streak:
            StreakWidget(size: item.size)
        case .dailySentence:
            DailySentenceWidget(size: item.size)
        case .randomBook:
            RandomBookWidget(size: item.size)
        case .stats:
            StatsWidget(size: item.size)
        case .footprint:
            FootprintWidget(size: item.size)
        }
    }
}

struct WidgetEmptyState: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.subheadline).foregroundStyle(Yueli.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

func relativeDayText(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "今天" }
    if calendar.isDateInYesterday(date) { return "昨天" }
    let days = calendar.dateComponents(
        [.day], from: calendar.startOfDay(for: date),
        to: calendar.startOfDay(for: Date())).day ?? 0
    if days > 0, days < 30 { return "\(days) 天前" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "M月d日"
    return formatter.string(from: date)
}

func minutesText(_ seconds: Double) -> String {
    let minutes = Int(seconds / 60)
    if minutes < 1 { return seconds > 0 ? "不到 1 分钟" : "0 分钟" }
    if minutes < 60 { return "\(minutes) 分钟" }
    return String(format: "%.1f 小时", Double(minutes) / 60)
}

// MARK: - 为你推荐（启用源真随机抽 10 本，排除藏书已有）

struct RecommendWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize
    @State private var books: [Book] = []
    @State private var loading = false
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.sources.filter(\.enabled).isEmpty {
                WidgetEmptyState(text: "还没有启用的书源。到「我的」添加书源后，推荐会从启用书源随机抽 10 本（排除藏书已有）。")
            } else if loading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在从启用书源随机抽书…")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                }
            } else if books.isEmpty {
                WidgetEmptyState(text: loaded
                    ? "这次没抽到书，书源可能需要登录或暂时连不上。"
                    : "点刷新从启用书源随机抽 10 本。")
                Button("抽一批") { Task { await load() } }
                    .systemGlassButton(prominent: true)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(books) { book in
                            BookLink(book: book) {
                                BookCell(book: book).frame(width: 76)
                            }
                        }
                    }
                }
                Button {
                    Task { await load() }
                } label: {
                    Label("换一批", systemImage: "shuffle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Yueli.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .task {
            if !loaded, !store.sources.filter(\.enabled).isEmpty {
                await load()
            }
        }
    }

    private func load() async {
        loading = true
        books = await store.randomBooks(count: 10)
        loading = false
        loaded = true
    }
}

// MARK: - 追更（只展示书源已返回的真实最新章信息）

struct UpdatesWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize

    var body: some View {
        let entries = sortedEntries
        if entries.isEmpty {
            WidgetEmptyState(text: store.shelf.isEmpty
                ? "藏书是空的。加入在追的书后，这里显示最新章与读至进度。"
                : "暂无更新信息。书源引擎未接入，无法主动检查新章；有真实最新章数据时会在这里显示。")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(entries.prefix(size == .large ? 4 : 2))) { entry in
                    BookLink(book: entry.book) {
                        HStack(spacing: 10) {
                            CoverImageView(book: entry.book).frame(width: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.book.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Yueli.ink).lineLimit(1)
                                if let latest = entry.book.latestChapter, !latest.isEmpty {
                                    Text("最新：\(latest)")
                                        .font(.caption).foregroundStyle(Yueli.accent).lineLimit(1)
                                }
                                if let progress = entry.progress {
                                    Text(progressSummary(book: entry.book, progress: progress))
                                        .font(.caption).foregroundStyle(Yueli.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            if let updateTime = entry.book.updateTime, !updateTime.isEmpty {
                                Text(updateTime).font(.caption2).foregroundStyle(Yueli.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    private var sortedEntries: [ShelfEntry] {
        store.shelf
            .filter { entry in
                if let latest = entry.book.latestChapter, !latest.isEmpty { return true }
                return entry.progress != nil
            }
            .sorted { a, b in
                let aDate = a.progress?.lastReadAt ?? a.addedAt
                let bDate = b.progress?.lastReadAt ?? b.addedAt
                return aDate > bDate
            }
    }
}

// MARK: - 今日目标

struct DailyGoalWidget: View {
    var size: HomeWidgetSize
    @Binding var layout: HomeLayout

    var body: some View {
        let activity = ReadingActivityStore.load()
        let todaySeconds = ReadingActivityStore.seconds(on: Date(), in: activity)
        let goalSeconds = Double(layout.dailyGoalMinutes * 60)
        let ratio = goalSeconds > 0 ? min(todaySeconds / goalSeconds, 1) : 0
        HStack(spacing: 14) {
            ZStack {
                Circle().stroke(Yueli.accent.opacity(0.18), lineWidth: 8)
                Circle()
                    .trim(from: 0, to: ratio)
                    .stroke(Yueli.accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(ratio * 100))%")
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(Yueli.ink)
                    .monospacedDigit()
            }
            .frame(width: 68, height: 68)
            VStack(alignment: .leading, spacing: 5) {
                Text("今日 \(minutesText(todaySeconds))")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Yueli.ink)
                Text("目标 \(layout.dailyGoalMinutes) 分钟")
                    .font(.caption).foregroundStyle(Yueli.secondary)
                if ratio >= 1 {
                    Text("今日目标已达成")
                        .font(.caption.weight(.bold)).foregroundStyle(Yueli.accent)
                }
                HStack(spacing: 8) {
                    goalButton("minus") {
                        layout.dailyGoalMinutes = max(5, layout.dailyGoalMinutes - 5)
                    }
                    goalButton("plus") {
                        layout.dailyGoalMinutes = min(240, layout.dailyGoalMinutes + 5)
                    }
                }
            }
            if size == .large { Spacer() }
        }
        if size == .large {
            Text("时长仅统计本地书 / 漫画 / 视频会话。")
                .font(.caption2).foregroundStyle(Yueli.secondary)
        }
    }

    private func goalButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .frame(width: 26, height: 26)
                .background(Yueli.accent.opacity(0.14), in: Circle())
                .foregroundStyle(Yueli.accent)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 连读火焰

struct StreakWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize

    var body: some View {
        let activity = ReadingActivityStore.load()
        let streak = ReadingActivityStore.streak(activity: activity, shelf: store.shelf)
        let activeKeys = ReadingActivityStore.activeDayKeys(activity: activity, shelf: store.shelf)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "flame.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(streak > 0
                        ? Color(red: 0.91, green: 0.42, blue: 0.17)
                        : Color.gray.opacity(0.35))
                Text("\(streak)")
                    .font(.system(size: 28, weight: .bold, design: .serif))
                    .foregroundStyle(Yueli.ink).monospacedDigit()
                Text("天").font(.subheadline).foregroundStyle(Yueli.secondary)
            }
            Text(streak > 0 ? "连续阅读中，别断火" : "今天读一点，点亮火焰")
                .font(.caption).foregroundStyle(Yueli.secondary)
            HStack(spacing: 6) {
                ForEach(Array(lastSevenDays.enumerated()), id: \.offset) { _, day in
                    VStack(spacing: 3) {
                        Circle()
                            .fill(activeKeys.contains(day.key)
                                ? Color(red: 0.91, green: 0.42, blue: 0.17)
                                : Color.gray.opacity(0.22))
                            .frame(width: 10, height: 10)
                        Text(day.label).font(.caption2).foregroundStyle(Yueli.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var lastSevenDays: [(key: String, label: String)] {
        let calendar = Calendar.current
        let labels = ["日", "一", "二", "三", "四", "五", "六"]
        return (0..<7).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: Date()) else {
                return nil
            }
            let weekday = calendar.component(.weekday, from: date)
            return (ReadingActivityStore.dayKey(for: date), labels[weekday - 1])
        }
    }
}

// MARK: - 今日一句（藏书真实句子）

struct DailySentenceWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize
    @State private var refreshCount = 0
    @State private var sentence: DailySentence?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sentence {
                Text(sentence.text)
                    .font(.system(size: size == .large ? 16 : 14, design: .serif))
                    .foregroundStyle(Yueli.ink)
                    .lineSpacing(5)
                    .lineLimit(size == .large ? 4 : 3)
                HStack(spacing: 8) {
                    if let book = store.shelf.first(where: { $0.id == sentence.bookId })?.book {
                        BookLink(book: book) {
                            Text("《\(sentence.bookTitle)》")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Yueli.accent).lineLimit(1)
                        }
                    } else {
                        Text("《\(sentence.bookTitle)》")
                            .font(.caption).foregroundStyle(Yueli.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button {
                        refreshCount += 1
                    } label: {
                        Label("换一句", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold)).foregroundStyle(Yueli.accent)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                WidgetEmptyState(text: "导入本地 TXT / EPUB 后，每天从藏书正文里抽一句真实的话。")
            }
        }
        .task(id: refreshCount) {
            let daySeed = Int(Date().timeIntervalSince1970 / 86400)
            let seed = daySeed * 31 + refreshCount * 101
            sentence = await Task.detached(priority: .utility) {
                LocalLibrary.sentence(seed: seed)
            }.value
        }
    }
}

// MARK: - 随机一本

struct RandomBookWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize
    @State private var pickedId: String?

    var body: some View {
        if store.shelf.isEmpty {
            WidgetEmptyState(text: "藏书是空的。先去发现页找书或导入本地文件，再来随机翻一本。")
        } else if let book = pickedBook {
            HStack(spacing: 12) {
                BookLink(book: book) {
                    HStack(spacing: 12) {
                        CoverImageView(book: book).frame(width: size == .large ? 58 : 46)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(book.title)
                                .font(.system(size: 15, weight: .semibold, design: .serif))
                                .foregroundStyle(Yueli.ink).lineLimit(2)
                            if !book.author.isEmpty {
                                Text(book.author).font(.caption)
                                    .foregroundStyle(Yueli.secondary).lineLimit(1)
                            }
                            Text(book.mediaType.label).font(.caption2.weight(.bold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Yueli.accent.opacity(0.14), in: Capsule())
                                .foregroundStyle(Yueli.accent)
                        }
                    }
                }
                Spacer()
                Button {
                    pickRandom(excluding: book.id)
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Yueli.accent.opacity(0.14), in: Circle())
                        .foregroundStyle(Yueli.accent)
                }
                .buttonStyle(.plain)
            }
            .onAppear {
                if pickedId == nil {
                    pickRandom(excluding: nil)
                }
            }
        }
    }

    private var pickedBook: Book? {
        if let pickedId, let entry = store.shelf.first(where: { $0.id == pickedId }) {
            return entry.book
        }
        return store.shelf.first?.book
    }

    private func pickRandom(excluding currentId: String?) {
        let candidates = store.shelf.filter { $0.id != currentId }
        pickedId = (candidates.randomElement() ?? store.shelf.first)?.id
    }
}

// MARK: - 阅读统计

struct StatsWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize

    var body: some View {
        let activity = ReadingActivityStore.load()
        let totalSeconds = activity.values.reduce(0) { $0 + $1.seconds }
        let readingCount = store.shelf.filter { $0.progress != nil }.count
        let chaptersRead = store.shelf.reduce(0) { sum, entry in
            sum + (entry.progress.map { $0.chapterIndex + 1 } ?? 0)
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                statCell(value: "\(store.shelf.count)", label: "藏书")
                statCell(value: "\(readingCount)", label: "在读")
                if size == .large {
                    statCell(value: "\(chaptersRead)", label: "读至章节")
                    statCell(value: minutesText(totalSeconds), label: "本地时长")
                }
            }
            if size == .small {
                Text("本地阅读时长 \(minutesText(totalSeconds))")
                    .font(.caption).foregroundStyle(Yueli.secondary)
            } else {
                lastSevenDaysBars(activity: activity)
                Text("时长仅统计本地书 / 漫画 / 视频会话；书源阅读页接入活动记录后会一并计入。")
                    .font(.caption2).foregroundStyle(Yueli.secondary)
            }
        }
    }

    private func statCell(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 19, weight: .bold, design: .serif))
                .foregroundStyle(Yueli.ink).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption).foregroundStyle(Yueli.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func lastSevenDaysBars(activity: [String: ActivityRecord]) -> some View {
        let calendar = Calendar.current
        let days: [(label: String, seconds: Double)] = (0..<7).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: Date()) else {
                return nil
            }
            let labels = ["日", "一", "二", "三", "四", "五", "六"]
            let weekday = calendar.component(.weekday, from: date)
            return (labels[weekday - 1], ReadingActivityStore.seconds(on: date, in: activity))
        }
        let maxSeconds = max(days.map(\.seconds).max() ?? 0, 60)
        return HStack(alignment: .bottom, spacing: 8) {
            ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                VStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(day.seconds > 0 ? Yueli.accent : Color.gray.opacity(0.22))
                        .frame(height: max(4, 44 * day.seconds / maxSeconds))
                    Text(day.label).font(.caption2).foregroundStyle(Yueli.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 66, alignment: .bottom)
    }
}

// MARK: - 阅读足迹

struct FootprintWidget: View {
    @EnvironmentObject var store: AppStore
    var size: HomeWidgetSize

    var body: some View {
        let entries = store.shelf
            .filter { $0.progress != nil }
            .sorted { ($0.progress?.lastReadAt ?? Date.distantPast) > ($1.progress?.lastReadAt ?? Date.distantPast) }
        if entries.isEmpty {
            WidgetEmptyState(text: "还没有阅读足迹。打开任意一本书，足迹会出现在这里。")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(entries.prefix(size == .large ? 5 : 3))) { entry in
                    BookLink(book: entry.book) {
                        HStack(spacing: 10) {
                            CoverImageView(book: entry.book).frame(width: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.book.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Yueli.ink).lineLimit(1)
                                if let progress = entry.progress {
                                    Text(progressSummary(book: entry.book, progress: progress))
                                        .font(.caption).foregroundStyle(Yueli.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            if let progress = entry.progress {
                                Text(relativeDayText(progress.lastReadAt))
                                    .font(.caption).foregroundStyle(Yueli.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}
