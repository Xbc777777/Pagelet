import SwiftUI
import UIKit
import AVFoundation
import CoreText

// MARK: - 纸面色板（v18：浅四暖桃系 / 深三）

/// 浅/深纸面色板：每项 (纸色, 墨色)。下标存 ReaderSettings.lightPaper / darkPaper。
enum ReaderPaperPalette {
    /// 浅色四板（v18）：暖桃奶油（默认）/ 护眼绿 / 奶油黄 / 纯白。
    static let light: [(paper: Color, ink: Color, name: String)] = [
        (Color(red: 0.969, green: 0.875, blue: 0.769), Color(red: 0.239, green: 0.180, blue: 0.141), "暖桃奶油"),
        (Color(red: 0.851, green: 0.933, blue: 0.859), Color(red: 0.204, green: 0.263, blue: 0.208), "护眼绿"),
        (Color(red: 0.965, green: 0.918, blue: 0.827), Color(red: 0.263, green: 0.220, blue: 0.165), "奶油黄"),
        (Color.white, Color(red: 0.110, green: 0.110, blue: 0.110), "纯白"),
    ]
    /// 深色三板（v18）：墨黑 / 深蓝 / 深绿。
    static let dark: [(paper: Color, ink: Color, name: String)] = [
        (Color(red: 0.110, green: 0.102, blue: 0.094), Color(red: 0.878, green: 0.843, blue: 0.780), "墨黑"),
        (Color(red: 0.110, green: 0.137, blue: 0.263), Color(red: 0.827, green: 0.859, blue: 0.910), "深蓝"),
        (Color(red: 0.086, green: 0.216, blue: 0.165), Color(red: 0.827, green: 0.894, blue: 0.820), "深绿"),
    ]
    static func entry(dark: Bool, index: Int) -> (paper: Color, ink: Color, name: String) {
        let list = dark ? self.dark : light
        return list[min(max(index, 0), list.count - 1)]
    }
}

/// 内置字体选项：value 存 ReaderSettings.fontName（空 = 系统衬线）。
enum ReaderFontOption {
    static let builtin: [(name: String, value: String)] = [
        ("系统字体", ""),
        ("宋体", "Songti SC"),
        ("黑体", "PingFang SC"),
        ("楷体", "Kaiti SC"),
        ("圆体", "Yuanti SC"),
    ]
    static func displayName(for value: String, imported: [ImportedFont]) -> String {
        if let hit = builtin.first(where: { $0.value == value }) { return hit.name }
        if let hit = imported.first(where: { $0.postScriptName == value }) { return hit.displayName }
        return value.isEmpty ? "系统字体" : value
    }
    static func uiFont(name: String, size: Double, weight: Int) -> UIFont {
        let weights: [UIFont.Weight] = [.light, .regular, .medium, .bold]
        let w = weights[min(max(weight, 0), 3)]
        if name.isEmpty {
            let base = UIFont.systemFont(ofSize: size, weight: w)
            if let desc = base.fontDescriptor.withDesign(.serif) {
                return UIFont(descriptor: desc, size: size)
            }
            return base
        }
        if let font = UIFont(name: name, size: size) {
            if weight == 1 { return font }
            let traits: UIFontDescriptor.SymbolicTraits = weight >= 3 ? .traitBold : []
            if let desc = font.fontDescriptor.withSymbolicTraits(traits) {
                return UIFont(descriptor: desc, size: size)
            }
            return font
        }
        return UIFont.systemFont(ofSize: size, weight: w)
    }
    static func swiftUIFont(name: String, size: Double, weight: Int) -> Font {
        if name.isEmpty {
            let weights: [Font.Weight] = [.light, .regular, .medium, .bold]
            return .system(size: size, weight: weights[min(max(weight, 0), 3)], design: .serif)
        }
        return .custom(name, size: size)
    }
}

// MARK: - 导入字体（复制进 Documents/Fonts 并注册，重启后重新注册）

struct ImportedFont: Identifiable, Codable, Hashable {
    var postScriptName: String
    var displayName: String
    var fileName: String
    var id: String { postScriptName }
}

enum ReaderFontStore {
    private static let key = "fuye.importedFonts"
    static var fonts: [ImportedFont] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let list = try? JSONDecoder().decode([ImportedFont].self, from: data) else { return [] }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }
    private static var directory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var didRegisterAll = false
    /// 启动/进阅读页时把已导入字体全部注册进进程（只注册一次，
    /// 每次进阅读页重复注册大字体会拖慢/卡住打开）。
    static func registerAll() {
        guard !didRegisterAll else { return }
        didRegisterAll = true
        for font in fonts {
            let url = directory.appendingPathComponent(font.fileName)
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
    /// 导入一个字体文件，返回注册结果；失败抛错说明原因，不假装成功。
    static func importFont(at source: URL) throws -> ImportedFont {
        let ext = source.pathExtension.lowercased()
        guard ["ttf", "otf", "ttc"].contains(ext) else {
            throw NSError(domain: "FuyeFont", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "只支持 TTF / OTF / TTC 字体文件"])
        }
        let dest = directory.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        var error: Unmanaged<CFError>?
        let ok = CTFontManagerRegisterFontsForURL(dest as CFURL, .process, &error)
        guard ok, let descriptors = CTFontManagerCreateFontDescriptorsFromURL(dest as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first,
              let psName = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String else {
            try? FileManager.default.removeItem(at: dest)
            throw NSError(domain: "FuyeFont", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "字体注册失败，文件可能损坏或不是有效字体"])
        }
        let display = (CTFontDescriptorCopyAttribute(first, kCTFontDisplayNameAttribute) as? String) ?? psName
        let imported = ImportedFont(postScriptName: psName, displayName: display,
                                    fileName: source.lastPathComponent)
        var list = fonts.filter { $0.postScriptName != psName }
        list.append(imported)
        fonts = list
        return imported
    }
    static func remove(_ font: ImportedFont) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(font.fileName))
        fonts = fonts.filter { $0.postScriptName != font.postScriptName }
    }
}

// MARK: - 书签（真实落盘，按书存）

struct ReaderBookmark: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var chapterIndex: Int
    var chapterTitle: String
    var pageIndex: Int
    var createdAt: Date = Date()
}

enum ReaderBookmarkStore {
    private static func key(_ bookId: String) -> String { "fuye.bookmarks." + bookId }
    static func list(bookId: String) -> [ReaderBookmark] {
        guard let data = UserDefaults.standard.data(forKey: key(bookId)),
              let list = try? JSONDecoder().decode([ReaderBookmark].self, from: data) else { return [] }
        return list.sorted { $0.createdAt > $1.createdAt }
    }
    static func save(_ list: [ReaderBookmark], bookId: String) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key(bookId))
        }
    }
}

// MARK: - 朗读（系统语音合成，真实播放本章正文）

