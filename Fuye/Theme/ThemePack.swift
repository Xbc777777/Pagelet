import SwiftUI

/// 主题包运行时：预设 + 自定义包 + 当前应用状态（可观察，界面实时换色）。
///
/// 接入方式说明（本阶段文件范围所限）：Yueli 仍是静态色、RootView/FuyeApp 未注入环境对象，
/// 因此当前主题通过 ThemePackStore.shared 单例被阅读页 / 我的 / 主题工坊以 @ObservedObject
/// 直接观察，应用后这三处界面立即整套换色（配色/纸纹/圆角/图标风格）。
/// 全局接通只需后续两步、现有调用点零改动：
/// 1. YueliTheme.swift 把 Yueli 的 static let 改为计算属性，读 ThemePackStore.shared.current 对应色；
/// 2. RootView 以 @ObservedObject 观察 ThemePackStore.shared，主题变化时整树重绘。
/// 在此之前，发现/藏书/首页等页仍是月璃静态色，如实如此，不假装已全局生效。

// MARK: - 颜色工具

extension Color {
    /// "#RRGGBB" / "#RRGGBBAA"（可带 #）；非法字符串回退奶油白，不崩、不出怪色。
    init(themeHex hex: String) {
        let c = ThemeHex.components(hex) ?? (0.980, 0.965, 0.933, 1.0)
        self.init(red: c.r, green: c.g, blue: c.b, opacity: c.a)
    }

    /// 当前颜色的十六进制串（工坊 ColorPicker 编辑后写回主题包）。
    var themeHexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { min(max(Int((v * 255).rounded()), 0), 255) }
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
        }
        return String(format: "#%02X%02X%02X%02X", byte(r), byte(g), byte(b), byte(a))
    }
}

enum ThemeHex {
    static func components(_ hex: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8,
              let value = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            return (Double((value >> 16) & 0xFF) / 255,
                    Double((value >> 8) & 0xFF) / 255,
                    Double(value & 0xFF) / 255, 1)
        }
        return (Double((value >> 24) & 0xFF) / 255,
                Double((value >> 16) & 0xFF) / 255,
                Double((value >> 8) & 0xFF) / 255,
                Double(value & 0xFF) / 255)
    }

    static func isValid(_ hex: String) -> Bool { components(hex) != nil }

    /// 按系数压暗/提亮（背景渐变尾色用），非法输入原样返回。
    static func scaled(_ hex: String, by factor: Double) -> String {
        guard let c = components(hex) else { return hex }
        func byte(_ v: Double) -> Int { min(max(Int((v * factor * 255).rounded()), 0), 255) }
        return String(format: "#%02X%02X%02X", byte(c.r), byte(c.g), byte(c.b))
    }
}

// MARK: - 主题包颜色与图标风格

extension ThemePack {
    var background: Color { Color(themeHex: backgroundHex) }
    var paper: Color { Color(themeHex: paperHex) }
    var accent: Color { Color(themeHex: accentHex) }
    var ink: Color { Color(themeHex: inkHex) }
    var secondary: Color { Color(themeHex: secondaryHex) }
    var border: Color { Color(themeHex: borderHex) }

    /// 背景渐变：纸面 → 底色 → 底色微压暗（与月璃 DawnBackground 同构，颜色随包走）。
    var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [paper, background, Color(themeHex: ThemeHex.scaled(backgroundHex, by: isDark ? 1.12 : 0.965))],
            startPoint: .top, endPoint: .bottom)
    }
}

extension ThemeIconStyle {
    /// 已知有 .fill 变体的图标基名；细线风格用描线版，其余用实心版。
    private static let fillable: Set<String> = [
        "house", "books.vertical", "safari", "person", "paintpalette",
        "book", "text.bubble", "bubble.left", "heart", "bookmark", "gearshape",
    ]

    func symbol(_ base: String) -> String {
        let name = base.hasSuffix(".fill") ? String(base.dropLast(5)) : base
        switch self {
        case .line:
            return name
        case .glass, .solid:
            return Self.fillable.contains(name) ? name + ".fill" : name
        }
    }

    var weight: Font.Weight {
        switch self {
        case .glass: return .semibold
        case .line: return .regular
        case .solid: return .bold
        }
    }
}

// MARK: - 预设

extension ThemePack {
    /// 月璃：与现有 Yueli 静态色逐值一致（奶油白底、清新中绿强调），默认包。
    static let yueli = ThemePack(
        id: "preset.yueli", name: "月璃", isPreset: true,
        backgroundHex: "#FAF6EE", paperHex: "#FBF8F1", accentHex: "#2E9E7B",
        inkHex: "#2B2620", secondaryHex: "#8A7F70", borderHex: "#D9CCB88C",
        cornerRadius: 20, paperTexture: .grain, iconStyle: .glass, isDark: false)

    static let qingci = ThemePack(
        id: "preset.qingci", name: "青瓷", isPreset: true,
        backgroundHex: "#E9F1EC", paperHex: "#F4F8F4", accentHex: "#4A8B7F",
        inkHex: "#22332E", secondaryHex: "#6E8378", borderHex: "#B9CFC499",
        cornerRadius: 16, paperTexture: .none, iconStyle: .line, isDark: false)

