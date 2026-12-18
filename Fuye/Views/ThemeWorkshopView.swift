import SwiftUI
import UniformTypeIdentifiers

/// 主题工坊：预设一键整套应用、自定义编辑保存（同名提示覆盖、不产生重复）、
/// 自定义可删除、JSON 导入（文本粘贴/文件）与导出（分享/复制）。
/// 应用后阅读页、「我的」与本页立即整套换色（配色/纸纹/图标风格/圆角）。
struct ThemeWorkshopView: View {
    @ObservedObject private var themeStore = ThemePackStore.shared
    @State private var draft: ThemePack = .yueli
    @State private var statusMessage: String?
    @State private var importText = ""
    @State private var showFileImporter = false
    @State private var pendingImport: [ThemePack] = []
    @State private var packToDelete: ThemePack?
    @State private var activeAlert: WorkshopAlert?

    private enum WorkshopAlert {
        case overwriteSave, overwriteImport, deletePack, renameNeeded
    }

    private var pack: ThemePack { themeStore.current }
    private var draftIsDirty: Bool { draft != pack }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                previewCard
                // 自制入口放最前：新建一套自己的图标/配色/纸纹存主题包。
                Button {
                    var fresh = themeStore.current
                    fresh.id = UUID().uuidString
                    fresh.isPreset = false
                    fresh.name = "我的主题"
                    draft = fresh
                    statusMessage = "已新建草稿：在下方改图标/配色/纸纹，保存即成主题包"
                } label: {
                    Label("自制新主题", systemImage: "paintbrush.pointed.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                }
                .systemGlassButton(prominent: true)
                .tint(pack.accent)
                sectionTitle("自制主题（图标 / 配色 / 纸纹）")
                editorCard
                sectionTitle("我的主题")
                if themeStore.customPacks.isEmpty {
                    Text("还没有自定义主题：在上方编辑区改一套保存，或导入 JSON。")
                        .font(.subheadline).foregroundStyle(pack.secondary)
                } else {
                    packGrid(themeStore.customPacks)
                }
                sectionTitle("预设主题")
                packGrid(ThemePack.presets)
                sectionTitle("导入 / 导出")
                importExportCard
                if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(pack.accent)
                }
            }
            .padding(18)
            .padding(.bottom, 40)
        }
        .background(ThemePaperBackground(pack: pack))
        .navigationTitle("主题工坊")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Yueli.background, for: .navigationBar)
        // 系统预设跟随系统深浅色（nil），其它包按包的深/浅走。
        .toolbarColorScheme(pack.isSystemPreset ? nil : (pack.isDark ? .dark : .light),
                            for: .navigationBar)
        .preferredColorScheme(pack.isSystemPreset ? nil : (pack.isDark ? .dark : .light))
        .onAppear { draft = themeStore.current }
        .alert(alertTitle, isPresented: Binding(
            get: { activeAlert != nil },
            set: { if !$0 { activeAlert = nil } })) {
            alertButtons
        } message: {
            Text(alertMessage)
        }
        .sheet(isPresented: $showFileImporter) {
            DocumentPicker(allowsMultipleSelection: false) { urls in
                showFileImporter = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    handleFileImport(.success(urls))
                }
            } onCancel: { showFileImporter = false }
            .ignoresSafeArea()
        }
    }

    // MARK: 预览（编辑中实时预览草稿，未保存不影响界面）

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("浮页")
                    .font(.system(size: 20, weight: .bold, design: .serif))
                    .foregroundStyle(draft.ink)
                Spacer()
                Text(draftIsDirty ? "\(draft.name) · 预览未应用" : "\(draft.name) · 当前主题")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(draft.accent))
            }
            Text("月下翻页，字里行间都是风。段评气泡跟在段落末尾，本章说在章末等你。")
                .font(.subheadline).foregroundStyle(draft.ink)
            HStack(spacing: 6) {
                Text("这一段的想法，都收在这里")
                    .font(.caption).foregroundStyle(draft.secondary)
                HStack(spacing: 3) {
                    Image(systemName: draft.iconStyle.symbol("text.bubble"))
                        .font(.system(size: 10, weight: .semibold))
                    Text("12").font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(draft.accent)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Capsule().fill(draft.accent.opacity(0.14)))
                .overlay(Capsule().stroke(draft.accent.opacity(0.35), lineWidth: 0.7))
                Spacer()
            }
            HStack(spacing: 22) {
                ForEach([("home", "house"), ("shelf", "books.vertical"),
                         ("discover", "safari"), ("mine", "person")],
                        id: \.0) { slot, fallback in
                    Image(systemName: draft.iconSymbol(slot: slot, fallback: fallback))
                        .font(.system(size: 19, weight: draft.iconStyle.weight))
                        .foregroundStyle(slot == "home" ? draft.accent : draft.secondary)
                }
                Spacer()
                Text("圆角 \(Int(draft.cornerRadius)) · \(draft.paperTexture.label) · \(draft.iconStyle.label)")
                    .font(.caption2).foregroundStyle(draft.secondary)
            }
        }
        .padding(16)
        .background(ThemePaperBackground(pack: draft, expandsToSafeArea: false))
        .clipShape(RoundedRectangle(cornerRadius: draft.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: draft.cornerRadius, style: .continuous)
            .stroke(draft.border, lineWidth: 0.8))
    }

    // MARK: 主题列表

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 17, weight: .bold, design: .serif))
            .foregroundStyle(pack.ink)
    }

    private func packGrid(_ packs: [ThemePack]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(packs) { item in
                packCard(item)
            }
        }
    }

    private func packCard(_ item: ThemePack) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                themeStore.apply(item)
                draft = item
                statusMessage = "已应用「\(item.name)」"
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        swatch(item.background, border: item.border)
                        swatch(item.paper, border: item.border)
                        swatch(item.accent, border: item.border)
                        swatch(item.ink, border: item.border)
                        Spacer()
                        if themeStore.isCurrent(item) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(item.accent)
                        }
                    }
                    Text(item.name)
                        .font(.headline).foregroundStyle(item.ink)
                    Text("\(item.isPreset ? "预设" : "自定义") · \(item.paperTexture.label) · \(item.iconStyle.label)")
                        .font(.caption2).foregroundStyle(item.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: item.cornerRadius, style: .continuous)
                    .fill(item.paper))
                .overlay(RoundedRectangle(cornerRadius: item.cornerRadius, style: .continuous)
                    .stroke(themeStore.isCurrent(item) ? item.accent : item.border,
                            lineWidth: themeStore.isCurrent(item) ? 1.6 : 0.8))
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    loadAsTemplate(item)
                } label: {
                    Label(item.isPreset ? "以此为模板编辑" : "编辑", systemImage: "pencil")
                }
                ShareLink(item: themeStore.exportJSON(item)) {
                    Label("导出 JSON", systemImage: "square.and.arrow.up")
                }
                if !item.isPreset {
                    Button(role: .destructive) {
                        packToDelete = item
                        activeAlert = .deletePack
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(item.secondary)
                    .padding(8)
            }
        }
    }

    private func swatch(_ color: Color, border: Color) -> some View {
        Circle().fill(color)
            .frame(width: 20, height: 20)
            .overlay(Circle().stroke(border, lineWidth: 0.8))
    }

    private func loadAsTemplate(_ item: ThemePack) {
        draft = item
        if item.isPreset {
            // 预设不可覆盖，模板先改名，保存即成为自己的主题。
            draft.name = item.name + "·自定"
        }
        statusMessage = "已载入编辑区：\(draft.name)"
    }

    // MARK: 编辑区

    private struct ColorRow: Identifiable {
        var title: String
        var keyPath: WritableKeyPath<ThemePack, String>
        var supportsOpacity: Bool
        var id: String { title }
    }

    private var colorRows: [ColorRow] {
        [ColorRow(title: "背景", keyPath: \.backgroundHex, supportsOpacity: false),
         ColorRow(title: "纸面", keyPath: \.paperHex, supportsOpacity: false),
         ColorRow(title: "强调", keyPath: \.accentHex, supportsOpacity: false),
         ColorRow(title: "文字", keyPath: \.inkHex, supportsOpacity: false),
         ColorRow(title: "次要文字", keyPath: \.secondaryHex, supportsOpacity: false),
         ColorRow(title: "描边", keyPath: \.borderHex, supportsOpacity: true)]
    }

    private var editorCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text("名称").font(.subheadline).foregroundStyle(pack.ink)
                    TextField("主题名", text: $draft.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(pack.ink)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(pack.paper))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(pack.border, lineWidth: 0.8))
                }
                ForEach(colorRows) { row in
                    HStack {
                        Text(row.title).font(.subheadline).foregroundStyle(pack.ink)
                        Text(draft[keyPath: row.keyPath])
                            .font(.caption.monospaced()).foregroundStyle(pack.secondary)
                        Spacer()
                        ColorPicker("", selection: Binding(
                            get: { Color(themeHex: draft[keyPath: row.keyPath]) },
                            set: { draft[keyPath: row.keyPath] = $0.themeHexString }),
                            supportsOpacity: row.supportsOpacity)
                            .labelsHidden()
                    }
                }
                HStack(spacing: 12) {
                    Text("圆角").font(.subheadline).foregroundStyle(pack.ink)
                    Slider(value: $draft.cornerRadius, in: 0...32, step: 1)
                        .tint(pack.accent)
                    Text("\(Int(draft.cornerRadius))")
                        .font(.caption).foregroundStyle(pack.secondary)
                        .frame(width: 28)
                }
                HStack {
                    Text("纸纹").font(.subheadline).foregroundStyle(pack.ink)
                    Spacer()
                    Picker("纸纹", selection: $draft.paperTexture) {
                        ForEach(ThemePaperTexture.allCases, id: \.self) { texture in
                            Text(texture.label).tag(texture)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 232)
                }
                HStack {
                    Text("图标").font(.subheadline).foregroundStyle(pack.ink)
                    Spacer()
                    Picker("图标", selection: $draft.iconStyle) {
                        ForEach(ThemeIconStyle.allCases, id: \.self) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 232)
                }
                iconDesignRows
                HStack {
                    Text("深色主题").font(.subheadline).foregroundStyle(pack.ink)
                    Spacer()
                    Toggle("", isOn: $draft.isDark).labelsHidden().tint(pack.accent)
                }
                HStack(spacing: 12) {
                    Button("保存并应用") { saveDraft() }
                        .systemGlassButton(prominent: true)
                        .tint(pack.accent)
                    Button("重置编辑") {
                        draft = themeStore.current
                        statusMessage = nil
                    }
                    .systemGlassButton()
                    .tint(pack.secondary)
                    Spacer()
                }
            }
            .padding(16)
        }
    }

    // MARK: 导入 / 导出

    private var importExportCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ShareLink(item: themeStore.exportJSON(pack)) {
                        Label("导出当前主题", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                    }
                    .systemGlassButton()
                    .tint(pack.accent)
                    Button {
                        UIPasteboard.general.string = themeStore.exportJSON(pack)
                        statusMessage = "已复制「\(pack.name)」的 JSON"
                    } label: {
                        Label("复制 JSON", systemImage: "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                    }
                    .systemGlassButton()
                    .tint(pack.accent)
                    Spacer()
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $importText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(pack.ink)
                        .scrollContentBackground(.hidden)
                        .frame(height: 110)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(pack.paper))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(pack.border, lineWidth: 0.8))
                    if importText.isEmpty {
                        Text("粘贴主题包 JSON 到这里导入…")
                            .font(.caption).foregroundStyle(pack.secondary)
                            .padding(.horizontal, 14).padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
                HStack(spacing: 12) {
                    Button("从文本导入") { handleImportText(importText) }
                        .systemGlassButton(prominent: true)
                        .tint(pack.accent)
                        .disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("从文件导入") { showFileImporter = true }
                        .systemGlassButton()
                        .tint(pack.accent)
                    Spacer()
                }
                Text("导入同名主题会先提示覆盖；导入后自动应用第一个主题。")
                    .font(.caption2).foregroundStyle(pack.secondary)
            }
            .padding(16)
        }
    }

    // MARK: 动作

    private func saveDraft() {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            statusMessage = "先给主题起个名字"
            return
        }
        let isExistingCustom = themeStore.customPacks.contains { $0.id == draft.id }
        if themeStore.preset(named: name) != nil, !isExistingCustom {
            activeAlert = .renameNeeded
            return
        }
        switch themeStore.saveCustom(draft, overwrite: false) {
        case .saved(let saved):
            themeStore.apply(saved)
            draft = saved
            statusMessage = "已保存并应用「\(saved.name)」"
        case .needsOverwrite:
            activeAlert = .overwriteSave
        case .invalidName:
            statusMessage = "先给主题起个名字"
        }
    }

    private func confirmOverwriteSave() {
        if case .saved(let saved) = themeStore.saveCustom(draft, overwrite: true) {
            themeStore.apply(saved)
            draft = saved
            statusMessage = "已覆盖保存并应用「\(saved.name)」"
        }
    }

    private func handleImportText(_ text: String) {
        do {
            let packs = try themeStore.parseImport(text)
            let conflicts = packs.filter { themeStore.customPack(named: $0.name) != nil }
            if conflicts.isEmpty {
                finishImport(packs, overwrite: false)
            } else {
                pendingImport = packs
                activeAlert = .overwriteImport
            }
        } catch {
            statusMessage = "导入失败：不是有效的主题包 JSON"
        }
    }

    private func finishImport(_ packs: [ThemePack], overwrite: Bool) {
        let imported = themeStore.importPacks(packs, overwrite: overwrite)
        if let first = imported.first {
            themeStore.apply(first)
            draft = first
            statusMessage = imported.count > 1
                ? "已导入 \(imported.count) 个主题并应用「\(first.name)」"
                : "已导入并应用「\(first.name)」"
            importText = ""
        } else {
            statusMessage = "没有可导入的主题（同名已跳过）"
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure = result {
                statusMessage = "导入失败：文件读取出错"
            }
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            statusMessage = "导入失败：文件不是 UTF-8 文本"
            return
        }
        handleImportText(text)
    }

    // MARK: 弹窗（单 alert 状态机，避免多 alert 互相吞噬）

    private var alertTitle: String {
        switch activeAlert {
        case .overwriteSave: return "同名主题已存在"
        case .overwriteImport: return "导入将覆盖同名主题"
        case .deletePack: return "删除主题"
        case .renameNeeded: return "与预设同名"
        case nil: return ""
        }
    }

    private var alertMessage: String {
        switch activeAlert {
        case .overwriteSave:
            return "已有自定义主题「\(draft.name)」，覆盖保存？不会产生重复主题。"
        case .overwriteImport:
            let names = pendingImport
                .filter { themeStore.customPack(named: $0.name) != nil }
                .map(\.name).joined(separator: "、")
            return "「\(names)」与已有主题同名，覆盖导入？"
        case .deletePack:
            return "删除「\(packToDelete?.name ?? "")」？\(packToDelete.map { themeStore.isCurrent($0) } == true ? "它是当前主题，删除后回到月璃。" : "")"
        case .renameNeeded:
            return "「\(draft.name)」是预设主题名，预设不可覆盖。改个名字再保存。"
        case nil:
            return ""
        }
    }

    @ViewBuilder
    private var alertButtons: some View {
        switch activeAlert {
        case .overwriteSave:
            Button("覆盖保存", role: .destructive) { confirmOverwriteSave() }
            Button("取消", role: .cancel) {}
        case .overwriteImport:
            Button("覆盖导入", role: .destructive) {
                finishImport(pendingImport, overwrite: true)
                pendingImport = []
            }
            Button("取消", role: .cancel) { pendingImport = [] }
        case .deletePack:
            Button("删除", role: .destructive) {
                if let target = packToDelete {
                    themeStore.delete(target)
                    if draft.id == target.id { draft = themeStore.current }
                    statusMessage = "已删除「\(target.name)」"
                }
                packToDelete = nil
            }
            Button("取消", role: .cancel) { packToDelete = nil }
        case .renameNeeded:
            Button("知道了", role: .cancel) {}
        case nil:
            Button("好", role: .cancel) {}
        }
    }
}