final class ReaderSpeechController: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isSpeaking = false
    @Published var isPaused = false
    private let synthesizer = AVSpeechSynthesizer()
    override init() {
        super.init()
        synthesizer.delegate = self
    }
    func speak(text: String, rate: Double, pitch: Double, voiceId: String) {
        stop()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        // 分段朗读，避免超长 utterance 被系统截断。
        for chunk in Self.chunks(clean, limit: 600) {
            let utterance = AVSpeechUtterance(string: chunk)
            utterance.rate = Float(min(max(Double(AVSpeechUtteranceDefaultSpeechRate) * rate, 0.1), 0.9))
            utterance.pitchMultiplier = Float(min(max(pitch, 0.5), 2.0))
            if !voiceId.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: voiceId) {
                utterance.voice = voice
            } else {
                utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
            }
            synthesizer.speak(utterance)
        }
        isSpeaking = true
        isPaused = false
    }
    func pause() {
        if synthesizer.pauseSpeaking(at: .word) { isPaused = true }
    }
    func resume() {
        if synthesizer.continueSpeaking() { isPaused = false }
    }
    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        isPaused = false
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if !synthesizer.isSpeaking {
            DispatchQueue.main.async { self.isSpeaking = false; self.isPaused = false }
        }
    }
    static var chineseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name < $1.name }
    }
    private static func chunks(_ text: String, limit: Int) -> [String] {
        var result: [String] = []
        var current = ""
        for sentence in text.components(separatedBy: CharacterSet(charactersIn: "。！？\n")) {
            if current.count + sentence.count > limit, !current.isEmpty {
                result.append(current)
                current = sentence
            } else {
                current += sentence + "。"
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

// MARK: - 设置面板（v18 屏3：底部玻璃面板）
//
// 拖拽条；字号滑杆（小圆钮—滑杆—大圆钮）+「系统字体⌄」下拉（含导入）；
// 浅色四色板 / 深色三色板（选中橙框）；跟随系统深浅色开关；
// 翻页六式胶囊（仿真/滑动/平移/波纹/无动画/上下滚动，选中橙底）；
// 八宫格瓷砖点开各自真实设置子页，旧面板全部真实设置一项不丢：
// 字体导入/字重/对齐/缩进/段距边距/亮度/常亮/预设/对话高亮/
// 高亮规则 CRUD/替换净化 CRUD/气泡样式/标题样式/页眉页脚/朗读。

enum ReaderPanelSection: String, CaseIterable {
    case display = "大小 · 显示设置"
    case spacing = "间距设置"
    case speech = "朗读设置"
    case highlight = "高亮设置"
    case bubble = "气泡设置"
    case format = "格式 · 标题样式"
    case headerFooter = "页眉页脚"
    case purify = "替换净化"
    case tapZones = "按键区域"
    case more = "更多设置"
    var id: String { rawValue }
}
extension ReaderPanelSection: Identifiable {}

struct ReaderSettingsPanel: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var systemScheme
    @Binding var showBubbles: Bool
    @Binding var showChapterEnd: Bool
    var chapterTitle: String
    var chapterText: String
    /// 本地书无书源评论：气泡设置瓷砖如实禁用，不留摆设。
    var showsCommentOptions: Bool = true
    /// 高亮规则作用范围「当前书籍」用。
    var bookId: String?
    var bookTitle: String?
    /// 头像面板「替换净化」等入口直达子页。
    var initialSection: ReaderPanelSection? = nil
    var onClose: () -> Void
    var onThemeWorkshop: () -> Void

    @State private var section: ReaderPanelSection?
    @State private var editingHighlightRule: HighlightRule?
    @State private var showHighlightPresets = false
    @State private var showFontImporter = false
    @State private var fontError: String?
    @State private var dragOffset: CGFloat = 0
    @StateObject private var speech = ReaderSpeechController()

    private var settings: ReaderSettings { store.readerSettings }
    private var dark: Bool {
        settings.followSystem ? systemScheme == .dark : settings.night
    }
    private var ink: Color {
        dark ? Color(red: 0.937, green: 0.898, blue: 0.835)
             : Color(red: 0.227, green: 0.192, blue: 0.153)
    }
    private var muted: Color { ink.opacity(0.58) }
    private var tileBg: Color {
        dark ? Color.white.opacity(0.10) : Color.white.opacity(0.52)
    }
    private var sheetBg: Color {
        ReaderPaperPalette.entry(
            dark: dark,
            index: dark ? settings.darkPaper : settings.lightPaper).paper
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            dragHandle
            fontSizeRow
            Divider().overlay(ink.opacity(0.10))
            paperRows
            followSystemRow
            Divider().overlay(ink.opacity(0.10))
            pageModeRow
            tileGrid
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 18)
        .background(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .fill(dark ? Color(red: 0.16, green: 0.13, blue: 0.11).opacity(0.55)
                           : Color(red: 0.992, green: 0.933, blue: 0.867).opacity(0.55)))
        .yueliGlass(.rounded(32), interactive: false)
        .offset(y: max(dragOffset, 0))
        .sheet(item: $section) { section in
            sectionSheet(section).glassSheet()
        }
        .sheet(isPresented: $showFontImporter) {
            DocumentPicker(allowsMultipleSelection: false) { urls in
                showFontImporter = false
                guard let url = urls.first else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    do {
                        let font = try ReaderFontStore.importFont(at: url)
                        store.readerSettings.fontName = font.postScriptName
                        store.readerSettings.preset = .custom
                    } catch {
                        fontError = error.localizedDescription
                    }
                }
            } onCancel: { showFontImporter = false }
            .ignoresSafeArea()
        }
        .alert("字体导入失败", isPresented: Binding(
            get: { fontError != nil }, set: { if !$0 { fontError = nil } })
        ) {
            Button("好", role: .cancel) { fontError = nil }
        } message: { Text(fontError ?? "") }
        .onAppear {
            if section == nil, let initialSection {
                // 直达子页（头像面板替换净化）：面板落稳后再弹，避免叠弹丢弃。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    section = initialSection
                }
            }
        }
    }

    private var dragHandle: some View {
        Capsule()
            .fill(ink.opacity(0.28))
            .frame(width: 44, height: 5)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { dragOffset = $0.translation.height }
                    .onEnded { value in
                        if value.translation.height > 56 {
                            onClose()
                        }
                        withAnimation(.easeOut(duration: 0.2)) { dragOffset = 0 }
                    })
            .accessibilityLabel("下拉关闭设置")
    }

    // MARK: 字号 + 字体下拉

    private var fontSizeRow: some View {
        HStack(spacing: 10) {
            sizeCircle("小") {
                setFontSize(settings.fontSize - 0.5)
            }
            Slider(value: Binding(
                get: { settings.fontSize },
                set: { setFontSize($0) }),
                   in: 14...26, step: 0.5)
            .tint(ReaderV18.accent)
            sizeCircle("大") {
                setFontSize(settings.fontSize + 0.5)
            }
            fontMenu
        }
    }

    private func setFontSize(_ value: Double) {
        store.readerSettings.fontSize = min(max(value, 14), 26)
        store.readerSettings.preset = .custom
    }

    private func sizeCircle(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(ink)
                .frame(width: 38, height: 38)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .yueliGlass(.circle, interactive: true)
        .accessibilityLabel(text == "小" ? "减小字号" : "增大字号")
    }

    private var fontMenu: some View {
        Menu {
            ForEach(ReaderFontOption.builtin, id: \.value) { option in
                Button {
                    store.readerSettings.fontName = option.value
                    store.readerSettings.preset = .custom
                } label: {
                    if settings.fontName == option.value {
                        Label(option.name, systemImage: "checkmark")
                    } else { Text(option.name) }
                }
            }
            if !ReaderFontStore.fonts.isEmpty {
                Divider()
                ForEach(ReaderFontStore.fonts) { font in
                    Button {
                        store.readerSettings.fontName = font.postScriptName
                        store.readerSettings.preset = .custom
                    } label: {
                        if settings.fontName == font.postScriptName {
                            Label(font.displayName, systemImage: "checkmark")
                        } else { Text(font.displayName) }
                    }
                }
                Menu("删除导入字体") {
                    ForEach(ReaderFontStore.fonts) { font in
                        Button(font.displayName, role: .destructive) {
                            if settings.fontName == font.postScriptName {
                                store.readerSettings.fontName = ""
                            }
                            ReaderFontStore.remove(font)
                        }
                    }
                }
            }
            Divider()
            Button { showFontImporter = true } label: {
                Label("导入字体…", systemImage: "doc.badge.plus")
            }
        } label: {
            HStack(spacing: 5) {
                Text(ReaderFontOption.displayName(for: settings.fontName,
                                                  imported: ReaderFontStore.fonts))
                    .font(.system(size: 15))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(muted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Capsule())
        }
        .yueliGlass(.capsule, interactive: true)
    }

    // MARK: 纸面色板（浅四 / 深三，选中橙框）

    private var paperRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "sun.max")
                    .font(.system(size: 20))
                    .foregroundStyle(muted)
                    .frame(width: 28)
                ForEach(ReaderPaperPalette.light.indices, id: \.self) { i in
                    paperSwatch(dark: false, index: i)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                Image(systemName: "moon")
                    .font(.system(size: 18))
                    .foregroundStyle(muted)
                    .frame(width: 28)
                ForEach(ReaderPaperPalette.dark.indices, id: \.self) { i in
                    paperSwatch(dark: true, index: i)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func paperSwatch(dark swatchDark: Bool, index: Int) -> some View {
        let entry = ReaderPaperPalette.entry(dark: swatchDark, index: index)
        let selected = swatchDark
            ? (dark && settings.darkPaper == index)
            : (!dark && settings.lightPaper == index)
        return Button {
            if swatchDark {
                store.readerSettings.darkPaper = index
                store.readerSettings.night = true
            } else {
                store.readerSettings.lightPaper = index
                store.readerSettings.night = false
            }
            store.readerSettings.followSystem = false
            store.readerSettings.preset = .custom
        } label: {
            Text("文")
                .font(.system(size: 19, design: .serif))
                .foregroundStyle(entry.ink)
                .frame(width: 54, height: 54)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(entry.paper))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(selected ? ReaderV18.accent : ink.opacity(0.14),
                            lineWidth: selected ? 2.4 : 0.8))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.name)
    }

    private var followSystemRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "circle.lefthalf.filled")
                .font(.system(size: 19))
                .foregroundStyle(muted)
                .frame(width: 28)
            Text("跟随系统深浅色")
                .font(.system(size: 16))
                .foregroundStyle(ink)
            Spacer()
            Toggle("", isOn: Binding(
                get: { settings.followSystem },
                set: { store.readerSettings.followSystem = $0 }))
            .labelsHidden()
            .tint(Color.green)
        }
    }

    // MARK: 翻页五式

    private var pageModeRow: some View {
        HStack(spacing: 7) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 16))
                .foregroundStyle(muted)
                .frame(width: 22)
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
            ForEach([(4, "仿真"), (3, "滑动"), (0, "平移"), (5, "波纹"),
                     (1, "无动画"), (2, "上下滚动")], id: \.0) { item in
                Button {
                    store.readerSettings.pageMode = item.0
                } label: {
                    Text(item.1)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(settings.pageMode == item.0
                                         ? Color.white : ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(
                            settings.pageMode == item.0
                                ? ReaderV18.accent : tileBg))
                        .overlay(Capsule().stroke(
                            settings.pageMode == item.0
                                ? Color.clear : ink.opacity(0.12),
                            lineWidth: 0.8))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .buttonStyle(.plain)
            }
            }
            }
        }
    }

    // MARK: 八宫格瓷砖

    private struct TileItem: Identifiable {
        var section: ReaderPanelSection
        var icon: String? = nil
        var textIcon: String? = nil
        var caption: String
        var id: String { section.rawValue }
    }

    private var tiles: [TileItem] {
        [
            TileItem(section: .display, textIcon: "大小", caption: "显示设置"),
            TileItem(section: .spacing, icon: "list.bullet", caption: "间距设置"),
            TileItem(section: .speech, icon: "speaker.wave.2.fill", caption: "朗读设置"),
            TileItem(section: .highlight, icon: "pencil.line", caption: "高亮设置"),
            TileItem(section: .bubble, icon: "bubble.left.and.bubble.right", caption: "气泡设置"),
            TileItem(section: .format, textIcon: "格式", caption: "标题样式"),
            TileItem(section: .headerFooter, icon: "doc.text", caption: "页眉页脚"),
            TileItem(section: .tapZones, icon: "square.grid.3x3", caption: "按键区域"),
            TileItem(section: .more, icon: "ellipsis", caption: "更多设置"),
        ]
    }

    private var tileGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                                 count: 4),
                  spacing: 10) {
            ForEach(tiles) { tile in
                let disabled = tile.section == .bubble && !showsCommentOptions
                Button { section = tile.section } label: {
                    VStack(spacing: 6) {
                        Group {
                            if let textIcon = tile.textIcon {
                                Text(textIcon)
                                    .font(.system(size: 19, weight: .bold, design: .serif))
                            } else {
                                Image(systemName: tile.icon ?? "circle")
                                    .font(.system(size: 21, weight: .semibold))
                            }
                        }
                        .foregroundStyle(ink)
                        .frame(height: 26)
                        Text(tile.caption)
                            .font(.system(size: 12))
                            .foregroundStyle(muted)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(tileBg))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(ink.opacity(0.10), lineWidth: 0.8))
                    .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .opacity(disabled ? 0.35 : 1)
                }
                .buttonStyle(.plain)
                .disabled(disabled)
            }
        }
    }

    // MARK: 小组件

    private func pill(_ title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(selected ? ReaderV18.accent : tileBg))
                .foregroundStyle(selected ? Color.white : muted)
        }.buttonStyle(.plain)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundStyle(ink)
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().tint(Color.green)
                .scaleEffect(0.9)
        }
    }

    private func sliderRow(_ title: String, value: Double, range: ClosedRange<Double>,
                           step: Double, onChange: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 14)).foregroundStyle(muted)
                .frame(width: 52, alignment: .leading)
            Slider(value: Binding(get: { value }, set: onChange), in: range, step: step)
                .tint(ReaderV18.accent)
            Text("\(Int(value.rounded()))").font(.system(size: 13)).foregroundStyle(muted)
                .monospacedDigit().frame(width: 26)
        }
    }

    // MARK: 二级设置页（全部真功能）

    @ViewBuilder
    private func sectionSheet(_ section: ReaderPanelSection) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch section {
                    case .display: displaySection
                    case .spacing: spacingSection
                    case .speech: speechSection
                    case .highlight: highlightSection
                    case .bubble: bubbleSection
                    case .format: formatSection
                    case .headerFooter: headerFooterSection
                    case .purify: purifySection
                    case .tapZones: tapZonesSection
                    case .more: moreSection
                    }
                }
                .padding(20)
            }
            .background(sheetBg)
            .navigationTitle(section.rawValue)
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }


    private var tapZonesSection: some View {
        let labels = ["无", "上一页", "下一页", "菜单", "目录", "设置", "书签"]
        return VStack(alignment: .leading, spacing: 16) {
            Text("点按区域九宫格").font(.subheadline.weight(.bold)).foregroundStyle(ink)
            Text("点格子切换该区域动作。按钮不常驻，点中间区域（菜单）才显示。")
                .font(.caption).foregroundStyle(muted)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(0..<9, id: \.self) { i in
                    let action = settings.tapZones.indices.contains(i) ? settings.tapZones[i] : 0
                    Button {
                        var zones = settings.tapZones
                        while zones.count < 9 { zones.append(0) }
                        zones[i] = (action + 1) % labels.count
                        // 整份赋值触发发布+落盘，阅读页点按立即按新区动作。
                        var updated = store.readerSettings
                        updated.tapZones = zones
                        store.readerSettings = updated
                    } label: {
                        VStack(spacing: 4) {
                            Text(labels[action]).font(.system(size: 15, weight: .semibold))
                            Text(i == 4 ? "中间" : "区域 \(i + 1)").font(.caption2).foregroundStyle(muted)
                        }
                        .foregroundStyle(ink)
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(i == 4 ? ReaderV18.accent.opacity(0.22) : tileBg))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            Button("恢复默认") {
                var updated = store.readerSettings
                updated.tapZones = [1, 3, 2, 1, 3, 2, 1, 3, 2]
                store.readerSettings = updated
            }
                .systemGlassButton()
        }
    }

    private var displaySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("阅读感").font(.subheadline.weight(.bold)).foregroundStyle(ink)
            HStack(spacing: 10) {
                ForEach([ReadingPreset.daily, .bedtime, .focus], id: \.self) { preset in
                    Button { store.readerSettings.apply(preset) } label: {
                        Text(preset.label)
                            .font(.system(size: 15, weight: .bold))
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(settings.preset == preset
                                        ? ReaderV18.accent : tileBg,
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .foregroundStyle(settings.preset == preset
                                             ? Color.white : ink)
                    }.buttonStyle(.plain)
                }
            }
            if settings.preset == .custom {
                Text("当前为自定义").font(.caption).foregroundStyle(muted)
            }
            sliderRow("字号", value: settings.fontSize, range: 14...26, step: 0.5) {
                setFontSize($0)
            }
            HStack {
                Text("字重").font(.subheadline).foregroundStyle(ink)
                Spacer()
                HStack(spacing: 6) {
                    ForEach([(0, "细"), (1, "常规"), (2, "中"), (3, "粗")], id: \.0) { item in
                        pill(item.1, selected: settings.fontWeight == item.0) {
                            store.readerSettings.fontWeight = item.0
                            store.readerSettings.preset = .custom
                        }
                    }
                }
            }
            toggleRow("对话高亮", isOn: Binding(
                get: { settings.dialogueHighlight },
                set: { store.readerSettings.dialogueHighlight = $0 }))
            Text("“\(chapterTitle.isEmpty ? "预览" : chapterTitle)”")
                .font(ReaderFontOption.swiftUIFont(name: settings.fontName,
                                                   size: settings.fontSize,
                                                   weight: settings.fontWeight))
                .foregroundStyle(ink)
                .lineLimit(2)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(tileBg))
        }
    }

    private var spacingSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sliderRow("行距", value: settings.lineSpacing, range: 4...22, step: 1) {
                store.readerSettings.lineSpacing = $0
                store.readerSettings.preset = .custom
            }
            sliderRow("段距", value: settings.paragraphSpacing, range: 4...28, step: 1) {
                store.readerSettings.paragraphSpacing = $0
                store.readerSettings.preset = .custom
            }
            sliderRow("页边距", value: settings.horizontalMargin, range: 12...36, step: 1) {
                store.readerSettings.horizontalMargin = $0
                store.readerSettings.preset = .custom
            }
            sliderRow("上边距", value: settings.topMargin, range: 0...80, step: 2) {
                store.readerSettings.topMargin = $0
                store.readerSettings.preset = .custom
            }
            sliderRow("下边距", value: settings.bottomMargin, range: 0...80, step: 2) {
                store.readerSettings.bottomMargin = $0
                store.readerSettings.preset = .custom
            }
            HStack {
                Text("对齐").font(.subheadline).foregroundStyle(ink)
                Spacer()
                HStack(spacing: 6) {
                    pill("两端", selected: settings.justify) {
                        store.readerSettings.justify = true
                        store.readerSettings.preset = .custom
                    }
                    pill("左对齐", selected: !settings.justify) {
                        store.readerSettings.justify = false
                        store.readerSettings.preset = .custom
                    }
                }
            }
            toggleRow("首行缩进", isOn: Binding(
                get: { settings.firstLineIndent },
                set: {
                    store.readerSettings.firstLineIndent = $0
                    store.readerSettings.preset = .custom
                }))
            Divider()
            toggleRow("屏幕常亮", isOn: Binding(
                get: { settings.keepAwake },
                set: { store.readerSettings.keepAwake = $0 }))
        }
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            toggleRow("显示章节标题", isOn: Binding(
                get: { settings.showChapterTitle },
                set: { store.readerSettings.showChapterTitle = $0 }))
            sliderRow("标题字号", value: settings.titleSize, range: 17...30, step: 1) {
                store.readerSettings.titleSize = $0
            }
            HStack {
                Text("标题对齐").font(.subheadline).foregroundStyle(ink)
                Spacer()
                HStack(spacing: 6) {
                    pill("左", selected: settings.titleAlignment == 0) {
                        store.readerSettings.titleAlignment = 0
                    }
                    pill("居中", selected: settings.titleAlignment == 1) {
                        store.readerSettings.titleAlignment = 1
                    }
                }
            }
            Divider()
            HStack {
                Text("正文对齐").font(.subheadline).foregroundStyle(ink)
                Spacer()
                HStack(spacing: 6) {
                    pill("两端", selected: settings.justify) {
                        store.readerSettings.justify = true
                        store.readerSettings.preset = .custom
                    }
                    pill("左对齐", selected: !settings.justify) {
                        store.readerSettings.justify = false
                        store.readerSettings.preset = .custom
                    }
                }
            }
            toggleRow("首行缩进", isOn: Binding(
                get: { settings.firstLineIndent },
                set: {
                    store.readerSettings.firstLineIndent = $0
                    store.readerSettings.preset = .custom
                }))
        }
    }

    private var moreSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button { onThemeWorkshop() } label: {
                HStack {
                    Label("主题工坊", systemImage: "paintpalette")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ink)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(muted)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(tileBg))
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }.buttonStyle(.plain)
            toggleRow("屏幕常亮", isOn: Binding(
                get: { settings.keepAwake },
                set: { store.readerSettings.keepAwake = $0 }))
            Divider()
            purifySection
        }
    }

    private var speechSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button {
                    if speech.isSpeaking && !speech.isPaused {
                        speech.pause()
                    } else if speech.isPaused {
                        speech.resume()
                    } else {
                        speech.speak(text: chapterText, rate: settings.speechRate,
                                     pitch: settings.speechPitch, voiceId: settings.speechVoiceId)
                    }
                } label: {
                    Label(speech.isSpeaking && !speech.isPaused ? "暂停"
                          : speech.isPaused ? "继续" : "朗读本章",
                          systemImage: speech.isSpeaking && !speech.isPaused ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(Capsule().fill(ReaderV18.accent))
                        .foregroundStyle(Color.white)
                }.buttonStyle(.plain)
                if speech.isSpeaking {
                    Button { speech.stop() } label: {
                        Label("停止", systemImage: "stop.fill")
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(ink)
                            .padding(.horizontal, 16).padding(.vertical, 11)
                            .background(Capsule().fill(tileBg))
                    }.buttonStyle(.plain)
                }
            }
            sliderRow("语速", value: settings.speechRate, range: 0.5...2.0, step: 0.1) {
                store.readerSettings.speechRate = $0
            }
            sliderRow("音调", value: settings.speechPitch, range: 0.5...1.5, step: 0.1) {
                store.readerSettings.speechPitch = $0
            }
            HStack {
                Text("声音").font(.subheadline).foregroundStyle(ink)
                Spacer()
                Menu {
                    Button {
                        store.readerSettings.speechVoiceId = ""
                    } label: {
                        if settings.speechVoiceId.isEmpty {
                            Label("系统默认", systemImage: "checkmark")
                        } else { Text("系统默认") }
                    }
                    ForEach(ReaderSpeechController.chineseVoices, id: \.identifier) { voice in
                        Button {
                            store.readerSettings.speechVoiceId = voice.identifier
                        } label: {
                            if settings.speechVoiceId == voice.identifier {
                                Label(voice.name, systemImage: "checkmark")
                            } else { Text(voice.name) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(voiceName).font(.subheadline).foregroundStyle(ink)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11)).foregroundStyle(muted)
                    }
                }
            }
            Text("语速/音调/声音在下一次开始朗读时生效。")
                .font(.caption).foregroundStyle(muted)
        }
    }

    private var voiceName: String {
        if settings.speechVoiceId.isEmpty { return "系统默认" }
        return AVSpeechSynthesisVoice(identifier: settings.speechVoiceId)?.name ?? "系统默认"
    }

    // 高亮设置（对齐 Flutter 版）：预制规则库 + 规则列表
    // （预览/开关/上移下移复制删除）+ 编辑器（名称/匹配/正则/范围/
    // 文字色/底色/底纹/下划线/边框/加粗/倍率/独占一行/首字下沉）。
    private var highlightSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { showHighlightPresets = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2")
                        .foregroundStyle(ReaderV18.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("预制规则库").font(.system(size: 14)).foregroundStyle(ink)
                        Text("对话 / 系统消息 / 诗词 / 标题 / 数字英文 / 括号 / 首字下沉")
                            .font(.caption2).foregroundStyle(muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12)).foregroundStyle(muted)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(tileBg))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)

            ForEach(Array(settings.highlightRules.enumerated()), id: \.element.id) { index, rule in
                HStack(spacing: 10) {
                    Text("山海有信")
                        .font(.system(size: 11, weight: rule.bold ? .bold : .regular))
                        .foregroundStyle(rule.textColor.map { Color(argb: $0) } ?? ink)
                        .underline(rule.underline)
                        .frame(width: 54, height: 44)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(rule.bgColor.map { Color(argb: $0) }
                                  ?? Color.white.opacity(0.6)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(muted.opacity(0.25), lineWidth: 0.8))
                    Button { editingHighlightRule = rule } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.name)
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(ink).lineLimit(1)
                            Text("\(rule.scopeLabel) · \(rule.textureLabel)"
                                 + (rule.ownLine ? " · 独占一行" : " · 保持行内")
                                 + (rule.dropCap ? " · 首字下沉" : "")
                                 + (rule.isRegex ? " · 正则" : ""))
                                .font(.caption2).foregroundStyle(muted).lineLimit(1)
                            Text(rule.pattern)
                                .font(.caption2).foregroundStyle(ReaderV18.accent)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Toggle("", isOn: Binding(
                        get: { rule.enabled },
                        set: { value in
                            if let i = store.readerSettings.highlightRules
                                .firstIndex(where: { $0.id == rule.id }) {
                                store.readerSettings.highlightRules[i].enabled = value
                            }
                        }))
                        .labelsHidden().tint(Color.green).scaleEffect(0.9)
                    Menu {
                        Button("上移") { moveHighlightRule(index, by: -1) }
                        Button("下移") { moveHighlightRule(index, by: 1) }
                        Button("复制") {
                            var copy = rule
                            copy.id = UUID().uuidString
                            copy.name = rule.name + " 副本"
                            store.readerSettings.highlightRules.insert(
                                copy, at: min(index + 1,
                                              store.readerSettings.highlightRules.count))
                        }
                        Button("删除", role: .destructive) {
                            store.readerSettings.highlightRules.removeAll {
                                $0.id == rule.id
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(muted)
                            .frame(width: 28, height: 36)
                            .contentShape(Rectangle())
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(tileBg))
            }

            Button {
                editingHighlightRule = HighlightRule(
                    name: "新规则", pattern: "", textColor: 0xFF2E7D5B)
            } label: {
                Label("新建规则", systemImage: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(ReaderV18.accent))
                    .foregroundStyle(Color.white)
            }.buttonStyle(.plain)

            Text("规则不属于阅读主题；切换背景、字体或整套主题时继续保留。靠前的规则优先抢占命中。")
                .font(.caption2).foregroundStyle(muted)
        }
        .sheet(isPresented: $showHighlightPresets) {
            highlightPresetsSheet.glassSheet()
        }
        .sheet(item: $editingHighlightRule) { rule in
            HighlightRuleEditor(
                rule: rule, bookId: bookId, bookTitle: bookTitle,
                sampleText: chapterText, ink: ink, muted: muted, tileBg: tileBg
            ) { saved in
                if let i = store.readerSettings.highlightRules
                    .firstIndex(where: { $0.id == saved.id }) {
                    store.readerSettings.highlightRules[i] = saved
                } else {
                    store.readerSettings.highlightRules.append(saved)
                }
            }
            .glassSheet()
        }
    }

    private func moveHighlightRule(_ index: Int, by offset: Int) {
        var rules = store.readerSettings.highlightRules
        let target = index + offset
        guard rules.indices.contains(index), rules.indices.contains(target)
        else { return }
        rules.swapAt(index, target)
        store.readerSettings.highlightRules = rules
    }

    private var highlightPresetsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(HighlightRule.presets()) { preset in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(preset.name)
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundStyle(preset.textColor.map {
                                        Color(argb: $0)
                                    } ?? ink)
                                Text(preset.pattern)
                                    .font(.caption2).foregroundStyle(muted)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button("添加") {
                                var added = preset
                                added.id = UUID().uuidString
                                added.enabled = true
                                if preset.scope == "current", let bookId {
                                    added.scope = "current"
                                    added.bookId = bookId
                                } else {
                                    added.scope = "all"
                                    added.bookId = nil
                                }
                                store.readerSettings.highlightRules.append(added)
                            }
                            .systemGlassButton(prominent: true)
                        }
                        .padding(12)
                        .background(RoundedRectangle(
                            cornerRadius: 14, style: .continuous).fill(tileBg))
                    }
                }
                .padding(20)
            }
            .background(sheetBg)
            .navigationTitle("预制规则库")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var purifySection: some View {
        RuleListEditor(
            title: "替换净化",
            hint: "显示前把正文中的查找词替换为目标词（留空即删除），原文数据不动。",
            rows: settings.replaceRules.map { rule in
                RuleRow(id: rule.id, primary: rule.find, secondary: rule.replace,
                        colorIndex: nil, enabled: rule.enabled)
            },
            primaryPlaceholder: "查找",
            secondaryPlaceholder: "替换为（可空）",
            onAdd: { find, replace in
                store.readerSettings.replaceRules.append(
                    PurifyRule(find: find, replace: replace ?? ""))
            },
            onToggle: { id, enabled in
                if let i = store.readerSettings.replaceRules.firstIndex(where: { $0.id == id }) {
                    store.readerSettings.replaceRules[i].enabled = enabled
                }
            },
            onColor: nil,
            onDelete: { id in
                store.readerSettings.replaceRules.removeAll { $0.id == id }
            })
    }

    private var bubbleSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            toggleRow("显示段评气泡", isOn: $showBubbles)
            toggleRow("章末评论（本章说/作者说/热评）", isOn: $showChapterEnd)
            Text("评论只显示书源真实返回的数据，没有就整块不显示。")
                .font(.caption).foregroundStyle(muted)
            HStack {
                Text("气泡样式").font(.subheadline).foregroundStyle(ink)
                Spacer()
                HStack(spacing: 6) {
                    ForEach([(0, "胶囊"), (1, "圆点"), (2, "纯数字")], id: \.0) { item in
                        pill(item.1, selected: settings.bubbleStyle == item.0) {
                            store.readerSettings.bubbleStyle = item.0
                        }
                    }
                }
            }
            HStack {
                Text("气泡大小").font(.subheadline).foregroundStyle(ink)
                Spacer()
                HStack(spacing: 6) {
                    ForEach([(0, "小"), (1, "中"), (2, "大")], id: \.0) { item in
                        pill(item.1, selected: settings.bubbleSize == item.0) {
                            store.readerSettings.bubbleSize = item.0
                        }
                    }
                }
            }
            Text("气泡计数为书源真实段评总数；书源没返回就不显示。")
                .font(.caption).foregroundStyle(muted)
        }
    }

    private var headerFooterSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            toggleRow("页眉（书名 · 章名）", isOn: Binding(
                get: { settings.showHeader },
                set: { store.readerSettings.showHeader = $0 }))
            toggleRow("页脚页码", isOn: Binding(
                get: { settings.footerPage },
                set: { store.readerSettings.footerPage = $0 }))
            toggleRow("页脚进度", isOn: Binding(
                get: { settings.footerProgress },
                set: { store.readerSettings.footerProgress = $0 }))
            toggleRow("页脚时间", isOn: Binding(
                get: { settings.footerTime },
                set: { store.readerSettings.footerTime = $0 }))
            toggleRow("页脚电量", isOn: Binding(
                get: { settings.footerBattery },
                set: { store.readerSettings.footerBattery = $0 }))
            Text("页脚项按需显示在正文底部。")
                .font(.caption).foregroundStyle(muted)
        }
    }
}

