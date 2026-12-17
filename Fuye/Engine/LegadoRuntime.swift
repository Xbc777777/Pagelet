import Foundation
import UIKit

#if canImport(LegadoCoreEngine)
import LegadoCoreEngine
#endif

/// Legado JVM 运行时（Swift 原生版）：启动状态机 + invoke 队列。
///
/// 移植自 Flutter 基线 ios/Runner/LegadoBridgePlugin.swift 的
/// LegadoBridgeRuntime（浮页原创代码），去掉 Flutter 通道层：
/// - 初始化在串行 control 队列上执行，绝不阻塞主线程；
/// - execute 在并发 work 队列上调用 LegadoEngine.invoke（同步阻塞 JVM 线程）；
/// - 未链接 LegadoCoreEngine.xcframework 时 isEngineLinked=false，
///   execute 直接抛 EngineError.unavailable，UI 如实提示，不假装可用。
///
/// 引擎核心（LegadoJvmEngine + OpenJDK Mobile）为 GPL-3.0 /
/// GPL-2.0+Classpath Exception，接入分发须履行对应源码义务，
/// 见仓库 native/legado_engine/README.md 与根 LICENSE。
final class LegadoRuntime {
    static let shared = LegadoRuntime()

    let dataDirectory: URL
    let host: MoyueLegadoHost

    /// xcframework 是否已链接进包。
    var isEngineLinked: Bool { MoyueLegadoHost.isEngineLinked }

    private let controlQueue = DispatchQueue(
        label: "com.moyue.app.legado.control", qos: .userInitiated)
    private let workQueue = DispatchQueue(
        label: "com.moyue.app.legado.work",
        qos: .userInitiated, attributes: .concurrent)

    private enum State {
        case idle
        case booting
        case booted
        case failed(String, Date)
    }

    private let lock = NSLock()
    private var state: State = .idle
    private var waiters: [(Bool, String?) -> Void] = []
    private var sequence = 0

