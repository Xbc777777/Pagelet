import Foundation

/// 本地 JSON 持久化：Application Support/fuye/*.json，原子写，损坏回退默认值。
///
/// 性能：save 只更新进程内缓存并把编码+写盘丢到后台串行队列，同名多次 save
/// 合并成一次（只写最新值）。几百书源时 sources 数组含每源 rawJSON，
/// 同步在主线程编码整份 JSON 是导入/检测卡顿的主因之一。
/// load 先查进程内缓存，保证「刚 save 就 load」读到最新值（本地库 upsert 后回查）。
enum Persistence {
    private static let lock = NSLock()
    private static var cache: [String: Any] = [:]
    /// 每名一个递增代号：后台任务执行时若已有更新的 save，跳过旧值不写。
    private static var generations: [String: Int] = [:]
    private static let writeQueue = DispatchQueue(
        label: "fuye.persistence", qos: .utility)

    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("fuye", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func load<T: Decodable>(_ type: T.Type, name: String, fallback: T) -> T {
        lock.lock()
        let cached = cache[name]
        lock.unlock()
        if let value = cached as? T { return value }
        let url = directory.appendingPathComponent(name + ".json")
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(T.self, from: data) else {
            return fallback
        }
        lock.lock()
        if cache[name] == nil { cache[name] = value }
        lock.unlock()
        return value
    }

    static func save<T: Encodable>(_ value: T, name: String) {
        lock.lock()
        cache[name] = value
        let generation = (generations[name] ?? 0) + 1
        generations[name] = generation
        lock.unlock()
        // 短暂合并窗口：检测结果逐个写回、批量启停等连发 save 只落盘一次。
        writeQueue.asyncAfter(deadline: .now() + 0.25) {
            lock.lock()
            let isLatest = generations[name] == generation
            lock.unlock()
            guard isLatest,
                  let data = try? JSONEncoder().encode(value) else { return }
            let url = directory.appendingPathComponent(name + ".json")
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 清理页用：某个持久化文件的真实字节数（不存在为 0）。
    static func fileSize(name: String) -> Int64 {
        let url = directory.appendingPathComponent(name + ".json")
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 清理页用：删除某个持久化文件并清进程内缓存（代号递增使待写任务失效）。
    static func remove(name: String) {
        lock.lock()
        cache[name] = nil
        generations[name] = (generations[name] ?? 0) + 1
        lock.unlock()
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(name + ".json"))
    }
}
