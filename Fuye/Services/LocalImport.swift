import Foundation
import SwiftUI
import UIKit
import ImageIO
import Compression
import CryptoKit
import UniformTypeIdentifiers
import AVFoundation
import CoreFoundation

// MARK: - 本地导入（EPUB / TXT / 漫画 cbz·zip / 视频 mp4·mov·m3u8 链接）
//
// 设计与限制（如实说明，不假装全能）：
// - iOS 无第三方 zip 库，这里自写最小 zip 读取：解析中央目录，支持 stored(0) 与
//   deflate(8) 两种压缩，deflate 用系统 Compression 框架的 COMPRESSION_ZLIB 解压
//   （该算法实际处理的是 zip 用的裸 deflate 流），并做 CRC32 校验。
// - 不支持：ZIP64（>4GB 或条目数溢出）、加密条目、bzip2/lzma/zstd 等其它压缩方法、
//   分卷压缩包。遇到时抛错说明原因，不静默失败。
// - 文件先复制进 Application Support/fuye/localBooks/<uuid>/ 再解析，源文件删了不影响藏书。
// - 本地书以 Book 模型入藏书：sourceUrl = "local://<uuid>"，mediaType 区分类型，
//   封面 coverUrl 为 file:// 地址。章节正文/图片/漫画页全部存盘在该书目录下。
// - 阅读接入点：现有 ReaderView / BookDetailView 依赖 SourceEngine 拉目录与正文，
//   对 local:// 书会找不到书源。因此藏书/首页对本地书分流到本文件的
//   LocalBookDetailView / LocalTextReaderView（复用 ReaderPaginator 分页与
//   store.recordProgress 进接着读）。后续若要统一阅读页，只需让 ReaderView
//   对 local:// 优先读 LocalLibrary.chapterText 即可，数据已备好。

enum LocalImportError: LocalizedError {
    case unsupported(String)
    case drm(String)
    case corrupt(String)
    case empty(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let m), .drm(let m), .corrupt(let m), .empty(let m), .io(let m):
            return m
        }
    }
}

/// 章节正文存盘格式：纯文本文件，图片以独占一行的标记插入，保留图文顺序：
/// [[fuye-image:<相对路径或 http 地址>]]
/// 图片章节即只有标记、没有正文的章节，不跳过，阅读页可查看放大。
let localImageMarkerPrefix = "[[fuye-image:"
let localImageMarkerSuffix = "]]"

struct LocalChapterRecord: Codable, Hashable, Identifiable {
    var index: Int
    var title: String
    var textFile: String?
    var imageFiles: [String] = []
    var id: Int { index }
}

struct LocalBookRecord: Codable, Hashable, Identifiable {
    var id: String
    var book: Book
    var format: String // EPUB / TXT / CBZ / ZIP / MP4 / MOV / M4V / M3U8
    var directoryName: String
    var originalFileName: String
    var coverFile: String?
    var chapters: [LocalChapterRecord] = []
    var pageFiles: [String] = []
    var videoFile: String?
    var streamURLString: String?
    var durationSeconds: Double?
    var totalCharacters: Int = 0
    var contentHash: String?
    var fileSize: Int64 = 0
    var importedAt: Date = Date()

    var isStream: Bool { streamURLString != nil }

    var playbackURL: URL? {
        if let streamURLString { return URL(string: streamURLString) }
        if let videoFile { return LocalLibrary.fileURL(for: self, relative: videoFile) }
        return nil
    }
}

struct DailySentence {
    var text: String
    var bookId: String
    var bookTitle: String
}

enum LocalLibrary {
    static var baseDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        // 与 Persistence 同根（Application Support/fuye），本地书放 localBooks 子目录。
        let dir = base.appendingPathComponent("fuye/localBooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func loadRecords() -> [LocalBookRecord] {
        Persistence.load([LocalBookRecord].self, name: "localLibrary", fallback: [])
    }

    static func saveRecords(_ records: [LocalBookRecord]) {
        Persistence.save(records, name: "localLibrary")
    }

    static func isLocal(_ book: Book) -> Bool {
        book.sourceUrl.hasPrefix("local://")
    }

    static func record(for book: Book) -> LocalBookRecord? {
        guard isLocal(book) else { return nil }
        let id = String(book.sourceUrl.dropFirst("local://".count))
        return loadRecords().first { $0.id == id }
    }

    static func directory(for record: LocalBookRecord) -> URL {
        baseDirectory.appendingPathComponent(record.directoryName, isDirectory: true)
    }

    static func fileURL(for record: LocalBookRecord, relative: String) -> URL {
        directory(for: record).appendingPathComponent(relative)
    }

    static func chapterText(record: LocalBookRecord, chapter: LocalChapterRecord) -> String? {
        guard let textFile = chapter.textFile else { return nil }
        return try? String(contentsOf: fileURL(for: record, relative: textFile), encoding: .utf8)
    }

    static func upsert(_ record: LocalBookRecord) {
        var all = loadRecords()
        if let i = all.firstIndex(where: { $0.id == record.id }) {
            all[i] = record
        } else {
            all.append(record)
        }
        saveRecords(all)
    }

    /// 删除记录与整本书的本地文件（不可恢复，UI 侧需二次确认）。
    static func remove(_ record: LocalBookRecord) {
        saveRecords(loadRecords().filter { $0.id != record.id })
        try? FileManager.default.removeItem(at: directory(for: record))
    }

    /// 今日一句：从本地文本书的真实章节里抽句。seed 决定选哪本/哪章/哪句，
    /// 同一天 seed 不变则句子稳定；没有本地文本书返回 nil，不造假。
    static func sentence(seed: Int) -> DailySentence? {
        let candidates = loadRecords().filter { !$0.chapters.isEmpty }
        guard !candidates.isEmpty else { return nil }
        let startBook = abs(seed) % candidates.count
        for offset in 0..<candidates.count {
            let record = candidates[(startBook + offset) % candidates.count]
            let textChapters = record.chapters.filter { $0.textFile != nil }
            guard !textChapters.isEmpty else { continue }
            let startChapter = abs(seed / 7 + offset) % textChapters.count
            for chapterOffset in 0..<textChapters.count {
                let chapter = textChapters[(startChapter + chapterOffset) % textChapters.count]
                guard let raw = chapterText(record: record, chapter: chapter) else { continue }
                let sentences = extractSentences(from: raw)
                guard !sentences.isEmpty else { continue }
                let picked = sentences[abs(seed) % sentences.count]
                return DailySentence(text: picked, bookId: record.book.id, bookTitle: record.book.title)
            }
        }
        return nil
    }

    private static func extractSentences(from raw: String) -> [String] {
        let cleaned = raw
            .components(separatedBy: "\n")
            .filter { !$0.hasPrefix(localImageMarkerPrefix) }
            .joined(separator: "\n")
        var result: [String] = []
        var current = ""
        for character in cleaned {
            current.append(character)
            if "。！？…".contains(character) {
                let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if sentence.count >= 12 && sentence.count <= 90 {
                    result.append(sentence)
                }
                current = ""
            }
        }
        return result
    }
}

/// 本地图片降采样加载（封面/漫画页/EPUB 插图共用），带缓存避免网格反复解码。
enum LocalImageLoader {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(atPath path: String, maxPixel: CGFloat) -> UIImage? {
        let key = "\(path)|\(Int(maxPixel))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        var image: UIImage?
        if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                image = UIImage(cgImage: cgImage)
            }
        }
        if image == nil {
            image = UIImage(contentsOfFile: path)
        }
        if let image {
            cache.setObject(image, forKey: key)
        }
        return image
    }
}

func formatPlaybackTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
}

// MARK: - 最小 zip 读取（stored + deflate）

struct ZipEntry {
    var name: String
    var method: UInt16
    var compressedSize: Int
    var uncompressedSize: Int
    var localHeaderOffset: Int
    var crc32: UInt32
    var flags: UInt16
    var isDirectory: Bool { name.hasSuffix("/") }
}

struct ZipArchive {
    private let bytes: [UInt8]
    let entries: [ZipEntry]

