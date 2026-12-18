import Foundation
import os

/// 阅读看门狗：面包屑检查点 + 主线程心跳。
/// 后台每秒 ping 主队列，>2 秒无响应记一条 stall（含最后检查点），
/// 落盘 Documents/reader-watchdog.log，下次可定位卡在哪一步。
final class ReaderWatchdog {
    static let shared = ReaderWatchdog()
    private let queue = DispatchQueue(label: "fuye.reader.watchdog", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastCheckpoint = "none"
    private var lastPing = Date()
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.moyue.app", category: "reader-watchdog")

    func start(bookTitle: String) {
        checkpoint("readerAppear book=\(bookTitle)")
        lock.lock(); lastPing = Date(); lock.unlock()
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        checkpoint("readerDisappear")
        queue.async { [weak self] in
            self?.timer?.cancel(); self?.timer = nil
        }
    }

    func checkpoint(_ name: String) {
        lock.lock(); lastCheckpoint = name; lock.unlock()
        log.info("checkpoint \(name, privacy: .public)")
        append("checkpoint \(name)")
    }

    private func tick() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.lastPing = Date(); self.lock.unlock()
        }
        lock.lock()
        let stall = Date().timeIntervalSince(lastPing)
        let cp = lastCheckpoint
        lock.unlock()
        if stall > 2 {
            log.error("MAIN THREAD STALL \(stall, format: .fixed(precision: 1))s after \(cp, privacy: .public)")
            append("STALL \(String(format: "%.1f", stall))s after \(cp)")
            lock.lock(); lastPing = Date(); lock.unlock()
        }
    }

    private func append(_ line: String) {
        queue.async {
            guard let dir = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask).first else { return }
            let url = dir.appendingPathComponent("reader-watchdog.log")
            let stamp = ISO8601DateFormatter().string(from: Date())
            let data = Data("\(stamp) \(line)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile(); handle.write(data); try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}