    static let yehang = ThemePack(
        id: "preset.yehang", name: "夜航", isPreset: true,
        backgroundHex: "#10151D", paperHex: "#161D28", accentHex: "#63B3A4",
        inkHex: "#E6E1D5", secondaryHex: "#9AA3AD", borderHex: "#33404F99",
        cornerRadius: 20, paperTexture: .none, iconStyle: .glass, isDark: true)

    static let nuanzhi = ThemePack(
        id: "preset.nuanzhi", name: "暖纸", isPreset: true,
        backgroundHex: "#F6EAD8", paperHex: "#FBF3E2", accentHex: "#C07A3E",
        inkHex: "#3A2C20", secondaryHex: "#96826C", borderHex: "#DEC7A499",
        cornerRadius: 12, paperTexture: .fibers, iconStyle: .solid, isDark: false)

    static let presets: [ThemePack] = [.yueli, .qingci, .yehang, .nuanzhi]
}

// MARK: - 存储

enum ThemeSaveResult {
    case saved(ThemePack)
    /// 已有同名自定义包，需用户确认覆盖后以 overwrite: true 重试；不产生重复包。
    case needsOverwrite(existingName: String)
    case invalidName
}

enum ThemeImportError: LocalizedError {
    case invalidJSON
    var errorDescription: String? { "不是有效的主题包 JSON" }
}

/// 仅供 UI 主线程访问（与 SwiftUI 观察同线程）；不标 @MainActor，
/// 以便后续 Yueli 计算属性等非隔离调用点可直接读 current。
final class ThemePackStore: ObservableObject {
    static let shared = ThemePackStore()

    @Published private(set) var current: ThemePack
    @Published private(set) var customPacks: [ThemePack] = []

    private init() {
        let customs = Persistence.load([ThemePack].self, name: "themeCustomPacks", fallback: [])
        let currentId = Persistence.load([String].self, name: "themeCurrentId", fallback: []).first
        customPacks = customs
        current = ThemePack.presets.first { $0.id == currentId }
            ?? customs.first { $0.id == currentId }
            ?? .yueli
    }

    var allPacks: [ThemePack] { ThemePack.presets + customPacks }

    /// 一键整套应用。pack 须来自 allPacks 或已保存的自定义包。
    func apply(_ pack: ThemePack) {
        current = pack
        Persistence.save([pack.id], name: "themeCurrentId")
    }

    func isCurrent(_ pack: ThemePack) -> Bool { current.id == pack.id }

    private func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func customPack(named name: String, excludingId: String? = nil) -> ThemePack? {
        let key = normalizedName(name)
        return customPacks.first { normalizedName($0.name) == key && $0.id != excludingId }
    }

    func preset(named name: String) -> ThemePack? {
        let key = normalizedName(name)
        return ThemePack.presets.first { normalizedName($0.name) == key }
    }

    /// 保存自定义包：同名（且不是它自己）先返回 needsOverwrite，用户确认后 overwrite 重试，
    /// 覆盖时保留被覆盖包的 id、并移除草稿原条目，列表里永远只有一个同名包。
    /// 保存成功不自动应用，由调用方决定（工坊为「保存并应用」）。
    func saveCustom(_ draft: ThemePack, overwrite: Bool) -> ThemeSaveResult {
        var pack = Self.sanitized(draft)
        guard !pack.name.isEmpty else { return .invalidName }
        if let conflict = customPack(named: pack.name, excludingId: pack.id) {
            guard overwrite else { return .needsOverwrite(existingName: conflict.name) }
            pack.id = conflict.id
            customPacks.removeAll { $0.id == conflict.id || $0.id == draft.id }
            customPacks.append(pack)
        } else if let index = customPacks.firstIndex(where: { $0.id == pack.id }) {
            customPacks[index] = pack
        } else {
            if ThemePack.presets.contains(where: { $0.id == pack.id }) {
                pack.id = UUID().uuidString
            }
            customPacks.append(pack)
        }
        persistCustomPacks()
        if current.id == pack.id { current = pack }
        return .saved(pack)
    }

    /// 删除自定义包（预设不可删）；删的是当前包则回落月璃。
    func delete(_ pack: ThemePack) {
        guard !pack.isPreset else { return }
        customPacks.removeAll { $0.id == pack.id }
        persistCustomPacks()
        if current.id == pack.id { apply(.yueli) }
    }

    // MARK: 导入 / 导出