    init(url: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw LocalImportError.io("读取文件失败：\(error.localizedDescription)")
        }
        // 全量进内存解析：EPUB/CBZ 常规体积没问题，超大包如实拒绝而非爆内存。
        guard data.count <= 1_500_000_000 else {
            throw LocalImportError.unsupported("压缩包超过 1.5GB，暂不支持导入")
        }
        bytes = [UInt8](data)
        entries = try Self.parseCentralDirectory(bytes)
    }

    func entry(named name: String) -> ZipEntry? {
        if let exact = entries.first(where: { $0.name == name }) { return exact }
        let lowered = name.lowercased()
        return entries.first { $0.name.lowercased() == lowered }
    }

    func data(for entry: ZipEntry) throws -> Data {
        if entry.flags & 0x1 != 0 {
            throw LocalImportError.drm("压缩包条目「\(entry.name)」已加密，无法导入")
        }
        let offset = entry.localHeaderOffset
        guard offset + 30 <= bytes.count, Self.u32(bytes, offset) == 0x04034b50 else {
            throw LocalImportError.corrupt("压缩包损坏：条目「\(entry.name)」本地头无效")
        }
        let nameLength = Self.u16(bytes, offset + 26)
        let extraLength = Self.u16(bytes, offset + 28)
        let start = offset + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard start <= end, end <= bytes.count else {
            throw LocalImportError.corrupt("压缩包损坏：条目「\(entry.name)」数据越界")
        }
        let compressed = Array(bytes[start..<end])
        let result: Data
        switch entry.method {
        case 0:
            result = Data(compressed)
        case 8:
            result = try Self.inflate(compressed, expectedSize: entry.uncompressedSize, entryName: entry.name)
        default:
            throw LocalImportError.unsupported(
                "条目「\(entry.name)」用了不支持的压缩方法（\(Self.methodName(entry.method))），仅支持 stored/deflate")
        }
        if entry.uncompressedSize > 0 && result.count != entry.uncompressedSize {
            throw LocalImportError.corrupt("压缩包损坏：条目「\(entry.name)」解压大小不符")
        }
        if entry.crc32 != 0 && Self.crc32(result) != entry.crc32 {
            throw LocalImportError.corrupt("压缩包损坏：条目「\(entry.name)」CRC 校验失败")
        }
        return result
    }

    func text(for entry: ZipEntry) throws -> String? {
        TextDecoding.decode(try data(for: entry))
    }

    private static func methodName(_ method: UInt16) -> String {
        switch method {
        case 12: return "bzip2"
        case 14: return "lzma"
        case 93: return "zstd"
        case 95: return "xz"
        default: return "method \(method)"
        }
    }

    private static func parseCentralDirectory(_ bytes: [UInt8]) throws -> [ZipEntry] {
        guard bytes.count >= 22 else {
            throw LocalImportError.corrupt("不是有效的 zip/epub/cbz 文件（文件过小）")
        }
        // 从尾部找 End Of Central Directory 记录（注释最长 64KB）。
        let searchStart = max(0, bytes.count - 22 - 65536)
        var eocdOffset: Int?
        var i = bytes.count - 22
        while i >= searchStart {
            if u32(bytes, i) == 0x06054b50 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else {
            throw LocalImportError.corrupt("不是有效的 zip/epub/cbz 文件（找不到中央目录）")
        }
        let totalEntries = u16(bytes, eocd + 10)
        let cdOffset = Int(u32(bytes, eocd + 16))
        if totalEntries == 0xFFFF || u32(bytes, eocd + 12) == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
            throw LocalImportError.unsupported("ZIP64 压缩包暂不支持，请换用普通 zip 打包")
        }
        var entries: [ZipEntry] = []
        var cursor = cdOffset
        for _ in 0..<totalEntries {
            guard cursor + 46 <= bytes.count, u32(bytes, cursor) == 0x02014b50 else {
                throw LocalImportError.corrupt("压缩包损坏：中央目录条目无效")
            }
            let flags = UInt16(u16(bytes, cursor + 8))
            let method = UInt16(u16(bytes, cursor + 10))
            let crc = u32(bytes, cursor + 16)
            let compressedSize = u32(bytes, cursor + 20)
            let uncompressedSize = u32(bytes, cursor + 24)
            let nameLength = u16(bytes, cursor + 28)
            let extraLength = u16(bytes, cursor + 30)
            let commentLength = u16(bytes, cursor + 32)
            let localOffset = u32(bytes, cursor + 42)
            if compressedSize == 0xFFFFFFFF || uncompressedSize == 0xFFFFFFFF || localOffset == 0xFFFFFFFF {
                throw LocalImportError.unsupported("ZIP64 压缩包暂不支持，请换用普通 zip 打包")
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLength
            guard nameEnd <= bytes.count else {
                throw LocalImportError.corrupt("压缩包损坏：条目名越界")
            }
            let nameBytes = Array(bytes[nameStart..<nameEnd])
            let name = decodeEntryName(nameBytes, flags: flags)
            entries.append(ZipEntry(
                name: name,
                method: method,
                compressedSize: Int(compressedSize),
                uncompressedSize: Int(uncompressedSize),
                localHeaderOffset: Int(localOffset),
                crc32: crc,
                flags: flags))
            cursor = nameEnd + extraLength + commentLength
        }
        return entries
    }

    private static func decodeEntryName(_ nameBytes: [UInt8], flags: UInt16) -> String {
        let data = Data(nameBytes)
        // flag bit 11 表示 UTF-8；否则老包常用 GBK，按探测顺序解。
        if flags & 0x800 != 0, let utf8 = String(data: data, encoding: .utf8) {
            return utf8.replacingOccurrences(of: "\\", with: "/")
        }
        let decoded: String
        if let utf8 = String(data: data, encoding: .utf8) {
            decoded = utf8
        } else {
            decoded = String(data: data, encoding: TextDecoding.gb18030)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""
        }
        // Windows 打包工具可能用反斜杠作路径分隔，统一成 /。
        return decoded.replacingOccurrences(of: "\\", with: "/")
    }

    private static func inflate(_ compressed: [UInt8], expectedSize: Int, entryName: String) throws -> Data {
        if expectedSize == 0 { return Data() }
        guard !compressed.isEmpty else {
            throw LocalImportError.corrupt("压缩包损坏：条目「\(entryName)」压缩数据为空")
        }
        guard expectedSize <= 1_000_000_000 else {
            throw LocalImportError.unsupported("条目「\(entryName)」解压后超过 1GB，拒绝导入")
        }
        var destination = [UInt8](repeating: 0, count: expectedSize)
        let decoded = destination.withUnsafeMutableBufferPointer { dstBuffer -> Int in
            compressed.withUnsafeBufferPointer { srcBuffer -> Int in
                guard let dstBase = dstBuffer.baseAddress, let srcBase = srcBuffer.baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase, expectedSize, srcBase, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == expectedSize else {
            throw LocalImportError.corrupt("压缩包损坏：条目「\(entryName)」deflate 解压失败")
        }
        return Data(destination)
    }

    private static let crcTable: [UInt32] = (0..<256).map { value -> UInt32 in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB88320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

// MARK: - 文本编码探测（UTF-8 / GBK(GB18030) / UTF-16 / UTF-32）

enum TextDecoding {
    static var gb18030: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }

    static func decode(_ data: Data) -> String? {
        guard !data.isEmpty else { return "" }
        let bytes = [UInt8](data.prefix(4))
        // BOM 优先；UTF-32 的 BOM 前缀与 UTF-16 重叠，必须先判 UTF-32。
        if bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xFE, bytes[2] == 0x00, bytes[3] == 0x00 {
            return clean(String(data: data, encoding: .utf32LittleEndian))
        }
        if bytes.count >= 4, bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0xFE, bytes[3] == 0xFF {
            return clean(String(data: data, encoding: .utf32BigEndian))
        }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return clean(String(data: data.dropFirst(3), encoding: .utf8))
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return clean(String(data: data, encoding: .utf16LittleEndian))
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return clean(String(data: data, encoding: .utf16BigEndian))
        }
        // UTF-8 严格解码：非法序列返回 nil，不会误吞 GBK。
        if let utf8 = String(data: data, encoding: .utf8) {
            return clean(utf8)
        }
        // 无 BOM 的 UTF-16：靠零字节分布探测（中文 UTF-16 高字节多非零，
        // 故只在零字节占比明显偏向一侧时才判定，避免误判 GBK）。
        if let utf16 = decodeUTF16ByHeuristic(data) {
            return clean(utf16)
        }
        if let gbk = String(data: data, encoding: gb18030), !gbk.isEmpty {
            return clean(gbk)
        }
        return clean(String(data: data, encoding: .isoLatin1))
    }

    private static func clean(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "\u{FEFF}", with: "")
    }

    private static func decodeUTF16ByHeuristic(_ data: Data) -> String? {
        let sample = [UInt8](data.prefix(4000))
        guard sample.count >= 100 else { return nil }
        var evenZeros = 0
        var oddZeros = 0
        for (index, byte) in sample.enumerated() where byte == 0 {
            if index % 2 == 0 { evenZeros += 1 } else { oddZeros += 1 }
        }
        let pairs = sample.count / 2
        // ASCII 为主的 UTF-16LE：奇数位（高字节）大量为零。
        if oddZeros > pairs / 3 && evenZeros < pairs / 20 {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        if evenZeros > pairs / 3 && oddZeros < pairs / 20 {
            return String(data: data, encoding: .utf16BigEndian)
        }
        return nil
    }
}

// MARK: - 章节解析结果（TXT / EPUB 共用）

struct ParsedChapter {
    var title: String
    /// 正文，图片以 [[fuye-image:<zip 内路径或 http 地址>]] 标记行插入。
    var body: String
    var imageSources: [String] = []
}

// MARK: - TXT 章节切分

enum TXTParser {
    private static let chapterRegex = try! NSRegularExpression(
        pattern: "^第[0-9零一二三四五六七八九十百千万两]+[章回节]\\s*.*$")
    private static let volumeRegex = try! NSRegularExpression(
        pattern: "^(第[0-9零一二三四五六七八九十百千万两]+[卷部篇]|卷[0-9零一二三四五六七八九十百千万两]+|[上中下]卷)\\s*.*$")
    private static let specialRegex = try! NSRegularExpression(
        pattern: "^(序章|序言|楔子|引子|前言|后记|尾声|终章|大结局|(番外|外传)篇?[0-9零一二三四五六七八九十百千万两]*)(\\s+.*|[:：].*)?$")
    private static let englishRegex = try! NSRegularExpression(
        pattern: "^chapter\\s+\\d+.*$", options: [.caseInsensitive])
    private static let numericRegex = try! NSRegularExpression(
        pattern: "^\\d{1,4}\\s*[、.．]\\s*\\S.{0,40}$")
    private static let authorRegex = try! NSRegularExpression(
        pattern: "作者\\s*[:：]\\s*(\\S{1,20})")
    private static let titleRegex = try! NSRegularExpression(
        pattern: "《([^》]{1,60})》")

    static func parse(text: String) -> (title: String?, author: String?, chapters: [ParsedChapter], totalCharacters: Int) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var detectedTitle: String?
        var detectedAuthor: String?
        for line in lines.prefix(30) {
            if detectedTitle == nil, let match = firstCapture(titleRegex, in: line) {
                detectedTitle = match
            }
            if detectedAuthor == nil, let match = firstCapture(authorRegex, in: line) {
                detectedAuthor = match
            }
        }

        var chapters: [ParsedChapter] = []
        var currentTitle: String?
        var currentBody: [String] = []
        var pendingVolume: String?
        var sawHeading = false
        var previousBlank = true

        func flush() {
            let body = currentBody.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            currentBody = []
            guard !body.isEmpty else {
                // 空章/空卷行不成章：没有正文的标题直接丢弃，
                // 卷标题保留为 pendingVolume，前缀到下一章。
                currentTitle = nil
                return
            }
            let title: String
            if let currentTitle {
                title = currentTitle
            } else if let volume = pendingVolume {
                title = volume
                pendingVolume = nil
            } else {
                title = "开篇"
            }
            chapters.append(ParsedChapter(title: title, body: body))
            currentTitle = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let heading = headingTitle(trimmed, previousBlank: previousBlank) {
                sawHeading = true
                flush()
                if heading.isVolume {
                    pendingVolume = heading.title
                    currentTitle = nil
                } else {
                    currentTitle = pendingVolume.map { "\($0) · \(heading.title)" } ?? heading.title
                    pendingVolume = nil
                }
            } else {
                currentBody.append(line)
            }
            previousBlank = trimmed.isEmpty
        }
        flush()

        if !sawHeading {
            // 无章节标题：按段落切成约 6000 字一段，方便分页阅读；短文整篇一章。
            let whole = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            if whole.count <= 12000 {
                chapters = whole.isEmpty ? [] : [ParsedChapter(title: "正文", body: whole)]
            } else {
                chapters = chunk(whole, targetSize: 6000)
            }
        } else if chapters.count == 1, chapters[0].title == "开篇" {
            chapters[0].title = "正文"
        }

        let total = chapters.reduce(0) { $0 + $1.body.count }
        return (detectedTitle, detectedAuthor, chapters, total)
    }

    private static func headingTitle(_ trimmed: String, previousBlank: Bool) -> (title: String, isVolume: Bool)? {
        guard trimmed.count >= 2, trimmed.count <= 60 else { return nil }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        func matches(_ regex: NSRegularExpression) -> Bool {
            regex.firstMatch(in: trimmed, range: range) != nil
        }
        if matches(volumeRegex) { return (trimmed, true) }
        if matches(chapterRegex) || matches(specialRegex) || matches(englishRegex) {
            return (trimmed, false)
        }
        // 纯数字标题（如「12、夜话」）容易误伤正文列表，只在前一行是空行时认。
        if previousBlank, matches(numericRegex),
           !trimmed.hasSuffix("。"), !trimmed.hasSuffix("！"), !trimmed.hasSuffix("？") {
            return (trimmed, false)
        }
        return nil
    }

    private static func chunk(_ text: String, targetSize: Int) -> [ParsedChapter] {
        let paragraphs = text.components(separatedBy: "\n")
        var chapters: [ParsedChapter] = []
        var current: [String] = []
        var currentCount = 0
        for paragraph in paragraphs {
            current.append(paragraph)
            currentCount += paragraph.count
            if currentCount >= targetSize {
                chapters.append(ParsedChapter(
                    title: "第 \(chapters.count + 1) 部分",
                    body: current.joined(separator: "\n")))
                current = []
                currentCount = 0
            }
        }
        if !current.isEmpty {
            chapters.append(ParsedChapter(
                title: "第 \(chapters.count + 1) 部分",
                body: current.joined(separator: "\n")))
        }
        return chapters
    }

    private static func firstCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captureRange]).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - EPUB 解析（container / OPF / spine / 封面三声明 / DRM 检测）