// MARK: - 自制图标选择
extension ThemeWorkshopView {
    private var iconSlots: [(slot: String, title: String, fallback: String,
                             choices: [String])] {
        [("home", "首页图标", "house",
          ["house", "moon", "sun.max", "sparkles", "leaf", "flame", "star", "heart"]),
         ("shelf", "藏书图标", "books.vertical",
          ["books.vertical", "book", "book.closed", "bookmark", "archivebox", "tray.full", "rectangle.stack", "text.book.closed"]),
         ("discover", "发现图标", "safari",
          ["safari", "compass", "globe", "map", "binoculars", "eye", "wand.and.stars", "paperplane"]),
         ("mine", "我的图标", "person",
          ["person", "person.crop.circle", "face.smiling", "crown", "gearshape", "slider.horizontal.3", "person.badge.key", "heart.circle"])]
    }

    @ViewBuilder
    var iconDesignRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("自制图标（点选替换，保存随主题包整套生效）")
                .font(.subheadline.weight(.semibold)).foregroundStyle(pack.ink)
            ForEach(iconSlots, id: \.slot) { item in
                HStack(spacing: 10) {
                    Text(item.title).font(.caption).foregroundStyle(pack.secondary)
                        .frame(width: 58, alignment: .leading)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(item.choices, id: \.self) { symbol in
                                let selected = (draft.customIcons[item.slot]
                                    ?? item.fallback) == symbol
                                Button {
                                    draft.customIcons[item.slot] = symbol
                                } label: {
                                    Image(systemName: draft.iconStyle.symbol(symbol))
                                        .font(.system(size: 17,
                                                      weight: draft.iconStyle.weight))
                                        .frame(width: 38, height: 38)
                                        .background(RoundedRectangle(
                                            cornerRadius: 11, style: .continuous)
                                            .fill(selected ? pack.accent.opacity(0.18)
                                                  : pack.paper))
                                        .overlay(RoundedRectangle(
                                            cornerRadius: 11, style: .continuous)
                                            .stroke(selected ? pack.accent : pack.border,
                                                    lineWidth: selected ? 1.6 : 0.8))
                                        .foregroundStyle(selected ? pack.accent : pack.ink)
                                }.buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }
}