    private init() {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        dataDirectory = base.appendingPathComponent("LegadoJvmState", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dataDirectory, withIntermediateDirectories: true)
        host = MoyueLegadoHost(dataDirectory: dataDirectory)

        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil
        ) { [weak self] _ in
            self?.trimMemory()
        }
    }

    /// 预热 JVM（App 启动后调用，不阻塞启动）。
    func warmUp() {
        ensureBooted { _, _ in }
    }

    /// 探活：触发初始化并最多等 1.5 秒；框架已链接但 JVM 仍在启动时
    /// 返回 true——execute 会在内部等启动完成；未链接或初始化已失败返回 false。
    func probe() async -> Bool {
        guard isEngineLinked else { return false }
        return await withCheckedContinuation { continuation in
            let gate = NSLock()
            var answered = false
            func answer(_ value: Bool) {
                gate.lock()
                if answered {
                    gate.unlock()
                    return
                }
                answered = true
                gate.unlock()
                continuation.resume(returning: value)
            }
            ensureBooted { ok, _ in answer(ok) }
            controlQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else {
                    answer(false)
                    return
                }
                self.lock.lock()
                let stillBooting: Bool
                if case .booting = self.state { stillBooting = true } else { stillBooting = false }
                self.lock.unlock()
                answer(stillBooting)
            }
        }
    }

    /// 执行一个引擎动作。payload 为字典，内部序列化为 JSON；
    /// 结果顶层非字典时包装为 ["items": ...] / ["result": ...]。
    /// 结果含非空 error/exception 字段时抛 EngineError.failed（与 Dart 侧语义一致）。
    /// timeout 秒未返回则 cancel 并抛超时错误。
    func execute(
        action: String,
        payload: [String: Any],
        timeout: TimeInterval = 60
    ) async throws -> [String: Any] {
        guard isEngineLinked else {
            throw EngineError.unavailable(
                "JVM 书源引擎尚未接入本包（LegadoCoreEngine.xcframework 待 CI 构建后链接）")
        }
        let payloadJson = MoyueJSON.stringify(payload) ?? "{}"
        lock.lock()
        sequence += 1
        let taskId = String(sequence)
        lock.unlock()

        return try await withCheckedThrowingContinuation { continuation in
            let gate = NSLock()
            var finished = false
            func finish(_ result: Result<[String: Any], Error>) {
                gate.lock()
                if finished {
                    gate.unlock()
                    return
                }
                finished = true
                gate.unlock()
                continuation.resume(with: result)
            }
            workQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.cancel(taskId: taskId)
                finish(.failure(EngineError.failed("Legado 书源加载超时")))
            }
            ensureBooted { [weak self] ok, message in
                guard let self else {
                    finish(.failure(EngineError.unavailable("引擎运行时已释放")))
                    return
                }
                guard ok else {
                    finish(.failure(EngineError.unavailable(
                        message ?? "Legado 原生引擎不可用")))
                    return
                }
                self.workQueue.async {
                    finish(self.invoke(
                        action: action, payloadJson: payloadJson, taskId: taskId))
                }
            }
        }
    }

    func cancel(taskId: String) {
        host.cancelWebViewLoad(taskId: taskId)
        controlQueue.async { [weak self] in
            guard let self, self.isBooted else { return }
            #if canImport(LegadoCoreEngine)
            LegadoEngine.cancelTask(taskId)
            #endif
        }
    }

    private func trimMemory() {
        controlQueue.async { [weak self] in
            guard let self, self.isBooted else { return }
            #if canImport(LegadoCoreEngine)
            LegadoEngine.trimMemory()
            #endif
        }
    }

    private var isBooted: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .booted = state { return true }
        return false
    }

    // MARK: 启动

    private func ensureBooted(completion: @escaping (Bool, String?) -> Void) {
        guard isEngineLinked else {
            completion(false, "未链接 LegadoCoreEngine.xcframework")
            return
        }
        lock.lock()
        switch state {
        case .booted:
            lock.unlock()
            completion(true, nil)
        case .booting:
            waiters.append(completion)
            lock.unlock()
        case .failed(let message, let at) where Date().timeIntervalSince(at) < 10:
            // 失败后 10 秒内不重复付启动成本；之后允许重试。
            lock.unlock()
            completion(false, message)
        case .idle, .failed:
            state = .booting
            waiters.append(completion)
            lock.unlock()
            controlQueue.async { [weak self] in self?.performBootstrap() }
        }
    }

    private func performBootstrap() {
        var failure: String?
        #if canImport(LegadoCoreEngine)
        do {
            _ = try LegadoEngine.initialize(withDataDir: dataDirectory.path)
            LegadoEngine.registerDefaultHost(host)
            if let config = MoyueDeviceInfo.runtimeConfigJson(dataDirectory: dataDirectory) {
                LegadoEngine.updateRuntimeConfig(config)
            }
        } catch {
            failure = error.localizedDescription
            NSLog("[LegadoRuntime] JVM bootstrap failed: %@", failure ?? "")
        }
        #else
        failure = "未链接 LegadoCoreEngine.xcframework"
        #endif

        lock.lock()
        if let failure {
            state = .failed(failure, Date())
        } else {
            state = .booted
        }
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter(failure == nil, failure)
        }
    }

    // MARK: invoke + 结果映射

    private func invoke(
        action: String, payloadJson: String, taskId: String
    ) -> Result<[String: Any], Error> {
        #if canImport(LegadoCoreEngine)
        let raw: String?
        do {
            raw = try LegadoEngine.invoke(
                action, payloadJson: payloadJson, host: host, taskId: taskId)
        } catch {
            return .failure(EngineError.failed(error.localizedDescription))
        }
        guard let raw, !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return .failure(EngineError.failed(
                "Legado 原生引擎没有返回结果（action=\(action)）"))
        }
        let dict: [String: Any]
        if let d = parsed as? [String: Any] {
            dict = d
        } else if let array = parsed as? [Any] {
            dict = ["items": array]
        } else {
            dict = ["result": parsed]
        }
        for field in ["error", "exception"] {
            if let message = dict[field] as? String, !message.isEmpty {
                return .failure(EngineError.failed(message))
            }
        }
        return .success(dict)
        #else
        return .failure(EngineError.unavailable(
            "未链接 LegadoCoreEngine.xcframework"))
        #endif
    }
}