struct EPUBResult {
    var title: String?
    var author: String?
    var intro: String?
    var chapters: [ParsedChapter]
    var coverEntryName: String?
    var totalCharacters: Int
}

enum EPUBParser {
    static func parse(zip: ZipArchive) throws -> EPUBResult {
        try checkDRM(zip: zip)

        guard let containerEntry = zip.entry(named: "META-INF/container.xml"),
              let containerText = try zip.text(for: containerEntry) else {
            throw LocalImportError.corrupt("不是有效的 EPUB（缺 META-INF/container.xml）")
        }
        let containerParser = ContainerXMLParser()
        containerParser.parse(containerText)
        guard let opfPath = containerParser.rootfilePath,
              let opfEntry = zip.entry(named: opfPath),
              let opfText = try zip.text(for: opfEntry) else {
            throw LocalImportError.corrupt("EPUB 损坏：找不到 OPF 包文件")
        }
        let opf = OPFXMLParser()
        opf.parse(opfText)
        let opfDirectory = directory(of: opfPath)

        let tocTitles = tocTitleMap(zip: zip, opf: opf, opfDirectory: opfDirectory)
        let coverEntryName = try coverEntry(zip: zip, opf: opf, opfDirectory: opfDirectory)

        var chapters: [ParsedChapter] = []
        for idref in opf.spine {
            guard let item = opf.manifest[idref] else { continue }
            let path = resolve(baseDirectory: opfDirectory, href: item.href)
            guard let entry = zip.entry(named: path) else { continue }
            let chapterDirectory = directory(of: path)
            let tocTitle = tocTitles[path]

            if item.mediaType.hasPrefix("image/") {
                // spine 直接指向图片：图片章节，保留不跳过。
                let marker = "\(localImageMarkerPrefix)\(path)\(localImageMarkerSuffix)"
                chapters.append(ParsedChapter(
                    title: tocTitle ?? "图片页 \(chapters.count + 1)",
                    body: marker,
                    imageSources: [path]))
                continue
            }
            guard let html = try zip.text(for: entry) else { continue }
            let converted = XHTMLConverter.convert(html: html, baseDirectory: chapterDirectory)
            let body = converted.body.trimmingCharacters(in: .whitespacesAndNewlines)
            // 纯空 spine 项（空白页）跳过；有图无文的图片章节保留。
            if body.isEmpty && converted.imageSources.isEmpty { continue }
            let isCoverPage = opf.guideCoverHref.map {
                resolve(baseDirectory: opfDirectory, href: $0) == path
            } ?? false
            let title = tocTitle
                ?? XHTMLConverter.headingTitle(in: html)
                ?? (isCoverPage ? "封面" : "第 \(chapters.count + 1) 章")
            chapters.append(ParsedChapter(title: title, body: body, imageSources: converted.imageSources))
        }

        guard !chapters.isEmpty else {
            throw LocalImportError.empty("EPUB 没有可读章节（可能带 DRM 或结构已损坏）")
        }
        let total = chapters.reduce(0) { $0 + $1.body.count }
        return EPUBResult(
            title: opf.title, author: opf.creator, intro: opf.descriptionText,
            chapters: chapters, coverEntryName: coverEntryName, totalCharacters: total)
    }

    /// DRM 如实报错：Adobe rights.xml、encryption.xml 里加密了正文文档都算 DRM；
    /// 仅字体混淆（加密对象是字体文件）不影响正文，放行。
    private static func checkDRM(zip: ZipArchive) throws {
        if zip.entry(named: "META-INF/rights.xml") != nil {
            throw LocalImportError.drm("这本 EPUB 带 Adobe DRM，无法导入，请使用无 DRM 版本")
        }
        guard let entry = zip.entry(named: "META-INF/encryption.xml"),
              let text = try zip.text(for: entry),
              text.contains("EncryptedData") else { return }
        let uriRegex = try! NSRegularExpression(pattern: "URI\\s*=\\s*\"([^\"]+)\"")
        let range = NSRange(text.startIndex..., in: text)
        let fontExtensions = ["ttf", "otf", "woff", "woff2", "eot"]
        for match in uriRegex.matches(in: text, range: range) {
            guard let uriRange = Range(match.range(at: 1), in: text) else { continue }
            let uri = String(text[uriRange]).lowercased()
            if !fontExtensions.contains(where: { uri.hasSuffix("." + $0) }) {
                throw LocalImportError.drm("这本 EPUB 的正文已加密（DRM），无法导入，请使用无 DRM 版本")
            }
        }
    }

    /// 封面三声明依次找：1) manifest properties="cover-image"；
    /// 2) meta name="cover" content 指向的 manifest id；
    /// 3) guide reference type="cover"（可能指向图片，也可能指向含图的 xhtml）。
    /// 都没有时再按 id/href 含 cover 的图片兜底。
    private static func coverEntry(zip: ZipArchive, opf: OPFXMLParser, opfDirectory: String) throws -> String? {
        func existing(_ path: String) -> String? {
            zip.entry(named: path)?.name
        }
        // 1) properties="cover-image"
        for item in opf.manifest.values where item.properties.contains("cover-image") {
            if let found = existing(resolve(baseDirectory: opfDirectory, href: item.href)) {
                return found
            }
        }
        // 2) meta cover
        if let coverId = opf.coverMetaId, let item = opf.manifest[coverId] {
            if let found = existing(resolve(baseDirectory: opfDirectory, href: item.href)) {
                return found
            }
        }
        // 3) guide cover
        if let guideHref = opf.guideCoverHref {
            let path = resolve(baseDirectory: opfDirectory, href: guideHref)
            if isImagePath(path), let found = existing(path) {
                return found
            }
            if let entry = zip.entry(named: path), let html = try zip.text(for: entry) {
                let converted = XHTMLConverter.convert(html: html, baseDirectory: directory(of: path))
                if let first = converted.imageSources.first, let found = existing(first) {
                    return found
                }
            }
        }
        // 兜底：id 或 href 含 cover 的图片条目
        for (id, item) in opf.manifest where item.mediaType.hasPrefix("image/") {
            if id.lowercased().contains("cover") || item.href.lowercased().contains("cover") {
                if let found = existing(resolve(baseDirectory: opfDirectory, href: item.href)) {
                    return found
                }
            }
        }
        return nil
    }

    private static func tocTitleMap(zip: ZipArchive, opf: OPFXMLParser, opfDirectory: String) -> [String: String] {
        var map: [String: String] = [:]
        // EPUB3 nav 文档
        for item in opf.manifest.values where item.properties.contains("nav") {
            let path = resolve(baseDirectory: opfDirectory, href: item.href)
            guard let entry = zip.entry(named: path),
                  let html = (try? zip.text(for: entry)) ?? nil else { continue }
            let base = directory(of: path)
            for (href, title) in XHTMLConverter.anchors(in: html) {
                let resolved = resolve(baseDirectory: base, href: href)
                if map[resolved] == nil, !title.isEmpty {
                    map[resolved] = title
                }
            }
        }
        // EPUB2 NCX
        let ncxItem = opf.spineTocId.flatMap { opf.manifest[$0] }
            ?? opf.manifest.values.first { $0.mediaType == "application/x-dtbncx+xml" }
        if let ncxItem {
            let path = resolve(baseDirectory: opfDirectory, href: ncxItem.href)
            if let entry = zip.entry(named: path),
               let text = (try? zip.text(for: entry)) ?? nil {
                let parser = NCXXMLParser()
                parser.parse(text)
                let base = directory(of: path)
                for (src, title) in parser.entries {
                    let resolved = resolve(baseDirectory: base, href: src)
                    if map[resolved] == nil, !title.isEmpty {
                        map[resolved] = title
                    }
                }
            }
        }
        return map
    }

    static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    /// href 相对解析：去 fragment、百分号解码、规范化 . 与 ..（防目录穿越）。
    static func resolve(baseDirectory: String, href: String) -> String {
        var cleaned = href
        if let hash = cleaned.firstIndex(of: "#") {
            cleaned = String(cleaned[..<hash])
        }
        cleaned = cleaned.removingPercentEncoding ?? cleaned
        if cleaned.hasPrefix("/") {
            cleaned = String(cleaned.dropFirst())
            return normalize(cleaned)
        }
        let joined = baseDirectory.isEmpty ? cleaned : baseDirectory + "/" + cleaned
        return normalize(joined)
    }

    private static func normalize(_ path: String) -> String {
        var parts: [String] = []
        for component in path.components(separatedBy: "/") {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(component)
            }
        }
        return parts.joined(separator: "/")
    }

    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif", "svg"].contains(ext)
    }
}

// MARK: - XHTML 转纯文本（保留图片位置）

enum XHTMLConverter {
    private static let scriptStyleRegex = try! NSRegularExpression(
        pattern: "<(script|style|head)\\b[^>]*>.*?</\\1>",
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let imageTagRegex = try! NSRegularExpression(
        pattern: "<(img|image)\\b[^>]*>", options: [.caseInsensitive])
    private static let breakRegex = try! NSRegularExpression(
        pattern: "<br\\b[^>]*>", options: [.caseInsensitive])
    private static let blockEndRegex = try! NSRegularExpression(
        pattern: "</(p|div|h[1-6]|li|tr|blockquote|section|article|header|footer)>",
        options: [.caseInsensitive])
    private static let tagRegex = try! NSRegularExpression(pattern: "<[^>]+>")
    private static let headingRegex = try! NSRegularExpression(
        pattern: "<h[12]\\b[^>]*>(.*?)</h[12]>",
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let titleTagRegex = try! NSRegularExpression(
        pattern: "<title\\b[^>]*>(.*?)</title>",
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let anchorRegex = try! NSRegularExpression(
        pattern: "<a\\b[^>]*href\\s*=\\s*\"([^\"]*)\"[^>]*>(.*?)</a>",
        options: [.caseInsensitive, .dotMatchesLineSeparators])

    static func convert(html: String, baseDirectory: String) -> (body: String, imageSources: [String]) {
        var text = replace(scriptStyleRegex, in: html, with: "\n")
        var imageSources: [String] = []

        // 先把图片标签换成标记行（从后往前替换，避免 range 失效）。
        let matches = imageTagRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let tagRange = Range(match.range, in: text) else { continue }
            let tag = String(text[tagRange])
            let source = attribute("src", in: tag)
                ?? attribute("xlink:href", in: tag)
                ?? attribute("href", in: tag)
            var replacement = "\n"
            if let source, !source.isEmpty, !source.hasPrefix("data:") {
                if source.hasPrefix("http://") || source.hasPrefix("https://") {
                    replacement = "\n\(localImageMarkerPrefix)\(source)\(localImageMarkerSuffix)\n"
                } else {
                    let resolved = EPUBParser.resolve(baseDirectory: baseDirectory, href: source)
                    imageSources.insert(resolved, at: 0)
                    replacement = "\n\(localImageMarkerPrefix)\(resolved)\(localImageMarkerSuffix)\n"
                }
            }
            text.replaceSubrange(tagRange, with: replacement)
        }

        text = replace(breakRegex, in: text, with: "\n")
        text = replace(blockEndRegex, in: text, with: "\n")
        text = replace(tagRegex, in: text, with: "")
        text = decodeEntities(text)

        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var kept: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1, !kept.isEmpty { kept.append("") }
            } else {
                blankRun = 0
                kept.append(line)
            }
        }
        return (kept.joined(separator: "\n"), imageSources)
    }

