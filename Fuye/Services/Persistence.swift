import Foundation

/// 本地 JSON 持久化：Application Support/fuye/*.json，原子写，损坏回退默认值。
enum Persistence {
    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("fuye", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func load<T: Decodable>(_ type: T.Type, name: String, fallback: T) -> T {
        let url = directory.appendingPathComponent(name + ".json")
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(T.self, from: data) else {
            return fallback
        }
        return value
    }

    static func save<T: Encodable>(_ value: T, name: String) {
        let url = directory.appendingPathComponent(name + ".json")
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