// MARK: - 规则列表编辑器（高亮 / 净化共用）

struct RuleRow: Identifiable {
    var id: String
    var primary: String
    var secondary: String?
    var colorIndex: Int?
    var enabled: Bool
}

struct RuleListEditor: View {
    var title: String
    var hint: String
    var rows: [RuleRow]
    var primaryPlaceholder: String
    var secondaryPlaceholder: String?
    var onAdd: (String, String?) -> Void
    var onToggle: (String, Bool) -> Void
    var onColor: ((String, Int) -> Void)?
    var onDelete: (String) -> Void

    @State private var primary = ""
    @State private var secondary = ""

    static let highlightColors: [Color] = [.yellow, .orange, .pink, .blue, .purple]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(hint).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField(primaryPlaceholder, text: $primary)
                    .textFieldStyle(.roundedBorder)
                if secondaryPlaceholder != nil {
                    TextField(secondaryPlaceholder!, text: $secondary)
                        .textFieldStyle(.roundedBorder)
                }
                Button("添加") {
                    let p = primary.trimmingCharacters(in: .whitespaces)
                    guard !p.isEmpty else { return }
                    onAdd(p, secondaryPlaceholder == nil ? nil : secondary)
                    primary = ""; secondary = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(primary.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if rows.isEmpty {
                Text("还没有规则。").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.secondary == nil ? row.primary
                             : "\(row.primary) → \(row.secondary!.isEmpty ? "（删除）" : row.secondary!)")
                            .font(.subheadline).lineLimit(1)
                    }
                    Spacer()
                    if let onColor, let colorIndex = row.colorIndex {
                        HStack(spacing: 5) {
                            ForEach(Self.highlightColors.indices, id: \.self) { i in
                                Button { onColor(row.id, i) } label: {
                                    Circle().fill(Self.highlightColors[i].opacity(0.55))
                                        .frame(width: 20, height: 20)
                                        .overlay(Circle().stroke(
                                            colorIndex == i ? Color.primary : Color.clear,
                                            lineWidth: 1.6))
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    Toggle("", isOn: Binding(
                        get: { row.enabled },
                        set: { onToggle(row.id, $0) }))
                    .labelsHidden().tint(.green).scaleEffect(0.85)
                    Button(role: .destructive) { onDelete(row.id) } label: {
                        Image(systemName: "trash").font(.system(size: 14))
                    }.buttonStyle(.plain)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.55)))
            }
        }
    }
}