    static func headingTitle(in html: String) -> String? {
        for regex in [headingRegex, titleTagRegex] {
            let range = NSRange(html.startIndex..., in: html)
            guard let match = regex.firstMatch(in: html, range: range),
                  match.numberOfRanges > 1,
                  let capture = Range(match.range(at: 1), in: html) else { continue }
            let stripped = replace(tagRegex, in: String(html[capture]), with: "")
            let title = decodeEntities(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title.count <= 80 {
                return title
            }
        }
        return nil
    }

    static func anchors(in html: String) -> [(href: String, title: String)] {
        let range = NSRange(html.startIndex..., in: html)
        return anchorRegex.matches(in: html, range: range).compactMap { match in
            guard match.numberOfRanges > 2,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else { return nil }
            let href = String(html[hrefRange])
            let title = decodeEntities(replace(tagRegex, in: String(html[titleRange]), with: ""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (href, title)
        }
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        // 负向后顾避免把 data-src 之类属性误认成 src。
        let pattern = "(?<![-\\w])\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else {
            return nil
        }
        for group in 1...2 where match.numberOfRanges > group {
            if let range = Range(match.range(at: group), in: tag) {
                return String(tag[range])
            }
        }
        return nil
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        // 数字实体 &#123; / &#x1F600;
        let numericRegex = try! NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|\\d+);")
        let matches = numericRegex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let wholeRange = Range(match.range, in: result),
                  let codeRange = Range(match.range(at: 1), in: result) else { continue }
            let code = String(result[codeRange])
            let value: UInt32?
            if code.hasPrefix("x") || code.hasPrefix("X") {
                value = UInt32(code.dropFirst(), radix: 16)
            } else {
                value = UInt32(code)
            }
            if let value, let scalar = Unicode.Scalar(value) {
                result.replaceSubrange(wholeRange, with: String(scalar))
            }
        }
        return result
    }
}

// MARK: - XML 解析器（container / OPF / NCX）

final class ContainerXMLParser: NSObject, XMLParserDelegate {
    var rootfilePath: String?
    private var fallbackPath: String?

    func parse(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        if rootfilePath == nil { rootfilePath = fallbackPath }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        guard elementName.components(separatedBy: ":").last == "rootfile",
              let path = attributeDict["full-path"] else { return }
        if attributeDict["media-type"] == "application/oebps-package+xml" {
            rootfilePath = path
        } else if fallbackPath == nil {
            fallbackPath = path
        }
    }
}

struct OPFManifestItem {
    var href: String
    var mediaType: String
    var properties: String
}

final class OPFXMLParser: NSObject, XMLParserDelegate {
    var title: String?
    var creator: String?
    var descriptionText: String?
    var coverMetaId: String?
    var manifest: [String: OPFManifestItem] = [:]
    var spine: [String] = []
    var spineTocId: String?
    var guideCoverHref: String?

    private var elementStack: [String] = []
    private var textBuffer = ""