    func exportJSON(_ pack: ThemePack) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(pack),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// 解析导入文本（单个主题包对象或数组），只解析不入库；同名冲突由调用方确认后再 importPacks。
    func parseImport(_ text: String) throws -> [ThemePack] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { throw ThemeImportError.invalidJSON }
        // 结构校验：容错解码会把 {} 也解成默认主题，必须先确认真是主题包形状。
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw ThemeImportError.invalidJSON
        }
        let dicts: [[String: Any]]
        if let single = object as? [String: Any] { dicts = [single] }
        else if let many = object as? [[String: Any]], !many.isEmpty { dicts = many }
        else { throw ThemeImportError.invalidJSON }
        for dict in dicts {
            let hasName = (dict["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let hasColors = dict["accentHex"] is String && dict["paperHex"] is String
            guard hasName || hasColors else { throw ThemeImportError.invalidJSON }
        }
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(ThemePack.self, from: data) {
            return [Self.sanitized(single)]
        }
        if let many = try? decoder.decode([ThemePack].self, from: data), !many.isEmpty {
            return many.map(Self.sanitized)
        }
        throw ThemeImportError.invalidJSON
    }

    /// 导入入库：强制转为自定义包；overwrite 为 false 时跳过同名包，true 时覆盖同名包。
    /// 返回实际导入的包（调用方可应用第一个）。
    @discardableResult
    func importPacks(_ packs: [ThemePack], overwrite: Bool) -> [ThemePack] {
        var imported: [ThemePack] = []
        for raw in packs {
            var pack = Self.sanitized(raw)
            guard !pack.name.isEmpty else { continue }
            if let conflict = customPack(named: pack.name, excludingId: nil) {
                guard overwrite else { continue }
                pack.id = conflict.id
                customPacks.removeAll { $0.id == conflict.id }
            } else if customPacks.contains(where: { $0.id == pack.id })
                        || ThemePack.presets.contains(where: { $0.id == pack.id }) {
                pack.id = UUID().uuidString
            }
            customPacks.append(pack)
            imported.append(pack)
            if current.id == pack.id { current = pack }
        }
        if !imported.isEmpty { persistCustomPacks() }
        return imported
    }

    private func persistCustomPacks() {
        Persistence.save(customPacks, name: "themeCustomPacks")
    }

    /// 清洗：去空白名、非法颜色回退月璃对应色、圆角夹范围、强制非预设（保存/导入路径）。
    static func sanitized(_ pack: ThemePack) -> ThemePack {
        var p = pack
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        p.isPreset = false
        if !ThemeHex.isValid(p.backgroundHex) { p.backgroundHex = ThemePack.yueli.backgroundHex }
        if !ThemeHex.isValid(p.paperHex) { p.paperHex = ThemePack.yueli.paperHex }
        if !ThemeHex.isValid(p.accentHex) { p.accentHex = ThemePack.yueli.accentHex }
        if !ThemeHex.isValid(p.inkHex) { p.inkHex = ThemePack.yueli.inkHex }
        if !ThemeHex.isValid(p.secondaryHex) { p.secondaryHex = ThemePack.yueli.secondaryHex }
        if !ThemeHex.isValid(p.borderHex) { p.borderHex = ThemePack.yueli.borderHex }
        p.cornerRadius = min(max(p.cornerRadius, 0), 32)
        return p
    }
}

// MARK: - 纸面背景（渐变 + 纸纹）

/// 主题纸面：渐变底 + 确定性纸纹（固定种子，不闪烁、不随重绘漂移）。
struct ThemePaperBackground: View {
    var pack: ThemePack
    /// 阅读页用纸面色起渐变；界面页同样适用。flat 为 true 时纯纸面色 + 纸纹（阅读正文区）。
    var flat: Bool = false
    /// 全屏背景时撑满安全区；卡片内预览时关掉，只填卡片。
    var expandsToSafeArea: Bool = true

    var body: some View {
        if expandsToSafeArea {
            content.ignoresSafeArea()
        } else {
            content
        }
    }

    private var content: some View {
        ZStack {
            if flat {
                pack.paper
            } else {
                pack.backgroundGradient
            }
            if pack.paperTexture != .none {
                Canvas { context, size in
                    drawTexture(context: context, size: size)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func drawTexture(context: GraphicsContext, size: CGSize) {
        let ink = pack.ink.opacity(pack.isDark ? 0.10 : 0.055)
        switch pack.paperTexture {
        case .none:
            break
        case .dots:
            let step: CGFloat = 22
            var y = step / 2
            while y < size.height {
                var x = step / 2
                while x < size.width {
                    context.fill(Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)),
                                 with: .color(ink))
                    x += step
                }
                y += step
            }
        case .grain, .fibers:
            // 确定性伪随机（LCG 固定种子）：同一主题每次渲染纹理一致。
            var seed: UInt64 = 0x9E3779B97F4A7C15
            func next() -> Double {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Double(seed >> 33) / Double(1 << 31)
            }
            let count = pack.paperTexture == .grain ? 900 : 420
            for _ in 0..<count {
                let x = next() * size.width
                let y = next() * size.height
                if pack.paperTexture == .grain {
                    let r = 0.6 + next() * 0.9
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                                 with: .color(ink))
                } else {
                    let len = 5 + next() * 11
                    let angle = next() * Double.pi
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x + len * cos(angle), y: y + len * sin(angle)))
                    context.stroke(path, with: .color(ink), lineWidth: 0.7)
                }
            }
        }
    }
}