// MARK: - 目录 / 书签 / 更多（在线与本地共用）

struct ReaderTOCSheet: View {
    var titles: [String]
    var currentIndex: Int
    var inkColor: Color
    var secondaryColor: Color
    /// 书签页签（在线/本地文本阅读传入；漫画等不传则只有目录）。
    var bookmarks: Binding<[ReaderBookmark]>?
    var bookmarkBookId: String = ""
    var onPickBookmark: ((ReaderBookmark) -> Void)?
    var onPick: (Int) -> Void
    @State private var tab = 0
    @State private var reversed = false

    private var orderedIndices: [Int] {
        reversed ? Array(titles.indices.reversed()) : Array(titles.indices)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if bookmarks != nil {
                    Picker("", selection: $tab) {
                        Text("目录").tag(0)
                        Text("书签").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                if tab == 1, let bookmarks {
                    bookmarksList(bookmarks)
                } else {
                    chapterList
                }
            }
            .navigationTitle(tab == 1 ? "书签" : "目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if tab == 0 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(reversed ? "倒序" : "正序") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                reversed.toggle()
                            }
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var chapterList: some View {
        ScrollViewReader { proxy in
            List(orderedIndices, id: \.self) { i in
                Button { onPick(i) } label: {
                    HStack {
                        Text(titles[i])
                            .font(.subheadline)
                            .foregroundStyle(i == currentIndex ? inkColor : Color.primary)
                            .fontWeight(i == currentIndex ? .bold : .regular)
                            .lineLimit(1)
                        Spacer()
                        if i == currentIndex {
                            Image(systemName: "book.fill")
                                .font(.system(size: 12)).foregroundStyle(secondaryColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .id(i)
            }
            .listStyle(.plain)
            .onAppear { proxy.scrollTo(currentIndex, anchor: .center) }
            .onChange(of: reversed) { _ in
                proxy.scrollTo(currentIndex, anchor: .center)
            }
        }
    }

    private func bookmarksList(_ bookmarks: Binding<[ReaderBookmark]>) -> some View {
        Group {
            if bookmarks.wrappedValue.isEmpty {
                Text("还没有书签。阅读时点菜单区的书签或长按选字加书签。")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 24)
            } else {
                List {
                    ForEach(bookmarks.wrappedValue) { mark in
                        Button { onPickBookmark?(mark) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mark.chapterTitle).font(.subheadline).lineLimit(1)
                                Text("第 \(mark.pageIndex + 1) 页 · \(mark.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    .onDelete { offsets in
                        bookmarks.wrappedValue.remove(atOffsets: offsets)
                        ReaderBookmarkStore.save(
                            bookmarks.wrappedValue, bookId: bookmarkBookId)
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

struct ReaderBookmarksSheet: View {
    var bookId: String
    @Binding var bookmarks: [ReaderBookmark]
    /// 当前页是否已夹书签 / 夹住或取消当前页（v18 头像面板书签列表内完成，
    /// 不再有旧浮岛的右上书签圆钮）。
    var isCurrentBookmarked: Bool = false
    var onToggleCurrent: (() -> Void)? = nil
    var onJump: (ReaderBookmark) -> Void
    var body: some View {
        NavigationStack {
            Group {
                if bookmarks.isEmpty {
                    Text("还没有书签。点右上「夹住当前页」把这一页夹住。")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(bookmarks) { mark in
                            Button { onJump(mark) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(mark.chapterTitle).font(.subheadline).lineLimit(1)
                                    Text("第 \(mark.pageIndex + 1) 页 · \(mark.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { offsets in
                            bookmarks.remove(atOffsets: offsets)
                            ReaderBookmarkStore.save(bookmarks, bookId: bookId)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("书签列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onToggleCurrent {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(isCurrentBookmarked ? "取消当前页书签" : "夹住当前页") {
                            onToggleCurrent()
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

struct ReaderMoreSheet: View {
    var book: Book
    var canPrevChapter: Bool
    var canNextChapter: Bool
    var onTOC: () -> Void
    var onBookmarks: () -> Void
    var onSettings: () -> Void
    var onThemeWorkshop: () -> Void
    var onPrevChapter: () -> Void
    var onNextChapter: () -> Void
    /// 漫画无书签/阅读设置/主题：隐藏文本阅读专属项，不留摆设。
    var showsReaderActions: Bool = true
    var tocLabel: String = "章节目录"
    var prevLabel: String = "上一章"
    var nextLabel: String = "下一章"
    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        CoverImageView(book: book).frame(width: 52)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(book.title).font(.headline).lineLimit(2)
                            if !book.author.isEmpty {
                                Text(book.author).font(.subheadline).foregroundStyle(.secondary)
                            }
                            if !book.sourceName.isEmpty {
                                Text(book.sourceName).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Button(action: onTOC) { Label(tocLabel, systemImage: "list.bullet") }
                    if showsReaderActions {
                        Button(action: onBookmarks) { Label("书签", systemImage: "bookmark") }
                        Button(action: onSettings) { Label("阅读设置", systemImage: "textformat.size") }
                        Button(action: onThemeWorkshop) { Label("主题工坊", systemImage: "paintpalette") }
                    }
                }
                Section {
                    Button(action: onPrevChapter) { Label(prevLabel, systemImage: "chevron.left") }
                        .disabled(!canPrevChapter)
                    Button(action: onNextChapter) { Label(nextLabel, systemImage: "chevron.right") }
                        .disabled(!canNextChapter)
                }
            }
            .navigationTitle("更多")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 正文段落渲染（在线与本地共用：净化 / 缩进 / 对话高亮 / 高亮规则 / 两端对齐）

enum ReaderTextStyling {
    /// 替换净化：启用的规则依次应用到显示文本，原文不动、段数不变。
    static func purified(_ text: String, settings: ReaderSettings) -> String {
        var result = text
        for rule in settings.replaceRules where rule.enabled && !rule.find.isEmpty {
            result = result.replacingOccurrences(of: rule.find, with: rule.replace)
        }
        return result
    }
    /// 显示段落：净化 + 首行缩进。分页测高与渲染必须用同一份文本。
    /// 清洗正文漏出的 HTML：转义/真实标签（div/p/span/br 等）剥掉，
    /// 块级标签转换行、实体解码；正文里的普通「<」不误伤。
    static func cleanHTML(_ text: String) -> String {
        guard text.contains("<") || text.contains("&") else { return text }
        var result = text
        // 转义过的标签 &lt;div ...&gt; 同样剥掉
        result = result.replacingOccurrences(
            of: "&lt;/?[a-zA-Z][^&]*?&gt;", with: "", options: .regularExpression)
        // 块级/换行标签先转换行，避免段落粘连
        result = result.replacingOccurrences(
            of: "(?i)<br\\s*/?>|</(p|div|li|tr|h[1-6])\\s*>",
            with: "\n", options: .regularExpression)
        // 其余真实标签剥掉（只认字母开头的标签名）
        result = result.replacingOccurrences(
            of: "</?[a-zA-Z][^>]*>", with: "", options: .regularExpression)
        // 实体解码
        for (entity, char) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
                               ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
                               ("&apos;", "'")] {
            result = result.replacingOccurrences(of: entity, with: char)
        }
        return result
    }
    static func displayParagraph(_ text: String, settings: ReaderSettings) -> String {
        displayParagraph(text, settings: settings, bookId: nil)
    }

    static func displayParagraph(
        _ text: String, settings: ReaderSettings, bookId: String?
    ) -> String {
        var clean = purified(cleanHTML(text), settings: settings)
        // 独占一行规则：命中前后换行（分页测高与渲染同一份文本）。
        for rule in settings.highlightRules
        where rule.ownLine && rule.appliesTo(bookId: bookId) {
            clean = applyingOwnLine(rule, to: clean)
        }
        return settings.firstLineIndent ? "　　" + clean : clean
    }

    private static func applyingOwnLine(_ rule: HighlightRule, to text: String) -> String {
        let ranges = matchRanges(rule, in: text)
        guard !ranges.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for range in ranges {
            result += text[cursor..<range.lowerBound]
            if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
            result += text[range]
            result += "\n"
            cursor = range.upperBound
        }
        result += text[cursor...]
        return result.trimmingCharacters(in: .newlines)
    }

    /// 规则在文本中的全部命中（正则/纯文字），上限防爆。
    static func matchRanges(_ rule: HighlightRule, in text: String) -> [Range<String.Index>] {
        guard !rule.pattern.isEmpty else { return [] }
        if rule.isRegex {
            guard let regex = try? NSRegularExpression(
                pattern: rule.pattern, options: [.anchorsMatchLines])
            else { return [] }
            let ns = text as NSString
            return regex.matches(
                in: text, range: NSRange(location: 0, length: ns.length)
            ).prefix(200).compactMap { Range($0.range, in: text) }
            .filter { !$0.isEmpty }
        }
        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        while let found = text.range(of: rule.pattern, range: start..<text.endIndex),
              ranges.count < 200 {
            ranges.append(found)
            start = found.upperBound
        }
        return ranges
    }

    static func highlightHitCount(in text: String, rule: HighlightRule) -> Int {
        matchRanges(rule, in: text).count
    }
    /// 高亮规则应用到渲染文本（对齐 Flutter：靠前规则优先抢占、
    /// 重叠后到跳过；文字色/底色/底纹/下划线/边框/加粗/倍率/
    /// 首字下沉真实渲染，不改原文）。
    static func attributed(_ text: String, settings: ReaderSettings) -> NSAttributedString {
        attributed(text, settings: settings, bookId: nil)
    }

    static func attributed(
        _ text: String, settings: ReaderSettings, bookId: String?,
        baseFont: UIFont? = nil, baseColor: UIColor? = nil,
        lineSpacing: Double = 0, justified: Bool = true
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text)
        // 基础字体/墨色/段落样式先铺满全文，高亮属性随后叠加覆盖。
        // 旧链路在 UITextView 更新时枚举补色，高亮色有被冲掉的风险，
        // 改为一处构建完整属性串，视图只负责显示。
        if result.length > 0 {
            let full = NSRange(location: 0, length: result.length)
            if let baseFont {
                result.addAttribute(.font, value: baseFont, range: full)
            }
            if let baseColor {
                result.addAttribute(.foregroundColor, value: baseColor, range: full)
            }
            if baseFont != nil {
                let style = NSMutableParagraphStyle()
                style.alignment = justified ? .justified : .left
                style.lineSpacing = lineSpacing
                result.addAttribute(.paragraphStyle, value: style, range: full)
            }
        }
        var rules = settings.highlightRules
        // 旧预制开关迁移为等价规则（与新规则同抢占序，排在后面）。
        if settings.dialogueHighlight {
            rules.append(HighlightRule(
                name: "人物对话", pattern: "“[^”\\r\\n]+”|「[^」\\r\\n]+」|『[^』\\r\\n]+』",
                isRegex: true, textColor: 0xFFB45A32))
        }
        if settings.numberHighlight {
            rules.append(HighlightRule(
                name: "数字", pattern: "[0-9０-９]+(?:[.,][0-9０-９]+)?%?",
                isRegex: true, textColor: 0xFF2E6E8E, bold: true))
        }
        if settings.bookTitleHighlight {
            rules.append(HighlightRule(
                name: "书名号", pattern: "《[^》]+》",
                isRegex: true, textColor: 0xFF8C4099))
        }
        if settings.bracketHighlight {
            rules.append(HighlightRule(
                name: "括号", pattern: "【[^】]+】|\\[[^\\]]+\\]",
                isRegex: true, textColor: 0xFF0D8C73))
        }

        var taken: [Range<String.Index>] = []
        func overlaps(_ range: Range<String.Index>) -> Bool {
            taken.contains { range.lowerBound < $0.upperBound
                && range.upperBound > $0.lowerBound }
        }
        for rule in rules where rule.appliesTo(bookId: bookId) && !rule.dropCap {
            for range in matchRanges(rule, in: text) where !overlaps(range) {
                taken.append(range)
                let attrRange = NSRange(range, in: text)
                var styled = false
                if let textColor = rule.textColor {
                    result.addAttribute(.foregroundColor,
                                        value: UIColor(argb: textColor),
                                        range: attrRange)
                    styled = true
                }
                if let bgColor = rule.bgColor {
                    result.addAttribute(
                        .backgroundColor,
                        value: UIColor(argb: bgColor, alpha: rule.texture == "ink" ? 0.55 : 0.85),
                        range: attrRange)
                    styled = true
                } else if rule.texture != "none" {
                    result.addAttribute(
                        .backgroundColor,
                        value: UIColor(ReaderV18.accent.opacity(
                            rule.texture == "dots" ? 0.10
                                : rule.texture == "wave" ? 0.14 : 0.18)),
                        range: attrRange)
                    styled = true
                }
                if rule.underline || rule.texture == "wave" {
                    result.addAttribute(.underlineStyle,
                                        value: NSUnderlineStyle.single.rawValue,
                                        range: attrRange)
                    styled = true
                }
                if rule.border {
                    let stroke = rule.textColor.map { UIColor(argb: $0) }
                        ?? UIColor(ReaderV18.accent)
                    result.addAttribute(.strokeColor, value: stroke, range: attrRange)
                    result.addAttribute(.strokeWidth, value: -2.0, range: attrRange)
                    styled = true
                }
                if rule.bold || rule.fontScale != 1.0 {
                    result.addAttribute(
                        .font,
                        value: UIFont.systemFont(
                            ofSize: settings.fontSize * rule.fontScale,
                            weight: rule.bold ? .bold : .regular),
                        range: attrRange)
                    styled = true
                }
                // 规则没选任何样式时给默认底色，命中必须看得见。
                if !styled {
                    result.addAttribute(
                        .backgroundColor,
                        value: UIColor(ReaderV18.accent.opacity(0.22)),
                        range: attrRange)
                }
            }
        }
        // 首字下沉：段落命中任一 dropCap 规则时首字放大。
        let trimmed = text.drop(while: { $0 == "　" || $0 == " " })
        if let first = trimmed.first,
           let rule = rules.first(where: {
               $0.dropCap && $0.appliesTo(bookId: bookId)
                   && !matchRanges($0, in: text).isEmpty
           }) {
            let start = text.index(text.startIndex,
                                   offsetBy: text.count - trimmed.count)
            let range = start..<text.index(after: start)
            _ = first
            let attrRange = NSRange(range, in: text)
            result.addAttribute(
                .font,
                value: UIFont.systemFont(
                    ofSize: settings.fontSize * rule.fontScale,
                    weight: rule.bold ? .bold : .regular),
                range: attrRange)
            if let textColor = rule.textColor {
                result.addAttribute(.foregroundColor,
                                    value: UIColor(argb: textColor),
                                    range: attrRange)
            }
        }
        return result
    }
}

/// 长按选字菜单动作（在线 / 本地阅读注入，全部真实功能）。
struct ReaderTextActions {
    var bookId: String?
    var onBookmark: ((String) -> Void)?
    var onHighlight: ((String) -> Void)?
    /// 请求替换净化：阅读页弹输入框填替换词后建规则。
    var onPurifyRequest: ((String) -> Void)?
    var onToast: ((String) -> Void)?
    /// 正文单点转发（窗口坐标）：可选文本视图会吞掉单点，
    /// 阅读页靠它呼出/隐藏按钮；长按选字不受影响。
    var onTap: ((CGPoint) -> Void)?
}

private struct ReaderTextActionsKey: EnvironmentKey {
    static let defaultValue = ReaderTextActions()
}

extension EnvironmentValues {
    var readerTextActions: ReaderTextActions {
        get { self[ReaderTextActionsKey.self] }
        set { self[ReaderTextActionsKey.self] = newValue }
    }
}

/// 单段正文（text 已是 displayParagraph 结果）。
/// 原生可选文本：长按选字 + 拖动手柄，菜单含拷贝/书签/高亮/替换净化/查询/搜索。
struct ReaderParagraphText: View, Equatable {
    var text: String
    var settings: ReaderSettings
    var inkColor: Color
    @Environment(\.readerTextActions) private var actions
    static func == (lhs: ReaderParagraphText, rhs: ReaderParagraphText) -> Bool {
        lhs.text == rhs.text && lhs.settings == rhs.settings
            && lhs.inkColor == rhs.inkColor
    }
    var body: some View {
        let baseFont = ReaderFontOption.uiFont(name: settings.fontName,
                                               size: settings.fontSize,
                                               weight: settings.fontWeight)
        ReaderSelectableText(
            text: ReaderTextStyling.attributed(
                text, settings: settings, bookId: actions.bookId,
                baseFont: baseFont, baseColor: UIColor(inkColor),
                lineSpacing: settings.lineSpacing, justified: settings.justify),
            font: baseFont,
            color: UIColor(inkColor),
            lineSpacing: settings.lineSpacing,
            justified: settings.justify,
            actions: actions)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 可选正文文本视图：UITextView 不可编辑可选取，长按出原生选区与菜单。
struct ReaderSelectableText: UIViewRepresentable {
    var text: NSAttributedString
    var font: UIFont
    var color: UIColor
    var lineSpacing: Double
    var justified: Bool
    var actions: ReaderTextActions

    func makeCoordinator() -> Coordinator { Coordinator(actions: actions) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.tintColor = UIColor(ReaderV18.accent)
        view.delegate = context.coordinator
        // 单点转发给阅读页（呼出/隐藏按钮）：不取消触摸、不挡长按选字。
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        view.attributedText = text
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        view.setContentHuggingPriority(.required, for: .vertical)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.actions = actions
        // 属性串在 ReaderTextStyling 一处构建完整（基础+高亮），
        // 这里只比对视图现值：不同就整串赋值，不再枚举补色。
        if let current = view.attributedText, current.isEqual(to: text) {
            return
        }
        view.attributedText = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let size = uiView.sizeThatFits(
            CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view as? UITextView,
                  view.selectedTextRange == nil
                    || view.selectedTextRange?.isEmpty == true
            else { return }
            actions.onTap?(recognizer.location(in: nil))
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        var actions: ReaderTextActions
        var lastRendered: NSAttributedString?
        var font: UIFont?
        var justified: Bool?
        var color: UIColor?
        var lineSpacing: Double?
        init(actions: ReaderTextActions) { self.actions = actions }

        /// 长按选区菜单：拷贝 / 书签 / 高亮 / 替换净化 / 查询 / 搜索。
        func textView(_ textView: UITextView,
                      editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            let full = textView.text as NSString
            guard range.location != NSNotFound,
                  NSMaxRange(range) <= full.length else { return nil }
            let selected = full.substring(with: range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return nil }
            var items: [UIMenuElement] = [
                UIAction(title: "拷贝", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                    UIPasteboard.general.string = selected
                    self?.actions.onToast?("已拷贝")
                },
            ]
            if let onBookmark = actions.onBookmark {
                items.append(UIAction(
                    title: "书签", image: UIImage(systemName: "bookmark")) { _ in
                    onBookmark(selected)
                })
            }
            if let onHighlight = actions.onHighlight {
                items.append(UIAction(
                    title: "高亮", image: UIImage(systemName: "highlighter")) { _ in
                    onHighlight(selected)
                })
            }
            if let onPurify = actions.onPurifyRequest {
                items.append(UIAction(
                    title: "替换净化",
                    image: UIImage(systemName: "text.badge.minus")) { _ in
                    onPurify(selected)
                })
            }
            items.append(UIAction(
                title: "查询", image: UIImage(systemName: "character.book.closed")) { [weak self] _ in
                self?.lookup(selected)
            })
            items.append(UIAction(
                title: "搜索", image: UIImage(systemName: "magnifyingglass")) { _ in
                let query = selected.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) ?? selected
                if let url = URL(string: "https://www.bing.com/search?q=\(query)") {
                    UIApplication.shared.open(url)
                }
            })
            return UIMenu(children: items)
        }

        /// 查询：系统词典有释义走词典页，没有则打开网页搜索，不装样子。
        private func lookup(_ term: String) {
            let word = String(term.prefix(30))
            if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: word) {
                let vc = UIReferenceLibraryViewController(term: word)
                Self.topViewController()?.present(vc, animated: true)
            } else {
                let query = word.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) ?? word
                if let url = URL(string: "https://www.bing.com/search?q=\(query)") {
                    UIApplication.shared.open(url)
                }
            }
        }

        private static func topViewController() -> UIViewController? {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }.first
            var vc = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
            while let presented = vc?.presentedViewController { vc = presented }
            return vc
        }
    }
}

// MARK: - 高亮规则编辑器（对齐 Flutter 版）

extension UIColor {
    convenience init(argb: Int, alpha: CGFloat = 1) {
        self.init(red: CGFloat((argb >> 16) & 0xFF) / 255,
                  green: CGFloat((argb >> 8) & 0xFF) / 255,
                  blue: CGFloat(argb & 0xFF) / 255,
                  alpha: alpha)
    }
}

extension Color {
    init(argb: Int) {
        self.init(
            red: Double((argb >> 16) & 0xFF) / 255,
            green: Double((argb >> 8) & 0xFF) / 255,
            blue: Double(argb & 0xFF) / 255)
    }
}

struct HighlightRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: HighlightRule
    var bookId: String?
    var bookTitle: String?
    var sampleText: String
    var ink: Color
    var muted: Color
    var tileBg: Color
    var onSave: (HighlightRule) -> Void

    private static let sample = """
    第十二章 山海有信
    “晚风起时，灯火照亮旧巷。”她轻声说（心里却想着远方）。
    诗曰：山海有信，岁岁长安。故事仍在继续。
    """

    private var hits: Int {
        ReaderTextStyling.highlightHitCount(
            in: sampleText.isEmpty ? Self.sample : sampleText, rule: rule)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("实时预览").font(.caption2).foregroundStyle(muted)
                        Text(AttributedString(ReaderTextStyling.attributed(
                            Self.sample,
                            settings: previewSettings, bookId: nil)))
                            .font(.system(size: 15))
                            .foregroundStyle(ink)
                        Text(rule.patternValid
                             ? "当前章节命中 \(hits) 处"
                             : "正则表达式有误，修正后才生效")
                            .font(.caption)
                            .foregroundStyle(rule.patternValid
                                             ? ReaderV18.accent : Color.red)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tileBg))

                    TextField("规则名称", text: $rule.name)
                        .textFieldStyle(.roundedBorder)
                    TextField(rule.isRegex ? "匹配正则" : "匹配文字",
                              text: $rule.pattern, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...3)
                    toggle("正则表达式", $rule.isRegex)

                    Text("作用范围").font(.system(size: 13)).foregroundStyle(ink)
                    HStack(spacing: 6) {
                        chip("全部书籍", selected: rule.scope != "current") {
                            rule.scope = "all"; rule.bookId = nil
                        }
                        chip(bookTitle.map { "当前书籍《\($0)》" } ?? "当前书籍",
                             selected: rule.scope == "current") {
                            rule.scope = "current"; rule.bookId = bookId
                        }
                    }

                    colorRow("文字色", value: $rule.textColor)
                    colorRow("底色", value: $rule.bgColor)

                    Text("底纹").font(.system(size: 13)).foregroundStyle(ink)
                    HStack(spacing: 6) {
                        ForEach([("none", "纯色"), ("dots", "圆点底纹"),
                                 ("grid", "方格卡片"), ("wave", "波浪底纹"),
                                 ("ink", "水墨晕染")], id: \.0) { item in
                            chip(item.1, selected: rule.texture == item.0) {
                                rule.texture = item.0
                            }
                        }
                    }
                    toggle("下划线", $rule.underline)
                    toggle("边框", $rule.border)
                    toggle("加粗", $rule.bold)
                    HStack(spacing: 10) {
                        Text("字号倍率").font(.system(size: 13))
                            .foregroundStyle(ink).frame(width: 64, alignment: .leading)
                        Slider(value: $rule.fontScale, in: 0.7...2.2, step: 0.1)
                            .tint(ReaderV18.accent)
                        Text(String(format: "%.2fx", rule.fontScale))
                            .font(.caption).foregroundStyle(muted)
                            .monospacedDigit()
                    }
                    HStack(spacing: 6) {
                        chip("保持行内", selected: !rule.ownLine) {
                            rule.ownLine = false
                        }
                        chip("独占一行", selected: rule.ownLine) {
                            rule.ownLine = true
                        }
                    }
                    toggle("首字下沉", $rule.dropCap)
                    Text("段落命中时首字放大（倍率即下沉字号）")
                        .font(.caption2).foregroundStyle(muted)

                    Button("保存规则") {
                        guard !rule.pattern.trimmingCharacters(
                            in: .whitespaces).isEmpty else { return }
                        onSave(rule)
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(ReaderV18.accent))
                    .foregroundStyle(Color.white)
                    .buttonStyle(.plain)
                }
                .padding(20)
            }
            .navigationTitle("编辑高亮规则")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var previewSettings: ReaderSettings {
        var settings = ReaderSettings()
        var preview = rule
        preview.enabled = true
        preview.scope = "all"
        preview.bookId = nil
        settings.highlightRules = [preview]
        settings.firstLineIndent = false
        return settings
    }

    private func chip(_ title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(selected ? ReaderV18.accent : tileBg))
                .foregroundStyle(selected ? Color.white : muted)
        }.buttonStyle(.plain)
    }

    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 14)).foregroundStyle(ink)
            Spacer()
            Toggle("", isOn: value).labelsHidden().tint(Color.green)
                .scaleEffect(0.9)
        }
    }

    private func colorRow(_ title: String, value: Binding<Int?>) -> some View {
        let palette: [Int?] = [
            nil, 0xFFB45A32, 0xFF2E7D5B, 0xFF2E6E8E, 0xFF6C4BD8,
            0xFF9C3B2E, 0xFF8A6D3B, 0xFFF6D365, 0xFFF2A0B5,
            0xFFE9E4FB, 0xFFE4EFE6, 0xFFF6ECD4,
        ]
        return HStack(spacing: 8) {
            Text(title).font(.system(size: 13)).foregroundStyle(ink)
                .frame(width: 44, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(Array(palette.enumerated()), id: \.offset) { _, color in
                        Button { value.wrappedValue = color } label: {
                            ZStack {
                                Circle()
                                    .fill(color.map { Color(argb: $0) }
                                          ?? Color.clear)
                                    .frame(width: 26, height: 26)
                                    .overlay(Circle().stroke(
                                        value.wrappedValue == color
                                            ? ReaderV18.accent : muted.opacity(0.35),
                                        lineWidth: value.wrappedValue == color
                                            ? 2 : 0.8))
                                if color == nil {
                                    Image(systemName: "slash.circle")
                                        .font(.system(size: 13))
                                        .foregroundStyle(muted)
                                }
                            }
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}