    func parse(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        elementStack.append(local)
        textBuffer = ""
        switch local {
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                manifest[id] = OPFManifestItem(
                    href: href,
                    mediaType: attributeDict["media-type"] ?? "",
                    properties: attributeDict["properties"] ?? attributeDict["opf:properties"] ?? "")
            }
        case "itemref":
            if let idref = attributeDict["idref"] {
                spine.append(idref)
            }
        case "spine":
            spineTocId = attributeDict["toc"]
        case "meta":
            if attributeDict["name"] == "cover" {
                coverMetaId = attributeDict["content"]
            }
        case "reference":
            if attributeDict["type"] == "cover" {
                guideCoverHref = attributeDict["href"]
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        let inMetadata = elementStack.contains("metadata")
        let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if inMetadata, !value.isEmpty {
            switch local {
            case "title": if title == nil { title = value }
            case "creator": if creator == nil { creator = value }
            case "description": if descriptionText == nil { descriptionText = value }
            default: break
            }
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
        textBuffer = ""
    }
}

final class NCXXMLParser: NSObject, XMLParserDelegate {
    var entries: [(src: String, title: String)] = []
    private var stack: [(label: String, src: String?)] = []
    private var inText = false
    private var textBuffer = ""

    func parse(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        switch local {
        case "navPoint":
            stack.append((label: "", src: nil))
        case "text":
            inText = true
            textBuffer = ""
        case "content":
            if !stack.isEmpty {
                stack[stack.count - 1].src = attributeDict["src"]
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { textBuffer += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        switch local {
        case "text":
            inText = false
            if !stack.isEmpty {
                stack[stack.count - 1].label =
                    textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case "navPoint":
            if let frame = stack.popLast(), let src = frame.src, !frame.label.isEmpty {
                entries.append((src: src, title: frame.label))
            }
        default:
            break
        }
    }
}

// MARK: - 导入入口

enum LocalImporter {
    static var supportedTypes: [UTType] {
        var types: [UTType] = [.epub, .plainText, .zip, .mpeg4Movie, .quickTimeMovie]
        if let cbz = UTType(filenameExtension: "cbz") { types.append(cbz) }
        if let m4v = UTType(filenameExtension: "m4v") { types.append(m4v) }
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        return types
    }

    struct ImportOutcome {
        var book: Book
        var alreadyExisted: Bool
        var message: String
    }

    /// 若文件是书源 JSON（.json/.txt 且含 bookSourceName），返回其文本；
    /// 藏书导入误选书源文件时靠它转到书源识别页，不直接报错丢弃。
    static func sourceJSONText(at url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        guard ["json", "txt", ""].contains(ext) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 50_000_000,
              let text = TextDecoding.decode(data),
              text.contains("bookSourceName"), text.contains("bookSourceUrl")
        else { return nil }
        return text
    }

    /// 扩展名不可靠时按文件头判定：微信/网盘转存常丢扩展名或改名。
    /// zip 魔数→epub/cbz 交给压缩包分支再分；ftyp→mp4；纯文本→txt。
    static func sniffExtension(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16), head.count >= 4 else { return nil }
        let bytes = [UInt8](head)
        if bytes[0] == 0x50, bytes[1] == 0x4B { return "zip" } // PK..
        if head.count >= 8, String(data: head.subdata(in: 4..<8), encoding: .ascii) == "ftyp" {
            return "mp4"
        }
        if bytes[0] == 0x25, bytes[1] == 0x50, bytes[2] == 0x44, bytes[3] == 0x46 {
            return "pdf"
        }
        return nil
    }

    static func importFile(at url: URL) async throws -> ImportOutcome {
        var ext = url.pathExtension.lowercased()
        let supported = ["epub", "txt", "cbz", "zip", "mp4", "mov", "m4v"]
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if !supported.contains(ext) {
            if let sniffed = sniffExtension(at: url) {
                if sniffed == "pdf" {
                    throw LocalImportError.unsupported("暂不支持 PDF，可导入 EPUB / TXT / CBZ / ZIP 漫画 / MP4 / MOV")
                }
                ext = sniffed
            } else if let data = try? Data(contentsOf: url), data.count < 100_000_000,
                      TextDecoding.decode(data) != nil {
                // 无扩展名/未知扩展名的纯文本按 TXT 试导入，解析不出会如实报错。
                ext = "txt"
            } else {
                throw LocalImportError.unsupported(
                    "不支持 .\(ext.isEmpty ? "未知" : ext) 文件，可导入 EPUB / TXT / CBZ / ZIP 漫画 / MP4 / MOV，m3u8 请用链接导入")
            }
        }

        var fileSize: Int64 = 0
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? NSNumber {
            fileSize = size.int64Value
        }
        let hash = try contentHash(of: url, fileSize: fileSize)
        if let existing = duplicateRecord(hash: hash, fileName: url.lastPathComponent, fileSize: fileSize) {
            return ImportOutcome(
                book: existing.book, alreadyExisted: true,
                message: "《\(existing.book.title)》已在本地库，已置顶到藏书")
        }

        let id = UUID().uuidString
        let directory = LocalLibrary.baseDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let originalName = "original.\(ext)"
            let copiedURL = directory.appendingPathComponent(originalName)
            try FileManager.default.copyItem(at: url, to: copiedURL)

            var record = LocalBookRecord(
                id: id,
                book: Book(title: "", bookUrl: "local://\(id)", sourceUrl: "local://\(id)"),
                format: ext.uppercased(),
                directoryName: id,
                originalFileName: url.lastPathComponent,
                contentHash: hash,
                fileSize: fileSize)
            let fallbackTitle = url.deletingPathExtension().lastPathComponent

            switch ext {
            case "txt":
                try fillTextBook(&record, directory: directory, fileURL: copiedURL, fallbackTitle: fallbackTitle)
            case "epub":
                try fillEPUBBook(&record, directory: directory, fileURL: copiedURL, fallbackTitle: fallbackTitle)
            case "cbz", "zip":
                try fillArchiveBook(&record, directory: directory, fileURL: copiedURL,
                                    fallbackTitle: fallbackTitle, ext: ext)
            default: // mp4 / mov / m4v
                await fillVideoBook(&record, directory: directory, fileURL: copiedURL,
                                    originalName: originalName, fallbackTitle: fallbackTitle)
            }

            LocalLibrary.upsert(record)
            return ImportOutcome(
                book: record.book, alreadyExisted: false,
                message: "已导入《\(record.book.title)》")
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func importStream(title: String, urlString: String) throws -> ImportOutcome {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else {
            throw LocalImportError.unsupported("链接无效，请输入 http/https 的 m3u8/mp4 视频地址")
        }
        if let existing = LocalLibrary.loadRecords().first(where: { $0.streamURLString == trimmed }) {
            return ImportOutcome(
                book: existing.book, alreadyExisted: true,
                message: "《\(existing.book.title)》已在本地库，已置顶到藏书")
        }
        let id = UUID().uuidString
        let directory = LocalLibrary.baseDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fallbackTitle = url.deletingPathExtension().lastPathComponent
        let finalTitle = title.trimmingCharacters(in: .whitespaces).isEmpty
            ? (fallbackTitle.isEmpty ? "未命名视频" : fallbackTitle)
            : title.trimmingCharacters(in: .whitespaces)
        let ext = url.pathExtension.lowercased()
        let format = ext == "mp4" ? "MP4" : (ext == "mov" ? "MOV" : "M3U8")
        var record = LocalBookRecord(
            id: id,
            book: Book(title: finalTitle, bookUrl: "local://\(id)", sourceUrl: "local://\(id)"),
            format: format,
            directoryName: id,
            originalFileName: url.lastPathComponent,
            streamURLString: trimmed)
        record.book.sourceName = "本地导入"
        record.book.mediaType = .video
        record.book.kind = "视频 · \(format.lowercased())"
        record.book.intro = "视频链接导入，播放时在线拉流；链接失效后需重新添加。"
        record.book.latestChapter = "在线流"
        LocalLibrary.upsert(record)
        return ImportOutcome(book: record.book, alreadyExisted: false,
                             message: "已添加《\(finalTitle)》")
    }

    // MARK: 各格式填充

    private static func fillTextBook(_ record: inout LocalBookRecord, directory: URL,
                                     fileURL: URL, fallbackTitle: String) throws {
        let data = try Data(contentsOf: fileURL)
        guard let text = TextDecoding.decode(data),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalImportError.empty("TXT 内容为空或编码无法识别（支持 UTF-8 / GBK / UTF-16）")
        }
        let parsed = TXTParser.parse(text: text)
        guard !parsed.chapters.isEmpty else {
            throw LocalImportError.empty("TXT 没有可读内容")
        }
        record.chapters = try writeChapters(directory: directory, chapters: parsed.chapters, imageExtractor: nil)
        record.totalCharacters = parsed.totalCharacters
        record.book.title = parsed.title ?? fallbackTitle
        record.book.author = parsed.author ?? ""
        record.book.sourceName = "本地导入"
        record.book.mediaType = .ebook
        record.book.kind = "电子书 · TXT"
        record.book.intro = "本地导入 TXT，共 \(parsed.chapters.count) 章。"
        record.book.latestChapter = parsed.chapters.last?.title
        record.book.wordCount = wordCountText(parsed.totalCharacters)
    }

    private static func fillEPUBBook(_ record: inout LocalBookRecord, directory: URL,
                                     fileURL: URL, fallbackTitle: String) throws {
        let zip = try ZipArchive(url: fileURL)
        try fillEPUBBook(&record, directory: directory, zip: zip, fallbackTitle: fallbackTitle)
    }

    private static func fillEPUBBook(_ record: inout LocalBookRecord, directory: URL,
                                     zip: ZipArchive, fallbackTitle: String) throws {
        let result = try EPUBParser.parse(zip: zip)
        record.format = "EPUB"
        record.chapters = try writeChapters(directory: directory, chapters: result.chapters) { source in
            extractImage(zip: zip, source: source, directory: directory)
        }
        record.totalCharacters = result.totalCharacters
        if let coverEntryName = result.coverEntryName,
           let entry = zip.entry(named: coverEntryName),
           (coverEntryName as NSString).pathExtension.lowercased() != "svg",
           let coverData = try? zip.data(for: entry) {
            let ext = (coverEntryName as NSString).pathExtension.lowercased()
            let coverName = "cover.\(ext.isEmpty ? "jpg" : ext)"
            try? coverData.write(to: directory.appendingPathComponent(coverName), options: .atomic)
            record.coverFile = coverName
            record.book.coverUrl = directory.appendingPathComponent(coverName).absoluteString
        }
        record.book.title = result.title ?? fallbackTitle
        record.book.author = result.author ?? ""
        record.book.sourceName = "本地导入"
        record.book.mediaType = .ebook
        record.book.kind = "电子书 · EPUB"
        record.book.intro = result.intro ?? "本地导入 EPUB，共 \(result.chapters.count) 章。"
        record.book.latestChapter = result.chapters.last?.title
        record.book.wordCount = wordCountText(result.totalCharacters)
    }

    private static func fillArchiveBook(_ record: inout LocalBookRecord, directory: URL,
                                        fileURL: URL, fallbackTitle: String, ext: String) throws {
        let zip = try ZipArchive(url: fileURL)
        // zip 里装的是 EPUB 结构时按 EPUB 解析，不当漫画。
        if zip.entry(named: "META-INF/container.xml") != nil {
            try fillEPUBBook(&record, directory: directory, zip: zip, fallbackTitle: fallbackTitle)
            return
        }
        let imageExtensions = ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif"]
        let pages = zip.entries
            .filter { entry in
                !entry.isDirectory
                    && !entry.name.hasPrefix("__MACOSX/")
                    && !entry.name.components(separatedBy: "/").contains { $0.hasPrefix(".") }
                    && imageExtensions.contains((entry.name as NSString).pathExtension.lowercased())
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !pages.isEmpty else {
            throw LocalImportError.empty(
                "压缩包里没有图片页，无法作为漫画导入（支持 jpg/png/webp/gif/heic；svg 页暂不支持）")
        }
        let pagesDirectory = directory.appendingPathComponent("pages", isDirectory: true)
        try FileManager.default.createDirectory(at: pagesDirectory, withIntermediateDirectories: true)
        var pageFiles: [String] = []
        for (index, entry) in pages.enumerated() {
            let pageExt = (entry.name as NSString).pathExtension.lowercased()
            let name = String(format: "page-%05d.%@", index + 1, pageExt.isEmpty ? "jpg" : pageExt)
            let data = try zip.data(for: entry)
            try data.write(to: pagesDirectory.appendingPathComponent(name), options: .atomic)
            pageFiles.append("pages/\(name)")
        }
        record.pageFiles = pageFiles
        record.coverFile = pageFiles.first
        if let first = pageFiles.first {
            record.book.coverUrl = directory.appendingPathComponent(first).absoluteString
        }
        record.book.title = fallbackTitle
        record.book.sourceName = "本地导入"
        record.book.mediaType = .comic
        record.book.kind = "漫画 · \(record.format)"
        record.book.intro = "本地导入漫画，共 \(pageFiles.count) 页，按文件名自然排序。"
        record.book.latestChapter = "共 \(pageFiles.count) 页"
        record.book.wordCount = "\(pageFiles.count) 页"
    }

    private static func fillVideoBook(_ record: inout LocalBookRecord, directory: URL,
                                      fileURL: URL, originalName: String, fallbackTitle: String) async {
        record.videoFile = originalName
        let asset = AVURLAsset(url: fileURL)
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 {
                record.durationSeconds = seconds
            }
        }
        // 封面取约 1 秒处一帧；失败不影响导入（无封面走占位图）。
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 800)
        let captureSeconds = min(1.0, (record.durationSeconds ?? 2) / 2)
        let time = CMTime(seconds: captureSeconds, preferredTimescale: 600)
        if let result = try? await generator.image(at: time),
           let jpeg = UIImage(cgImage: result.image).jpegData(compressionQuality: 0.82) {
            try? jpeg.write(to: directory.appendingPathComponent("cover.jpg"), options: .atomic)
            record.coverFile = "cover.jpg"
            record.book.coverUrl = directory.appendingPathComponent("cover.jpg").absoluteString
        }
        record.book.title = fallbackTitle
        record.book.sourceName = "本地导入"
        record.book.mediaType = .video
        record.book.kind = "视频 · \(record.format)"
        record.book.intro = "本地导入视频，文件已复制到应用内，支持倍速与续播。"
        if let duration = record.durationSeconds {
            record.book.latestChapter = "时长 \(formatPlaybackTime(duration))"
        }
    }

    // MARK: 存盘辅助

    /// 章节正文逐章存 txt；EPUB 图片抽到 images/ 并把标记改写为相对路径。
    private static func writeChapters(
        directory: URL,
        chapters: [ParsedChapter],
        imageExtractor: ((String) -> String?)?
    ) throws -> [LocalChapterRecord] {
        let chaptersDirectory = directory.appendingPathComponent("chapters", isDirectory: true)
        try FileManager.default.createDirectory(at: chaptersDirectory, withIntermediateDirectories: true)
        var records: [LocalChapterRecord] = []
        for (index, chapter) in chapters.enumerated() {
            var body = chapter.body
            var imageFiles: [String] = []
            if let imageExtractor {
                for source in chapter.imageSources {
                    let marker = "\(localImageMarkerPrefix)\(source)\(localImageMarkerSuffix)"
                    if let relative = imageExtractor(source) {
                        body = body.replacingOccurrences(
                            of: marker,
                            with: "\(localImageMarkerPrefix)\(relative)\(localImageMarkerSuffix)")
                        if !imageFiles.contains(relative) {
                            imageFiles.append(relative)
                        }
                    } else {
                        // 图片抽取失败（条目缺失/损坏）：去掉标记，不留坏图占位。
                        body = body.replacingOccurrences(of: marker, with: "")
                    }
                }
            }
            let name = String(format: "chapter-%05d.txt", index + 1)
            try body.write(to: chaptersDirectory.appendingPathComponent(name),
                           atomically: true, encoding: .utf8)
            records.append(LocalChapterRecord(
                index: index, title: chapter.title,
                textFile: "chapters/\(name)", imageFiles: imageFiles))
        }
        return records
    }

    private static var imageCounter = 0
    private static var extractedImages: [String: String] = [:]

    private static func extractImage(zip: ZipArchive, source: String, directory: URL) -> String? {
        // 同一本书内同图复用；以目录路径区分不同书，避免跨书串图。
        let key = directory.path + "|" + source
        if let existing = extractedImages[key] { return existing }
        guard let entry = zip.entry(named: source),
              let data = try? zip.data(for: entry) else { return nil }
        let imagesDirectory = directory.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        imageCounter += 1
        let ext = (source as NSString).pathExtension.lowercased()
        let name = String(format: "img-%05d.%@", imageCounter, ext.isEmpty ? "jpg" : ext)
        let relative = "images/\(name)"
        do {
            try data.write(to: directory.appendingPathComponent(relative), options: .atomic)
        } catch {
            return nil
        }
        extractedImages[key] = relative
        return relative
    }

    private static func wordCountText(_ count: Int) -> String {
        if count >= 10000 {
            return String(format: "%.1f 万字", Double(count) / 10000)
        }
        return "\(count) 字"
    }

    private static func duplicateRecord(hash: String?, fileName: String, fileSize: Int64) -> LocalBookRecord? {
        let records = LocalLibrary.loadRecords()
        if let hash {
            return records.first { $0.contentHash == hash }
        }
        // 超大文件没算哈希时退化为文件名+大小判重。
        return records.first { $0.originalFileName == fileName && $0.fileSize == fileSize && fileSize > 0 }
    }

    /// 流式 SHA256；超过 300MB 的文件跳过哈希（避免导入大视频时久等），返回 nil。
    private static func contentHash(of url: URL, fileSize: Int64) throws -> String? {
        guard fileSize <= 300_000_000 else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// 进度一句话（藏书接着读 / 首页足迹 / 本地详情共用，按媒体类型说人话）。
func progressSummary(book: Book, progress: ReadingProgress) -> String {
    switch book.mediaType {
    case .comic:
        if progress.totalChapters > 0 {
            return "看到第 \(progress.pageIndex + 1) / \(progress.totalChapters) 页"
        }
        return "看到第 \(progress.pageIndex + 1) 页"
    case .video:
        return "看到 \(formatPlaybackTime(Double(progress.pageIndex)))"
    default:
        if progress.chapterTitle.isEmpty {
            return "读至第 \(progress.chapterIndex + 1) 章"
        }
        return "读至第 \(progress.chapterIndex + 1) 章 · \(progress.chapterTitle)"
    }
}

// MARK: - 本地书分流链接（藏书 / 首页共用）

/// 本地书进 LocalBookDetailView，书源书进现有 BookDetailView。
struct BookLink<Label: View>: View {
    var book: Book
    @ViewBuilder var label: () -> Label

    var body: some View {
        NavigationLink {
            destination
        } label: {
            label()
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var destination: some View {
        if let record = LocalLibrary.record(for: book) {
            LocalBookDetailView(book: book, record: record)
        } else {
            BookDetailView(book: book)
        }
    }
}

// MARK: - 本地书详情

struct LocalBookDetailView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    var book: Book
    var record: LocalBookRecord
    @State private var showAllChapters = false
    @State private var showDeleteConfirm = false

    private var progress: ReadingProgress? {
        store.shelf.first { $0.id == book.id }?.progress
    }

    var body: some View { content.hidesTabBar().background(DisableInteractivePop()) }
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    CoverImageView(book: book).frame(width: 104)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(book.title).font(.system(size: 20, weight: .bold, design: .serif))
                            .foregroundStyle(Yueli.ink)
                        if !book.author.isEmpty {
                            Text(book.author).foregroundStyle(Yueli.secondary)
                        }
                        Text(metaLine).font(.subheadline).foregroundStyle(Yueli.secondary)
                        if let progress {
                            Text(progressSummary(book: book, progress: progress))
                                .font(.subheadline).foregroundStyle(Yueli.accent)
                        }
                    }
                    Spacer()
                }

                primaryButton

                if !TextClean.plainText(book.intro).isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("简介").font(.headline).foregroundStyle(Yueli.ink)
                        GlassCard {
                            Text(TextClean.plainText(book.intro)).font(.subheadline).foregroundStyle(Yueli.ink)
                                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }

                if book.mediaType == .comic {
                    comicPreview
                } else if !record.chapters.isEmpty {
                    chapterList
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本地文件").font(.headline).foregroundStyle(Yueli.ink)
                        Text("原文件：\(record.originalFileName)")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                        Text("导入于 \(record.importedAt.formatted(date: .abbreviated, time: .shortened))，内容已复制到应用内，源文件删除不影响阅读。")
                            .font(.subheadline).foregroundStyle(Yueli.secondary)
                        Text("本地书不走书源引擎：目录与正文直接读本地存盘，进度与接着读和书源书一致。")
                            .font(.caption).foregroundStyle(Yueli.secondary)
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("删除本地文件并移出藏书", systemImage: "trash")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).tint(.red)
            }
            .padding(18).padding(.bottom, 40)
        }
        .background(DawnBackground())
        .navigationTitle("本地详情")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除本地文件？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除文件并移出藏书", role: .destructive) {
                LocalLibrary.remove(record)
                store.shelf.removeAll { $0.id == book.id }
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("《\(book.title)》的本地文件与阅读进度将被删除，不可恢复。")
        }
    }

    private var metaLine: String {
        var parts: [String] = [record.format]
        if !record.chapters.isEmpty { parts.append("\(record.chapters.count) 章") }
        if !record.pageFiles.isEmpty { parts.append("\(record.pageFiles.count) 页") }
        if let duration = record.durationSeconds {
            parts.append(formatPlaybackTime(duration))
        }
        if record.totalCharacters > 0 {
            parts.append(record.totalCharacters >= 10000
                ? String(format: "%.1f 万字", Double(record.totalCharacters) / 10000)
                : "\(record.totalCharacters) 字")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch book.mediaType {
        case .comic:
            NavigationLink {
                ComicReaderView(book: book, record: record,
                                startPage: progress?.pageIndex ?? 0)
            } label: {
                Text(progress == nil ? "开始看漫画" : "继续看漫画")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent).tint(Yueli.accent)
        case .video:
            NavigationLink {
                VideoPlayerView(book: book, record: record)
            } label: {
                Text(progress == nil ? "播放" : "继续播放")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent).tint(Yueli.accent)
        default:
            NavigationLink {
                LocalTextReaderView(book: book, record: record,
                                    startChapter: progress?.chapterIndex ?? 0)
            } label: {
                Text(progress == nil ? "开始阅读" : "继续阅读")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent).tint(Yueli.accent)
        }
    }

    private var chapterList: some View {
        let visible = showAllChapters ? record.chapters : Array(record.chapters.prefix(50))
        return GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("目录", systemImage: "list.bullet").font(.headline)
                        .foregroundStyle(Yueli.ink)
                    Spacer()
                    Text("共 \(record.chapters.count) 章")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visible) { chapter in
                        NavigationLink {
                            LocalTextReaderView(book: book, record: record,
                                                startChapter: chapter.index)
                        } label: {
                            HStack(spacing: 10) {
                                Text(chapter.title).font(.subheadline).lineLimit(1)
                                    .foregroundStyle(progress?.chapterIndex == chapter.index
                                        ? Yueli.accent : Yueli.ink)
                                if !chapter.imageFiles.isEmpty {
                                    Image(systemName: "photo")
                                        .font(.caption).foregroundStyle(Yueli.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 7)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                if !showAllChapters, record.chapters.count > 50 {
                    Button("展开全部 \(record.chapters.count) 章") {
                        showAllChapters = true
                    }
                    .font(.subheadline).foregroundStyle(Yueli.accent)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var comicPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("页面预览").font(.headline).foregroundStyle(Yueli.ink)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                      spacing: 10) {
                ForEach(Array(record.pageFiles.prefix(12).enumerated()), id: \.offset) { index, page in
                    NavigationLink {
                        ComicReaderView(book: book, record: record, startPage: index)
                    } label: {
                        LocalFileImageView(
                            path: LocalLibrary.fileURL(for: record, relative: page).path,
                            maxPixel: 360)
                            .aspectRatio(3 / 4, contentMode: .fill)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            if record.pageFiles.count > 12 {
                Text("共 \(record.pageFiles.count) 页，点任意页从该页开始看。")
                    .font(.caption).foregroundStyle(Yueli.secondary)
            }
        }
    }
}

// MARK: - 本地文本阅读页（TXT / EPUB，含图片章节）
//
// 与 ReaderView 共用排版设置（store.readerSettings）、ReaderPaginator 分页、
// recordProgress 与 v18 铬层（ReaderChromeV18 / 头像面板 / ReaderSettingsPanel，
// 本地无书源评论故气泡项禁用、无书源项如实变灰）；区别仅在正文来源是本地存盘。

/// 滚动模式内容 frame 上报（折算当前页码用）。
struct LocalScrollFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

struct LocalReaderBlock: Identifiable {
    enum Kind {
        case text(String)
        case image(String)
    }
    var id: Int
    var kind: Kind
}

struct LocalTextReaderView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemScheme
    var book: Book
    var record: LocalBookRecord
    var startChapter: Int = 0

    @State private var chapterIndex = 0
    @State private var pageIndex = 0
    @State private var pages: [ReaderPage] = []
    @State private var blocks: [LocalReaderBlock] = []
    @State private var rawBody = ""
    @State private var loadError: String?
    @State private var isLoadingChapter = true
    @State private var loadGeneration = 0
    @State private var paginateGeneration = 0
    @State private var showChrome = false
    @State private var showSettings = false
    @State private var showChapters = false
    @State private var lastTapAt: Date?
    @State private var lastTapLocation: CGPoint?
    @State private var pageGlobalOrigin: CGPoint = .zero
    @State private var showBookmarks = false
    @State private var showBookPanel = false
    @State private var settingsInitialSection: ReaderPanelSection?
    @State private var toastText: String?
    @State private var showThemeWorkshop = false
    @State private var bookmarks: [ReaderBookmark] = []
    @State private var viewport: CGSize = .zero
    @State private var zoomImage: ZoomImageItem?
    @State private var sessionStart = Date()
    @State private var pagesTurned = 0
    /// 滚动模式待定位的块序号（续读恢复 / 书签跳转 / 切章回顶）。
    @State private var pendingScrollBlock: Int?
    /// 翻页方向（1 下一页 / -1 上一页），与在线阅读同一套过渡。
    @State private var turnDirection: Int = 1
    /// 长按选字「替换净化」输入框。
    @State private var showPurifyAlert = false
    @State private var purifyFind = ""
    @State private var purifyReplace = ""

    private var settings: ReaderSettings { store.readerSettings }
    private var chapter: LocalChapterRecord? {
        record.chapters.indices.contains(chapterIndex) ? record.chapters[chapterIndex] : nil
    }
    private var hasImages: Bool {
        rawBody.contains(localImageMarkerPrefix)
    }
    private var useScrollMode: Bool {
        hasImages || settings.pageMode == 2
    }
    /// 纸面与在线阅读同一套色板：跟随系统时按系统外观选浅/深，否则按夜间开关。
    private var effectiveDark: Bool {
        settings.followSystem ? systemScheme == .dark : settings.night
    }
    private var paperEntry: (paper: Color, ink: Color, name: String) {
        ReaderPaperPalette.entry(dark: effectiveDark,
                                 index: effectiveDark ? settings.darkPaper : settings.lightPaper)
    }
    private var paperColor: Color { paperEntry.paper }
    private var inkColor: Color { paperEntry.ink }
    private var secondaryColor: Color { paperEntry.ink.opacity(0.55) }
    /// 显示段落：与在线阅读同一净化/缩进处理，分页测高与渲染用同一份文本。
    private var paragraphs: [String] {
        rawBody.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix(localImageMarkerPrefix) }
            .map { ReaderTextStyling.displayParagraph($0, settings: settings, bookId: book.id) }
    }
    /// 朗读文本：去掉图片标记的本章正文。
    private var speechText: String {
        blocks.compactMap { block -> String? in
            if case .text(let paragraph) = block.kind { return paragraph }
            return nil
        }.joined(separator: "\n")
    }
    private var isBookmarked: Bool {
        bookmarks.contains { $0.chapterIndex == chapterIndex && $0.pageIndex == pageIndex }
    }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        GeometryReader { geo in
            ZStack {
                ReaderPaperBackground(
                    paper: paperColor, ink: inkColor, dark: effectiveDark,
                    peach: !effectiveDark && settings.lightPaper == 0)
                content(size: geo.size)
                                if showBookPanel {
                    Color.black.opacity(0.18).ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showBookPanel = false
                            }
                        }
                }
                if showSettings {
                    Color.black.opacity(0.12).ignoresSafeArea()
                        .onTapGesture { closeSettings() }
                }
                if showChrome && !isLoadingChapter && loadError == nil { chrome }
                if showBookPanel {
                    VStack {
                        HStack {
                            Spacer()
                            bookPanel
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 66)
                    .transition(.opacity.combined(
                        with: .scale(scale: 0.96, anchor: .topTrailing)))
                }
                if showSettings {
                    VStack {
                        Spacer()
                        ReaderSettingsPanel(
                            showBubbles: .constant(true),
                            showChapterEnd: .constant(true),
                            chapterTitle: chapter?.title ?? book.title,
                            chapterText: speechText,
                            showsCommentOptions: false,
                            bookId: book.id,
                            bookTitle: book.title,
                            initialSection: settingsInitialSection,
                            onClose: { closeSettings() },
                            onThemeWorkshop: { showThemeWorkshop = true })
                        .environmentObject(store)
                        .padding(.horizontal, 10).padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                if let toastText {
                    VStack {
                        Spacer()
                        ReaderToastV18(text: toastText)
                            .padding(.bottom, 118)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                viewport = geo.size
                sessionStart = Date()
                let bid = book.id
                Task.detached(priority: .utility) {
                    ReaderFontStore.registerAll()
                    let marks = ReaderBookmarkStore.list(bookId: bid)
                    await MainActor.run { bookmarks = marks }
                }
                UIDevice.current.isBatteryMonitoringEnabled = true
                UIApplication.shared.isIdleTimerDisabled = settings.keepAwake
                let saved = store.shelf.first { $0.id == book.id }?.progress
                let target = min(max(startChapter, 0), max(record.chapters.count - 1, 0))
                loadChapter(target, restorePage: saved?.chapterIndex == target)
            }
            .onChange(of: geo.size) { size in
                guard abs(size.width - viewport.width) > 2
                    || abs(size.height - viewport.height) > 2 else { return }
                viewport = size
                Task { await repaginate(keepPage: true) }
            }
            .onChange(of: settings) { _ in Task { await repaginate(keepPage: true) } }
            .onChange(of: settings.keepAwake) { awake in
                UIApplication.shared.isIdleTimerDisabled = awake
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
                saveProgress()
                ReadingActivityStore.record(
                    seconds: min(Date().timeIntervalSince(sessionStart), 4 * 3600),
                    pages: pagesTurned)
            }
        }
        .preferredColorScheme(settings.followSystem ? nil : (effectiveDark ? .dark : .light))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .environment(\.readerTextActions, textActions)
        .alert("替换净化", isPresented: $showPurifyAlert) {
            TextField("查找", text: $purifyFind)
            TextField("替换为（留空即删除）", text: $purifyReplace)
            Button("取消", role: .cancel) {}
            Button("添加规则") { addPurifyRule() }
        } message: {
            Text("显示前把正文中的查找词替换掉，原文数据不动。")
        }
        .sheet(isPresented: $showChapters) { chapterSheet.glassSheet() }
        .sheet(isPresented: $showBookmarks) { bookmarksSheet.glassSheet() }
        .sheet(isPresented: $showThemeWorkshop) {
            NavigationStack { ThemeWorkshopView() }.glassSheet()
        }
        .fullScreenCover(item: $zoomImage) { item in
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                ZoomableImageView(path: item.path)
                Button {
                    zoomImage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
            }
        }
    }

    // MARK: v18 铬层与头像面板（与在线阅读共用同一套组件）

    private var chrome: some View {
        ReaderChromeV18(
            book: book, inkColor: inkColor, secondaryColor: secondaryColor,
            effectiveDark: effectiveDark, avatarHighlighted: showBookPanel,
            onDismiss: { dismiss() },
            onAvatar: {
                withAnimation(.easeOut(duration: 0.22)) { showBookPanel.toggle() }
            },
            onTOC: { showChapters = true },
            onSettings: {
                settingsInitialSection = nil
                withAnimation(.easeOut(duration: 0.25)) { showSettings = true }
            },
            onSetDark: { dark in
                var updated = store.readerSettings
                updated.followSystem = false
                updated.night = dark
                store.readerSettings = updated
                store.readerSettings.preset = .custom
            },
            onPrevChapter: { loadChapter(chapterIndex - 1, restorePage: false) },
            onNextChapter: { loadChapter(chapterIndex + 1, restorePage: false) })
    }


    private func closeSettings() {
        withAnimation(.easeOut(duration: 0.22)) { showSettings = false }
        settingsInitialSection = nil
    }

    private var bookPanel: some View {
        ReaderBookPanelV18(
            book: book,
            configText: "本地文件 · \(record.format)",
            progressText: "\(pageIndex + 1) / \(max(pages.count, 1)) 页",
            actions: bookActions,
            inkColor: inkColor, secondaryColor: secondaryColor)
    }

    /// 本地书八宫格：刷新（重读本章文件）/ 替换净化 / 书签列表真功能；
    /// 刷新目录/清缓存/登录/换源/浏览器无书源可接，如实禁用变灰，不造假。
    private var bookActions: [ReaderBookAction] {
        [
            ReaderBookAction(id: "refresh", label: "刷新", icon: "arrow.clockwise") {
                showBookPanel = false
                loadChapter(chapterIndex, restorePage: false,
                            restorePageIndex: pageIndex)
                showToast("已重新读取本章")
            },
            ReaderBookAction(id: "refreshTOC", label: "刷新目录",
                             icon: "list.bullet.indent", enabled: false) {},
            ReaderBookAction(id: "clearCache", label: "清缓存刷新",
                             icon: "trash", enabled: false) {},
            ReaderBookAction(id: "login", label: "登录", icon: "person",
                             enabled: false) {},
            ReaderBookAction(id: "switch", label: "换源",
                             icon: "arrow.left.arrow.right", enabled: false) {},
            ReaderBookAction(id: "purify", label: "替换净化", textIcon: "A→B") {
                showBookPanel = false
                settingsInitialSection = .purify
                withAnimation(.easeOut(duration: 0.25)) { showSettings = true }
            },
            ReaderBookAction(id: "bookmarks", label: "书签列表", icon: "bookmark") {
                showBookPanel = false
                showBookmarks = true
            },
            ReaderBookAction(id: "browser", label: "浏览器打开", icon: "globe",
                             enabled: false) {},
        ]
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            withAnimation { if toastText == text { toastText = nil } }
        }
    }


    // MARK: 长按选字菜单动作（书签/高亮/替换净化，真实落盘）

    private var textActions: ReaderTextActions {
        ReaderTextActions(
            bookId: book.id,
            onBookmark: { _ in
                if isBookmarked {
                    showToast("本页已有书签")
                } else {
                    toggleBookmark()
                    showToast("已加书签")
                }
            },
            onHighlight: { selected in
                let keyword = String(selected.prefix(40))
                if store.readerSettings.highlightRules.contains(where: { $0.keyword == keyword }) {
                    showToast("已有这条高亮规则")
                } else {
                    store.readerSettings.highlightRules.append(
                        HighlightRule(keyword: keyword))
                    showToast("已高亮「\(keyword)」")
                }
            },
            onPurifyRequest: { selected in
                purifyFind = String(selected.prefix(60))
                purifyReplace = ""
                showPurifyAlert = true
            },
            onToast: { showToast($0) },
            onTap: { windowLocation in
                let location = CGPoint(
                    x: windowLocation.x - pageGlobalOrigin.x,
                    y: windowLocation.y - pageGlobalOrigin.y)
                if useScrollMode {
                    guard !isDuplicateTap(at: location) else { return }
                    withAnimation {
                        if showBookPanel { showBookPanel = false }
                        else if showSettings { closeSettings() }
                        else { showChrome.toggle() }
                    }
                } else {
                    handleTap(at: location, width: viewport.width)
                }
            })
    }

    private func isDuplicateTap(at location: CGPoint) -> Bool {
        let now = Date()
        defer {
            lastTapAt = now
            lastTapLocation = location
        }
        guard let lastTapAt, let lastTapLocation,
              now.timeIntervalSince(lastTapAt) < 0.35,
              hypot(location.x - lastTapLocation.x,
                    location.y - lastTapLocation.y) < 24
        else { return false }
        return true
    }

    private func addPurifyRule() {
        let find = purifyFind.trimmingCharacters(in: .whitespaces)
        guard !find.isEmpty else { return }
        store.readerSettings.replaceRules.append(
            PurifyRule(find: find, replace: purifyReplace))
        showToast(purifyReplace.isEmpty
                  ? "已净化删除「\(find)」"
                  : "已替换「\(find)」→「\(purifyReplace)」")
    }

    private func toggleBookmark() {
        if isBookmarked {
            bookmarks.removeAll { $0.chapterIndex == chapterIndex && $0.pageIndex == pageIndex }
        } else {
            bookmarks.append(ReaderBookmark(chapterIndex: chapterIndex,
                                            chapterTitle: chapter?.title ?? "",
                                            pageIndex: pageIndex))
        }
        ReaderBookmarkStore.save(bookmarks, bookId: book.id)
    }

    // MARK: 正文

    @ViewBuilder
    private func content(size: CGSize) -> some View {
        if isLoadingChapter {
            ZStack(alignment: .topLeading) {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载正文…").font(.subheadline)
                        .foregroundStyle(secondaryColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                ReaderBackButton(inkColor: inkColor) { dismiss() }
                .padding(.horizontal, 16)
                .padding(.top, 10)
            }
        } else if let loadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28)).foregroundStyle(secondaryColor)
                Text(loadError).font(.subheadline).foregroundStyle(secondaryColor)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Button("返回") { dismiss() }
                    .systemGlassButton(prominent: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if useScrollMode {
            scrollContent
        } else {
            pagedContent(size: size)
        }
    }

    private var scrollContent: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: settings.paragraphSpacing) {
                if settings.showChapterTitle { chapterTitle }
                ForEach(blocks) { block in
                    Group {
                        switch block.kind {
                        case .text(let paragraph):
                            ReaderParagraphText(
                                text: ReaderTextStyling.displayParagraph(paragraph, settings: settings, bookId: book.id),
                                settings: settings, inkColor: inkColor)
                        case .image(let source):
                            imageBlock(source)
                        }
                    }
                    .id(block.id)
                }
                HStack(spacing: 14) {
                    Button("上一章") { loadChapter(chapterIndex - 1, restorePage: false) }
                        .systemGlassButton()
                        .disabled(chapterIndex <= 0)
                    Spacer()
                    Button("下一章") { loadChapter(chapterIndex + 1, restorePage: false) }
                        .systemGlassButton(prominent: true)
                        .disabled(chapterIndex >= record.chapters.count - 1)
                }
                .padding(.top, 18)
            }
            .padding(.horizontal, settings.horizontalMargin)
            .padding(.top, ReaderV18.topInset + settings.topMargin)
            .padding(.bottom, ReaderV18.bottomInset + settings.bottomMargin + 24)
            .background {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: LocalScrollFrameKey.self,
                        value: geo.frame(in: .named("localReaderScroll")))
                }
            }
        }
        .coordinateSpace(name: "localReaderScroll")
        .onPreferenceChange(LocalScrollFrameKey.self) { frame in
            // 滚动位置折算成页码：浮岛页码/书签/续读进度在滚动与
            // 图片章里也真实跟随，不再恒为第 1 页。
            guard useScrollMode, pages.count > 1, frame.height > viewport.height else { return }
            let fraction = min(max(-frame.minY / (frame.height - viewport.height), 0), 1)
            let approx = Int((fraction * Double(pages.count - 1)).rounded())
            if approx != pageIndex { pageIndex = approx }
        }
        .onChange(of: pendingScrollBlock) { target in
            guard let target else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                proxy.scrollTo(target, anchor: .top)
                pendingScrollBlock = nil
            }
        }
        .onAppear {
            if let target = pendingScrollBlock {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(target, anchor: .top)
                    pendingScrollBlock = nil
                }
            }
        }
        .onTapGesture {
            withAnimation {
                if showBookPanel { showBookPanel = false }
                else if showSettings { closeSettings() }
                else { showChrome.toggle() }
            }
        }
        }
    }

    /// 页码 → 滚动块序号（按比例折算，图片章同样适用）。
    private func scrollBlock(forPage page: Int) -> Int {
        guard blocks.count > 1, pages.count > 1 else { return 0 }
        let fraction = Double(min(max(page, 0), pages.count - 1)) / Double(pages.count - 1)
        return Int((fraction * Double(blocks.count - 1)).rounded())
    }

    private func pagedContent(size: CGSize) -> some View {
        ZStack {
            VStack(alignment: .leading, spacing: settings.paragraphSpacing) {
                if settings.showHeader { headerRow }
                if pageIndex == 0 && settings.showChapterTitle { chapterTitle }
                if pages.indices.contains(pageIndex) {
                    ForEach(pages[pageIndex]) { block in
                        ReaderParagraphText(text: block.text, settings: settings, inkColor: inkColor)
                    }
                }
                Spacer()
                footerRow
            }
            .padding(.horizontal, settings.horizontalMargin)
            .padding(.top, ReaderV18.topInset + settings.topMargin)
            .padding(.bottom, ReaderV18.bottomInset + settings.bottomMargin)
            .id("\(chapterIndex)-\(pageIndex)")
            .transition(pageTransition)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { pageGlobalOrigin = geo.frame(in: .global).origin }
                .onChange(of: geo.frame(in: .global).origin) { origin in
                    pageGlobalOrigin = origin
                }
        })
        .gesture(SpatialTapGesture().onEnded { value in
            handleTap(at: value.location, width: size.width)
        })
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
            let dx = value.translation.width
            let predicted = value.predictedEndTranslation.width
            if abs(dx) > 32, abs(dx) > abs(value.translation.height) {
                turnPage(dx < 0 ? 1 : -1)
            } else if abs(predicted) > 90,
                      abs(predicted) > abs(value.predictedEndTranslation.height) {
                turnPage(predicted < 0 ? 1 : -1)
            }
        })
    }

    /// 分页手势：横滑翻页；点按先关设置/铬层，再左右三分区翻页/呼出（与在线阅读一致）。
    private func handleTap(at location: CGPoint, width: CGFloat) {
        guard !isDuplicateTap(at: location) else { return }
        if showBookPanel {
            withAnimation { showBookPanel = false }
            return
        }
        if showSettings {
            closeSettings()
            return
        }
        let col = min(2, max(0, Int(location.x / max(width, 1) * 3)))
        let row = min(2, max(0, Int(location.y / max(viewport.height, 1) * 3)))
        let zone = row * 3 + col
        let action = settings.tapZones.indices.contains(zone) ? settings.tapZones[zone] : 3
        switch action {
        case 1: turnPage(-1)
        case 2: turnPage(1)
        case 4: showChapters = true
        case 5:
            settingsInitialSection = nil
            withAnimation(.easeOut(duration: 0.25)) { showSettings = true }
        case 6: toggleBookmark()
        case 3: withAnimation { showChrome.toggle() }
        default: break
        }
    }

    private var pageTransition: AnyTransition {
        ReaderPageTurn.transition(mode: settings.pageMode,
                                  direction: turnDirection,
                                  paper: paperColor, ink: inkColor)
    }

    private var chapterTitle: some View {
        ReaderChapterHeader(
            chapterTitle: chapter?.title ?? "",
            bookTitle: book.title,
            chapterIndex: chapterIndex,
            inkColor: inkColor, secondaryColor: secondaryColor,
            titleSize: settings.titleSize,
            centered: settings.titleAlignment == 1)
    }

    private var headerRow: some View {
        HStack {
            Text("\(book.title) · \(chapter?.title ?? "")")
                .font(.caption).foregroundStyle(secondaryColor).lineLimit(1)
            Spacer()
            Text(progressPercentText).font(.caption).foregroundStyle(secondaryColor)
        }
    }

    private var footerRow: some View {
        HStack(spacing: 12) {
            if settings.footerPage {
                Text("\(pageIndex + 1) / \(max(pages.count, 1))")
            }
            if settings.footerProgress {
                Text(progressPercentText)
            }
            Spacer()
            if settings.footerTime {
                Text(Date().formatted(date: .omitted, time: .shortened))
            }
            if settings.footerBattery && UIDevice.current.batteryLevel >= 0 {
                Text("\(Int(UIDevice.current.batteryLevel * 100))%")
            }
        }
        .font(.caption2).foregroundStyle(secondaryColor)
    }

    private var progressPercentText: String {
        guard !record.chapters.isEmpty else { return "" }
        let chapterPart = Double(chapterIndex) / Double(record.chapters.count)
        let pagePart = pages.isEmpty ? 0
            : Double(pageIndex + 1) / Double(max(pages.count, 1)) / Double(record.chapters.count)
        return "\(Int(((chapterPart + pagePart) * 100).rounded()))%"
    }

    @ViewBuilder
    private func imageBlock(_ source: String) -> some View {
        if source.hasPrefix("http://") || source.hasPrefix("https://") {
            AsyncImage(url: URL(string: source)) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                default:
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.gray.opacity(0.15))
                        .frame(height: 220)
                        .overlay(ProgressView())
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            let path = LocalLibrary.fileURL(for: record, relative: source).path
            LocalFileImageView(path: path, maxPixel: 1600)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: .infinity)
                .onTapGesture { zoomImage = ZoomImageItem(path: path) }
                .overlay(alignment: .bottomTrailing) {
                    Label("点按放大", systemImage: "magnifyingglass")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(8)
                }
        }
    }

    // MARK: 目录 / 书签 / 更多（与在线阅读共用）

    private var chapterSheet: some View {
        ReaderTOCSheet(
            titles: record.chapters.map(\.title), currentIndex: chapterIndex,
            inkColor: inkColor, secondaryColor: secondaryColor,
            bookmarks: $bookmarks, bookmarkBookId: book.id,
            onPickBookmark: { mark in
                showChapters = false
                if mark.chapterIndex != chapterIndex {
                    loadChapter(mark.chapterIndex, restorePage: false)
                }
                pageIndex = min(mark.pageIndex, max(pages.count - 1, 0))
                if useScrollMode {
                    pendingScrollBlock = scrollBlock(forPage: pageIndex)
                }
                saveProgress()
            }) { i in
            showChapters = false
            if i != chapterIndex { loadChapter(i, restorePage: false) }
        }
    }

    private var bookmarksSheet: some View {
        ReaderBookmarksSheet(
            bookId: book.id, bookmarks: $bookmarks,
            isCurrentBookmarked: isBookmarked,
            onToggleCurrent: { toggleBookmark() }) { mark in
            showBookmarks = false
            if mark.chapterIndex != chapterIndex {
                loadChapter(mark.chapterIndex, restorePage: false)
            }
            pageIndex = min(mark.pageIndex, max(pages.count - 1, 0))
            if useScrollMode {
                pendingScrollBlock = scrollBlock(forPage: pageIndex)
            }
            saveProgress()
        }
    }

    // MARK: 加载 / 分页 / 进度

    private func loadChapter(_ index: Int, restorePage: Bool,
                             toLastPage: Bool = false,
                             restorePageIndex: Int? = nil) {
        guard record.chapters.indices.contains(index) else { return }
        loadGeneration += 1
        let generation = loadGeneration
        chapterIndex = index
        isLoadingChapter = true
        let item = record.chapters[index]
        let record = self.record
        let settingsSnapshot = settings
        let width = viewport.width - settings.horizontalMargin * 2
        let height = viewport.height - ReaderV18.topInset - ReaderV18.bottomInset - settings.topMargin - settings.bottomMargin - 28
        // 读文件/解析/分页全在后台：整本一章的大 TXT/EPUB
        // 不再同步堵主线程点开就卡死。
        Task.detached(priority: .userInitiated) {
            let text = LocalLibrary.chapterText(record: record, chapter: item)
            let parsed = text.map { Self.parseBlocks($0) } ?? []
            let paras = (text ?? "").components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix(localImageMarkerPrefix) }
                .map { ReaderTextStyling.displayParagraph($0, settings: settingsSnapshot, bookId: book.id) }
            let paged = width > 0 ? ReaderPaginator.paginate(
                paragraphs: paras, bubbleCounts: [:], endSections: [],
                width: width, height: height,
                settings: settingsSnapshot,
                firstPageExtraHeight: settingsSnapshot.showChapterTitle
                    ? ReaderV18.chapterHeaderExtra : 0) : []
            await MainActor.run {
                guard generation == loadGeneration else { return }
                isLoadingChapter = false
                guard let text else {
                    loadError = "章节文件缺失，本地文件可能已被删除，请重新导入。"
                    rawBody = ""
                    blocks = []
                    pages = []
                    return
                }
                loadError = nil
                rawBody = text
                blocks = parsed
                pages = paged
                if toLastPage {
                    pageIndex = max(pages.count - 1, 0)
                } else if let restorePageIndex {
                    pageIndex = min(restorePageIndex, max(pages.count - 1, 0))
                } else if restorePage,
                   let saved = store.shelf.first(where: { $0.id == book.id })?.progress,
                   saved.chapterIndex == index {
                    pageIndex = min(saved.pageIndex, max(pages.count - 1, 0))
                } else {
                    pageIndex = 0
                }
                if useScrollMode {
                    pendingScrollBlock = scrollBlock(forPage: pageIndex)
                }
                saveProgress()
            }
        }
    }

    private static func parseBlocks(_ body: String) -> [LocalReaderBlock] {
        var blocks: [LocalReaderBlock] = []
        for line in body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(localImageMarkerPrefix), trimmed.hasSuffix(localImageMarkerSuffix) {
                let source = String(trimmed.dropFirst(localImageMarkerPrefix.count)
                    .dropLast(localImageMarkerSuffix.count))
                blocks.append(LocalReaderBlock(id: blocks.count, kind: .image(source)))
            } else if !trimmed.isEmpty {
                blocks.append(LocalReaderBlock(id: blocks.count, kind: .text(trimmed)))
            }
        }
        return blocks
    }

    private func repaginate(keepPage: Bool) async {
        guard viewport.width > 0, !rawBody.isEmpty else { return }
        paginateGeneration += 1
        let generation = paginateGeneration
        let width = viewport.width - settings.horizontalMargin * 2
        let height = viewport.height - ReaderV18.topInset - ReaderV18.bottomInset - settings.topMargin - settings.bottomMargin - 28
        let raw = rawBody
        let settingsSnapshot = settings
        let paged = await Task.detached(priority: .userInitiated) {
            let paras = raw.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix(localImageMarkerPrefix) }
                .map { ReaderTextStyling.displayParagraph($0, settings: settingsSnapshot, bookId: book.id) }
            return ReaderPaginator.paginate(
                paragraphs: paras, bubbleCounts: [:], endSections: [],
                width: width, height: height,
                settings: settingsSnapshot,
                firstPageExtraHeight: settingsSnapshot.showChapterTitle
                    ? ReaderV18.chapterHeaderExtra : 0)
        }.value
        guard generation == paginateGeneration else { return }
        pages = paged
        if keepPage {
            pageIndex = min(pageIndex, max(pages.count - 1, 0))
        }
    }

    private func turnPage(_ delta: Int) {
        turnDirection = delta >= 0 ? 1 : -1
        if useScrollMode {
            // 滚动模式无页概念：进度胶囊的上下钮切章。
            loadChapter(chapterIndex + delta, restorePage: false)
            return
        }
        let next = pageIndex + delta
        if next < 0 {
            if chapterIndex > 0 {
                loadChapter(chapterIndex - 1, restorePage: false,
                            toLastPage: true)
            }
        } else if next >= pages.count {
            loadChapter(chapterIndex + 1, restorePage: false)
        } else {
            withAnimation(ReaderPageTurn.animation(mode: settings.pageMode)) {
                pageIndex = next
            }
            pagesTurned += 1
            saveProgress()
        }
    }

    private func saveProgress() {
        guard let chapter else { return }
        store.recordProgress(book: book, progress: ReadingProgress(
            chapterIndex: chapterIndex,
            chapterTitle: chapter.title,
            pageIndex: pageIndex,
            totalChapters: record.chapters.count,
            lastReadAt: Date()))
    }
}
