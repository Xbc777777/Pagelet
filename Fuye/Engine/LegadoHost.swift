//
//  MoyueLegadoHost.swift
//  浮页（Moyue）iOS 侧 Legado JVM 宿主实现
//  2026-12-17 由封存线模板接入 Runner；仍未经 Xcode 编译验证。
//  未链接 LegadoCoreEngine.xcframework 时文件末尾占位宿主生效（isEngineLinked=false）。
//
//  实现 Leaflow 的 LegadoPlatformHost 五原语协议
//  （LegadoJvmEngine/objc/LegadoEngine.h，GPL-3.0）：
//    1. webViewLoad       无头 WKWebView 加载（最小真实现）
//    2. presentUiPrompt   toast / openUrl / copyText 真实现；captcha / browser 降级 TODO
//    3. webCookies        WKWebsiteDataStore cookie 同步 / 清除
//    4. platformQuery     deviceInfo / store.op / entity.get（文件型 KV 降级）/
//                         evalPac（JavaScriptCore 最小实现）/ icloudRoot / uiAppearance
//    5. onDomainEvent     转发给插件的 EventChannel（无监听者时仅日志）
//
//  本文件为浮页原创实现，仅借鉴 Leaflow 宿主的接口用法（方法签名、payload 键名、
//  store.op 操作名），未搬入 Leaflow 的 Swift UI 代码。许可见工程根 LICENSE 与 native/legado_engine/README.md。
//
//  线程约定（与 Leaflow 宿主一致）：五原语由 JVM 线程同步调用，可能阻塞调用线程；
//  严禁在主线程调用 webViewLoad（内部需要等主线程的 WKWebView，会死锁，直接抛错）。
//

import CFNetwork
import Foundation
import JavaScriptCore
import UIKit
import WebKit

#if canImport(LegadoCoreEngine)
import LegadoCoreEngine
#endif

// MARK: - JSON 小工具

enum MoyueJSON {
    static func parseDict(_ json: String?) -> [String: Any] {
        guard let trimmed = json?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return dict
    }

    static func stringify(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 文件型 KV 存储（store.op / entity.get 降级后端）
//
// Leaflow 用 SQLite（LegadoStateStore）承载 cookie / kv_cache；浮页模板先用单个
// JSON 文件降级，语义对齐 store.op 协议（见 handleStoreOp）。数据量大或并发写
// 频繁时应换 SQLite。文件位于 Application Support/MoyueLegadoHost/store.json，
// 不放进 JVM 的 LegadoJvmState 目录，避免与 JVM 自有状态文件混杂。

final class MoyueHostStore {
    private struct Snapshot: Codable {
        var cookies: [String: String] = [:]          // domain -> cookie header（持久）
        var sessionCookies: [String: String] = [:]   // domain -> cookie header（会话）
        var kv: [String: KVEntry] = [:]
        var entities: [String: String] = [:]         // "kind|key" -> JSON 字符串
    }

    struct KVEntry: Codable {
        var value: String
        var deadline: Int64  // 毫秒时间戳，0 = 不过期
    }

    private let fileURL: URL
    private let queue = DispatchQueue(label: "org.example.pagelet.legado.host-store")
    private var snapshot: Snapshot

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("store.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) {
            snapshot = decoded
        } else {
            snapshot = Snapshot()
        }
    }

    private func persistLocked() {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 在串行队列上读写快照；mutating 为 true 时落盘。
    private func access<T>(mutating: Bool, _ body: (inout Snapshot) -> T) -> T {
        queue.sync {
            let result = body(&snapshot)
            if mutating { persistLocked() }
            return result
        }
    }

    // MARK: store.op 协议（操作名与返回 JSON 形状对齐 Leaflow LegadoStateStore）

    func handleStoreOp(payloadJson: String?) -> String? {
        let req = MoyueJSON.parseDict(payloadJson)
        guard let op = req["op"] as? String else { return nil }
        let ok = #"{"ok":true}"#
        let notFound = #"{"found":false}"#

        switch op {
        case "cookie.get":
            // 仅返回持久 cookie：会话 cookie 不得被 JVM 写回持久层。
            let domain = (req["domain"] as? String) ?? ""
            let value = access(mutating: false) { $0.cookies[domain] }
            guard let value, !value.isEmpty else { return notFound }
            return MoyueJSON.stringify(["found": true, "value": value])

        case "cookie.set":
            let domain = (req["domain"] as? String) ?? ""
            let value = (req["value"] as? String) ?? ""
            access(mutating: true) { $0.cookies[domain] = value }
            return ok

        case "cookie.setSession":
            let domain = (req["domain"] as? String) ?? ""
            let value = (req["value"] as? String) ?? ""
            access(mutating: true) { $0.sessionCookies[domain] = value }
            return ok

        case "cookie.deleteSession":
            let domain = (req["domain"] as? String) ?? ""
            access(mutating: true) { $0.sessionCookies.removeValue(forKey: domain) }
            return ok

        case "cookie.delete":
            let domain = (req["domain"] as? String) ?? ""
            access(mutating: true) {
                $0.cookies.removeValue(forKey: domain)
                $0.sessionCookies.removeValue(forKey: domain)
            }
            return ok

        case "cookie.deleteOkHttp":
            // 降级：本存储没有独立的 OkHttp cookie 罐，只清会话 cookie，
            // 避免误删持久登录态。TODO: 与 JVM 侧确认语义后调整。
            access(mutating: true) { $0.sessionCookies.removeAll() }
            return ok

        case "cookie.clearAll":
            access(mutating: true) {
                $0.cookies.removeAll()
                $0.sessionCookies.removeAll()
            }
            return ok

        case "cookie.all":
            let items = access(mutating: false) { $0.cookies }
            return MoyueJSON.stringify(["items": items])

        case "cookie.importAll":
            let items = (req["items"] as? [String: String]) ?? [:]
            access(mutating: true) { snap in
                for (domain, value) in items where !domain.isEmpty && !value.isEmpty {
                    snap.cookies[domain] = value
                }
            }
            return ok

        case "kv.get":
            let key = (req["key"] as? String) ?? ""
            let now = (req["now"] as? NSNumber)?.int64Value
                ?? Int64(Date().timeIntervalSince1970 * 1000)
            let hit = access(mutating: false) { $0.kv[key] }
            guard let hit, hit.deadline == 0 || hit.deadline > now else { return notFound }
            return MoyueJSON.stringify(
                ["found": true, "value": hit.value, "deadline": hit.deadline] as [String: Any])

        case "kv.set":
            let key = (req["key"] as? String) ?? ""
            let value = (req["value"] as? String) ?? ""
            let deadline = (req["deadline"] as? NSNumber)?.int64Value ?? 0
            access(mutating: true) { $0.kv[key] = KVEntry(value: value, deadline: deadline) }
            return ok

        case "kv.delete":
            let key = (req["key"] as? String) ?? ""
            access(mutating: true) { $0.kv.removeValue(forKey: key) }
            return ok

        case "kv.deletePrefix":
            let prefix = (req["prefix"] as? String) ?? ""
            guard !prefix.isEmpty else { return ok }
            access(mutating: true) { snap in
                snap.kv = snap.kv.filter { !$0.key.hasPrefix(prefix) }
            }
            return ok

        case "kv.clearExpired":
            let now = (req["now"] as? NSNumber)?.int64Value
                ?? Int64(Date().timeIntervalSince1970 * 1000)
            access(mutating: true) { snap in
                snap.kv = snap.kv.filter { $0.value.deadline == 0 || $0.value.deadline > now }
            }
            return ok

        case "kv.clearSourceVariables":
            // 键名约定与 Leaflow 一致：v_<sourceKey>_ 前缀 + 若干精确键。
            let sourceKey = (req["sourceKey"] as? String) ?? ""
            guard !sourceKey.isEmpty else { return ok }
            let exactKeys: Set<String> = [
                "sourceVariable_\(sourceKey)", "loginInfo_\(sourceKey)",
                "loginHeader_\(sourceKey)", "userInfo_\(sourceKey)",
                "explore_\(sourceKey)", "exploreKinds_\(sourceKey)",
                "infoMap_\(sourceKey)",
            ]
            let prefix = "v_\(sourceKey)_"
            access(mutating: true) { snap in
                snap.kv = snap.kv.filter {
                    !exactKeys.contains($0.key) && !$0.key.hasPrefix(prefix)
                }
            }
            return ok

        default:
            NSLog("[MoyueLegadoHost] unknown store.op: %@", op)
            return nil
        }
    }

    // MARK: entity.get 降级
    //
    // Leaflow 把书源 / 书籍 / 章节等实体快照放在内存里供 JVM 懒查询；
    // 浮页的实体数据在 Dart 侧，尚未打通到原生。模板先从文件 KV 读
    // （seedEntity 预置），未预置时返回空集合 / nil，JVM 走 payload 内
    // 自带数据的路径。TODO: Dart 侧新增通道把书架/书源快照同步下来。

    func seedEntity(kind: String, key: String, json: String) {
        access(mutating: true) { $0.entities["\(kind)|\(key)"] = json }
    }

    func handleEntityGet(payloadJson: String?) -> String? {
        let req = MoyueJSON.parseDict(payloadJson)
        guard let kind = req["kind"] as? String else { return nil }
        let key = (req["key"] as? String)
            ?? (req["bookUrl"] as? String)
            ?? (req["origin"] as? String)
            ?? ""
        if let hit = access(mutating: false, { $0.entities["\(kind)|\(key)"] }) {
            return hit
        }
        switch kind {
        case "bookSources", "books", "chapters", "httpTtsList", "replaceRules":
            return "[]"
        default:
            return nil
        }
    }
}

// MARK: - 设备信息 / 运行时配置

enum MoyueDeviceInfo {
    /// 覆盖默认 UA 的入口。TODO: 与 Dart 引擎的 UA 保持一致，避免同一书源
    /// 在两条引擎路径下被站点区别对待。
    static var userAgentOverride: String?

    static var userAgent: String {
        if let userAgentOverride, !userAgentOverride.isEmpty { return userAgentOverride }
        let version = UIDevice.current.systemVersion
        let osToken = version.replacingOccurrences(of: ".", with: "_")
        let major = version.split(separator: ".").first.map(String.init) ?? "17"
        if UIDevice.current.userInterfaceIdiom == .pad {
            return "Mozilla/5.0 (iPad; CPU OS \(osToken) like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 "
                + "Mobile/15E148 Safari/604.1"
        }
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osToken) like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 "
            + "Mobile/15E148 Safari/604.1"
    }

    /// JVM 侧以 androidId 充当设备标识（登录信息加密等也派生自它）。
    /// 用 identifierForVendor；取不到时用持久化 UUID 兜底，保证稳定。
    /// 注意：格式与 Leaflow 的设备标识未必一致，从 Leaflow 迁移的登录态
    /// 可能无法解密，属已知风险。
    static var deviceIdentifier: String {
        if let vendor = UIDevice.current.identifierForVendor?.uuidString, !vendor.isEmpty {
            return vendor
        }
        let key = "org.example.pagelet.legado.deviceId"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    /// JVM JS 沙箱根目录（书源脚本的文件读写落点），放在数据目录下。
    static func sandboxDirectory(dataDirectory: URL) -> URL {
        let dir = dataDirectory.appendingPathComponent("sandbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func currentIsDark() -> Bool {
        if Thread.isMainThread {
            return UITraitCollection.current.userInterfaceStyle == .dark
        }
        // 主线程从不阻塞等待 JVM，故同步切主线程读外观是安全的。
        return DispatchQueue.main.sync {
            UITraitCollection.current.userInterfaceStyle == .dark
        }
    }

    /// platformQuery("deviceInfo") 返回 JSON。键名对齐 JVM 期望
    /// （androidId / userAgent / sandboxRootPath + 系统代理字段）。
    static func deviceInfoJson(dataDirectory: URL) -> String? {
        var info: [String: Any] = [
            "androidId": deviceIdentifier,
            "userAgent": userAgent,
            "sandboxRootPath": sandboxDirectory(dataDirectory: dataDirectory).path,
            "platform": "ios",
            "osVersion": UIDevice.current.systemVersion,
            "model": UIDevice.current.model,
        ]
        if let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            func proxy(_ enableKey: String, _ hostKey: String, _ portKey: String,
                       _ outHost: String, _ outPort: String) {
                if (raw[enableKey] as? NSNumber)?.intValue == 1,
                   let host = raw[hostKey] as? String, !host.isEmpty,
                   let port = (raw[portKey] as? NSNumber)?.intValue, port > 0 {
                    info[outHost] = host
                    info[outPort] = port
                }
            }
            proxy(kCFNetworkProxiesHTTPEnable as String, kCFNetworkProxiesHTTPProxy as String,
                  kCFNetworkProxiesHTTPPort as String, "httpProxyHost", "httpProxyPort")
            proxy("HTTPSEnable", "HTTPSProxy", "HTTPSPort", "httpsProxyHost", "httpsProxyPort")
            proxy("SOCKSEnable", "SOCKSProxy", "SOCKSPort", "socksProxyHost", "socksProxyPort")
            if let exceptions = raw["ExceptionsList"] as? [String], !exceptions.isEmpty {
                info["proxyExceptions"] = exceptions
            }
            if (raw["ProxyAutoConfigEnable"] as? NSNumber)?.intValue == 1,
               let pac = raw["ProxyAutoConfigURLString"] as? String, !pac.isEmpty {
                info["pacUrl"] = pac
            }
        }
        return MoyueJSON.stringify(info)
    }

    /// LegadoEngine.updateRuntimeConfig / platformQuery("uiAppearance") 共用。
    /// 键名对齐 Leaflow 的运行时配置；配色/字号先给静态默认值，
    /// TODO: 接入浮页主题包（月璃）与阅读设置后动态推送。
    static func runtimeConfigJson(dataDirectory: URL) -> String? {
        let dark = currentIsDark()
        let cfg: [String: Any] = [
            "androidId": deviceIdentifier,
            "userAgent": userAgent,
            "sandboxRootPath": sandboxDirectory(dataDirectory: dataDirectory).path,
            "isDark": dark,
            "bgStr": "#F7F3E9",
            "bgStrNight": "#1C1C1E",
            "textColor": "#3E3D3B",
            "textColorNight": "#ADADAD",
            "accentColor": "#4A90E2",
            "textSize": 18,
            "lineSpacingExtra": 12,
            "paragraphSpacing": 2,
            "letterSpacing": 0.1,
            "paragraphIndent": "　　",
            "threadCount": 8,
            "debugRecording": false,
        ]
        return MoyueJSON.stringify(cfg)
    }
}

#if canImport(LegadoCoreEngine)

// MARK: - LegadoPlatformHost 五原语实现

final class MoyueLegadoHost: NSObject, LegadoPlatformHost {
    /// 是否已链接 LegadoCoreEngine.xcframework（插件据此决定 isAvailable）。
    static let isEngineLinked = true

    let dataDirectory: URL
    let store: MoyueHostStore

    /// 域事件转发（插件接到 EventChannel）；无监听者时为 nil，仅打日志。
    var onEvent: ((String, String?) -> Void)?

    private let loadersLock = NSLock()
    private var loadersByTaskId: [String: HeadlessWebViewLoader] = [:]

    init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
        let hostDir = dataDirectory.deletingLastPathComponent()
            .appendingPathComponent("MoyueLegadoHost", isDirectory: true)
        self.store = MoyueHostStore(directory: hostDir)
        super.init()
    }

    // MARK: 1. 无头 WKWebView 加载
    //
    // requestJson 键（对齐 JVM 下发）：url / html / headers / webJs /
    // sourceRegex / delayMs / timeoutMs / _leaflowTaskId。
    // 降级项（TODO）：webJs 的 java.* 桥接对象、cacheFirst 缓存、sessionId
    // 会话复用、encode 转码——模板只做「加载 → (可选) 执行 webJs →
    // 等 sourceRegex 命中 → 取 outerHTML + cookie」。

    func webViewLoad(withRequestJson requestJson: String) throws -> LegadoPlatformResponse {
        if Thread.isMainThread {
            throw NSError(
                domain: "org.example.pagelet.legado", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "webViewLoad 不能在主线程阻塞等待"])
        }
        let req = MoyueJSON.parseDict(requestJson)
        let timeoutMs = (req["timeoutMs"] as? NSNumber)?.doubleValue ?? 60_000
        let timeout = min(max(timeoutMs / 1000.0, 1.0), 120.0)
        let taskId = (req["_leaflowTaskId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let loader = HeadlessWebViewLoader(request: req, timeout: timeout)
        if let taskId, !taskId.isEmpty {
            loadersLock.lock()
            loadersByTaskId[taskId] = loader
            loadersLock.unlock()
        }
        defer {
            if let taskId, !taskId.isEmpty {
                loadersLock.lock()
                loadersByTaskId.removeValue(forKey: taskId)
                loadersLock.unlock()
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<LegadoPlatformResponse, Error>?
        loader.start { result in
            outcome = result
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + timeout + 5) == .timedOut {
            loader.cancel()
            throw NSError(
                domain: "org.example.pagelet.legado", code: -2,
                userInfo: [NSLocalizedDescriptionKey: "WebView 加载超时"])
        }
        switch outcome {
        case .success(let response):
            return response
        case .failure(let error):
            throw error
        case .none:
            throw NSError(
                domain: "org.example.pagelet.legado", code: -3,
                userInfo: [NSLocalizedDescriptionKey: "WebView 加载无结果"])
        }
    }

    /// cancelSubTask 域事件 / 插件 cancel 时中断对应的无头加载。
    func cancelWebViewLoad(taskId: String) {
        loadersLock.lock()
        let loader = loadersByTaskId[taskId]
        loadersLock.unlock()
        loader?.cancel()
    }

    // MARK: 2. 交互 UI 提示
    //
    // kind: captcha / browser / toast / openUrl / copyText。
    // toast / openUrl / copyText 为真实现；captcha 与 browser 需要
    // Flutter 侧弹窗/内嵌浏览器配合，模板明确降级：转发事件给 Dart 并
    // 返回空结果（statusCode 0），依赖验证码/网页登录的书源会失败，
    // 直到 Dart 侧补上提示 UI 并回传结果（TODO）。

    func presentUiPrompt(
        withKind kind: String, metaJson: String?, binaryData: Data?
    ) -> LegadoPlatformResponse? {
        let meta = MoyueJSON.parseDict(metaJson)
        switch kind {
        case "toast":
            let message = (meta["message"] as? String) ?? (metaJson ?? "")
            let isLong = (meta["isLong"] as? Bool) ?? false
            if !message.isEmpty {
                DispatchQueue.main.async { MoyueToast.show(message, isLong: isLong) }
            }
            return nil

        case "openUrl":
            if let urlString = meta["url"] as? String,
               let url = URL(string: urlString) {
                DispatchQueue.main.async { UIApplication.shared.open(url) }
            }
            return nil

        case "copyText":
            let text = (meta["text"] as? String) ?? (metaJson ?? "")
            DispatchQueue.main.async { UIPasteboard.general.string = text }
            return nil

        case "captcha":
            // TODO(captcha): meta 含 imageUrl，binaryData 为预下载的验证码图片；
            // 需 Dart 弹窗让用户输入后回传。降级返回空码，JVM 将按失败处理。
            NSLog("[MoyueLegadoHost] captcha prompt degraded (no UI yet)")
            onEvent?("uiPromptDegraded", metaJson)
            return LegadoPlatformResponse(
                url: (meta["imageUrl"] as? String) ?? "", body: "", bodyData: nil,
                statusCode: 0, headers: [:], multiHeaders: nil,
                isRedirect: false, cookieHeader: nil)

        case "browser":
            // TODO(browser): meta 含 url/title/html/headers/method/body/
            // jsInjection/awaitResult。awaitResult=true 需内嵌浏览器等用户
            // 完成登录后回传 HTML+cookie，模板无法提供，降级空结果；
            // awaitResult=false 仅展示页面，退化为系统浏览器打开
            // （注意：登录 cookie 不会同步回来）。
            let url = (meta["url"] as? String) ?? ""
            let awaitResult = (meta["awaitResult"] as? Bool) ?? false
            NSLog("[MoyueLegadoHost] browser prompt degraded (awaitResult=%@)",
                  awaitResult ? "true" : "false")
            onEvent?("uiPromptDegraded", metaJson)
            if !awaitResult {
                if let target = URL(string: url),
                   target.scheme == "http" || target.scheme == "https" {
                    DispatchQueue.main.async { UIApplication.shared.open(target) }
                }
                return nil
            }
            return LegadoPlatformResponse(
                url: url, body: "", bodyData: nil,
                statusCode: 0, headers: [:], multiHeaders: nil,
                isRedirect: false, cookieHeader: nil)

        default:
            NSLog("[MoyueLegadoHost] unknown ui prompt kind: %@", kind)
            return nil
        }
    }

    // MARK: 3. WebKit cookie 镜像
    //
    // op: sync / removeKey / clear / clearAll / clearSession。
    // WKHTTPCookieStore 的 API 是异步的；协议是同步返回，故在非主线程
    // 用信号量等完成（上限 2 秒），主线程调用则退化为异步执行。

    func webCookies(withOp op: String, payloadJson: String?) -> String? {
        switch op {
        case "sync":
            let dict = MoyueJSON.parseDict(payloadJson)
            guard let url = dict["url"] as? String,
                  let cookie = dict["cookie"] as? String else { return "ok" }
            let isPersistent = (dict["isPersistent"] as? Bool) ?? true
            syncCookies(urlString: url, cookieHeader: cookie, isPersistent: isPersistent)
            return "ok"

        case "removeKey":
            let dict = MoyueJSON.parseDict(payloadJson)
            guard let url = dict["url"] as? String,
                  let name = dict["name"] as? String else { return "ok" }
            deleteCookies(host: URL(string: url)?.host, name: name, sessionOnly: false)
            return "ok"

        case "clear":
            // payloadJson 可能是裸 URL 字符串，也可能是 {"url": ...}。
            let urlString = MoyueJSON.parseDict(payloadJson)["url"] as? String
                ?? payloadJson ?? ""
            deleteCookies(host: URL(string: urlString)?.host, name: nil, sessionOnly: false)
            return "ok"

        case "clearSession":
            deleteCookies(host: nil, name: nil, sessionOnly: true)
            return "ok"

        case "clearAll":
            runOnMainAndWait {
                let store = WKWebsiteDataStore.default()
                store.removeData(
                    ofTypes: [WKWebsiteDataTypeCookies],
                    modifiedSince: Date(timeIntervalSince1970: 0)) { }
            }
            return "ok"

        default:
            NSLog("[MoyueLegadoHost] unknown webCookies op: %@", op)
            return nil
        }
    }

    private func runOnMainAndWait(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            work()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2)
    }

    private func syncCookies(urlString: String, cookieHeader: String, isPersistent: Bool) {
        guard let host = URL(string: urlString)?.host, !host.isEmpty else { return }
        let attributeKeys: Set<String> = [
            "expires", "path", "domain", "max-age", "secure", "httponly", "samesite",
        ]
        var cookies: [HTTPCookie] = []
        for pair in cookieHeader.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !attributeKeys.contains(name.lowercased()) else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name, .value: value, .domain: host, .path: "/",
            ]
            if isPersistent {
                properties[.expires] = Date().addingTimeInterval(365 * 24 * 3600)
            }
            if let cookie = HTTPCookie(properties: properties) {
                cookies.append(cookie)
            }
        }
        guard !cookies.isEmpty else { return }
        runOnMainAndWait {
            let cookieStore = WKWebsiteDataStore.default().httpCookieStore
            for cookie in cookies {
                cookieStore.setCookie(cookie, completionHandler: nil)
            }
        }
    }

    private func deleteCookies(host: String?, name: String?, sessionOnly: Bool) {
        if Thread.isMainThread {
            deleteCookiesOnMain(host: host, name: name, sessionOnly: sessionOnly, done: nil)
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            self.deleteCookiesOnMain(host: host, name: name, sessionOnly: sessionOnly) {
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + 2)
    }

    private func deleteCookiesOnMain(
        host: String?, name: String?, sessionOnly: Bool, done: (() -> Void)?
    ) {
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore
        cookieStore.getAllCookies { cookies in
            let targets = cookies.filter { cookie in
                if sessionOnly && !cookie.isSessionOnly { return false }
                if let name, cookie.name != name { return false }
                if let host {
                    let domain = cookie.domain.hasPrefix(".")
                        ? String(cookie.domain.dropFirst()) : cookie.domain
                    if host != domain && !host.hasSuffix("." + domain) { return false }
                }
                return true
            }
            if targets.isEmpty {
                done?()
                return
            }
            var remaining = targets.count
            for cookie in targets {
                cookieStore.delete(cookie) {
                    remaining -= 1
                    if remaining == 0 { done?() }
                }
            }
        }
    }

    // MARK: 4. 平台查询

    func platformQuery(withOp op: String, payloadJson: String?) -> String? {
        switch op {
        case "store.op":
            return store.handleStoreOp(payloadJson: payloadJson)
        case "entity.get":
            return store.handleEntityGet(payloadJson: payloadJson)
        case "deviceInfo":
            return MoyueDeviceInfo.deviceInfoJson(dataDirectory: dataDirectory)
        case "uiAppearance":
            return MoyueDeviceInfo.runtimeConfigJson(dataDirectory: dataDirectory)
        case "icloudRoot":
            // 无 iCloud entitlement 时返回 nil，JVM 按不可用处理。
            return FileManager.default
                .url(forUbiquityContainerIdentifier: nil)?.path
        case "evalPac":
            return Self.evalPac(payloadJson: payloadJson)
        default:
            NSLog("[MoyueLegadoHost] unknown platformQuery op: %@", op)
            return nil
        }
    }

    /// PAC 最小实现：JavaScriptCore 执行脚本并调用 FindProxyForURL，
    /// 返回 JVM 期望的 JSON 数组 [{"type":"direct|http|socks","host":..,"port":..}]。
    /// 降级：dnsResolve/isInNet 等 PAC 辅助函数未提供，依赖它们的脚本会
    /// 抛错并返回 nil（JVM 回退直连/系统代理）。TODO: 补齐辅助函数。
    private static func evalPac(payloadJson: String?) -> String? {
        let dict = MoyueJSON.parseDict(payloadJson)
        guard let script = dict["script"] as? String,
              let url = dict["url"] as? String,
              let context = JSContext() else { return nil }
        var failed = false
        context.exceptionHandler = { _, _ in failed = true }
        context.evaluateScript(script)
        guard !failed,
              let fn = context.objectForKeyedSubscript("FindProxyForURL"),
              !fn.isUndefined else { return nil }
        let host = URL(string: url)?.host ?? ""
        guard let result = fn.call(withArguments: [url, host])?.toString(),
              !failed else { return nil }

        var proxies: [[String: Any]] = []
        for token in result.split(separator: ";") {
            let parts = token.trimmingCharacters(in: .whitespaces)
                .split(separator: " ").map(String.init)
            guard let verb = parts.first?.uppercased() else { continue }
            switch verb {
            case "DIRECT":
                proxies.append(["type": "direct", "host": "", "port": 0])
            case "PROXY", "HTTPS", "SOCKS", "SOCKS4", "SOCKS5":
                guard parts.count >= 2 else { continue }
                let hostPort = parts[1].split(separator: ":").map(String.init)
                guard hostPort.count == 2, let port = Int(hostPort[1]) else { continue }
                let type = verb.hasPrefix("SOCKS") ? "socks" : "http"
                proxies.append(["type": type, "host": hostPort[0], "port": port])
            default:
                continue
            }
        }
        guard !proxies.isEmpty else { return nil }
        return MoyueJSON.stringify(proxies)
    }

    // MARK: 5. 域事件（JVM -> Swift 单向）

    func onDomainEvent(withTopic topic: String, payloadJson: String?) {
        if topic == "cancelSubTask" {
            if let taskId = payloadJson?.trimmingCharacters(in: .whitespacesAndNewlines),
               !taskId.isEmpty {
                cancelWebViewLoad(taskId: taskId)
            }
            return
        }
        if topic == "log" {
            let message = (MoyueJSON.parseDict(payloadJson)["message"] as? String)
                ?? (payloadJson ?? "")
            NSLog("[LegadoEngine][JS] %@", message)
        }
        // 其余 topic（sourceDebug / bookSearch / explore / reader 等）
        // 转发给 Dart 的 EventChannel，由 Dart 决定是否消费。
        onEvent?(topic, payloadJson)
    }
}

// MARK: - 无头 WKWebView 加载器（主线程对象）

private final class HeadlessWebViewLoader: NSObject, WKNavigationDelegate {
    private let request: [String: Any]
    private let timeout: TimeInterval
    private var webView: WKWebView?
    private var completion: ((Result<LegadoPlatformResponse, Error>) -> Void)?
    private var finished = false
    private var statusCode = 0
    private var responseHeaders: [String: String] = [:]
    private var didRedirect = false
    private var timeoutWork: DispatchWorkItem?
    private let lock = NSLock()

    init(request: [String: Any], timeout: TimeInterval) {
        self.request = request
        self.timeout = timeout
        super.init()
    }

    func start(completion: @escaping (Result<LegadoPlatformResponse, Error>) -> Void) {
        self.completion = completion
        DispatchQueue.main.async { self.startOnMain() }
    }

    func cancel() {
        DispatchQueue.main.async {
            self.webView?.stopLoading()
            self.finish(.failure(NSError(
                domain: "org.example.pagelet.legado", code: -4,
                userInfo: [NSLocalizedDescriptionKey: "WebView 加载已取消"])))
        }
    }

    private func startOnMain() {
        let urlString = (request["url"] as? String) ?? ""
        let html = request["html"] as? String
        let headers = (request["headers"] as? [String: Any])?.reduce(
            into: [String: String]()) { acc, kv in
            acc[kv.key] = String(describing: kv.value)
        } ?? [:]

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.navigationDelegate = self
        if let ua = headers["User-Agent"] ?? headers["user-agent"] {
            webView.customUserAgent = ua
        }
        self.webView = webView
        // 挂到 key window 上（近乎不可见），避免离屏 WebView 的 JS 定时器被节流。
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            webView.alpha = 0.01
            webView.isUserInteractionEnabled = false
            window.addSubview(webView)
        }

        let work = DispatchWorkItem { [weak self] in self?.handleTimeout() }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)

        if let html, !html.isEmpty {
            webView.loadHTMLString(html, baseURL: URL(string: urlString))
        } else if let url = URL(string: urlString) {
            var urlRequest = URLRequest(url: url, timeoutInterval: timeout)
            for (key, value) in headers {
                urlRequest.setValue(value, forHTTPHeaderField: key)
            }
            webView.load(urlRequest)
        } else {
            finish(.failure(NSError(
                domain: "org.example.pagelet.legado", code: -5,
                userInfo: [NSLocalizedDescriptionKey: "WebView 请求缺少有效 URL"])))
        }
    }

    private func handleTimeout() {
        // 超时时尽量带回已渲染的 HTML，而不是直接失败。
        captureHTML { [weak self] html in
            guard let self else { return }
            if let html, !html.isEmpty {
                self.finishSuccess(html: html)
            } else {
                self.finish(.failure(NSError(
                    domain: "org.example.pagelet.legado", code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "WebView 加载超时"])))
            }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           let http = navigationResponse.response as? HTTPURLResponse {
            statusCode = http.statusCode
            responseHeaders = http.allHeaderFields.reduce(into: [String: String]()) { acc, kv in
                acc[String(describing: kv.key)] = String(describing: kv.value)
            }
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!
    ) {
        didRedirect = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let delayMs = (request["delayMs"] as? NSNumber)?.doubleValue ?? 0
        let webJs = request["webJs"] as? String
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delayMs, 0) / 1000.0) {
            if let webJs, !webJs.isEmpty {
                // 降级：仅执行脚本本身，java.* 桥接对象未注入（TODO）。
                webView.evaluateJavaScript(webJs) { _, _ in
                    self.pollForSourceRegex(deadline: Date().addingTimeInterval(self.timeout))
                }
            } else {
                self.pollForSourceRegex(deadline: Date().addingTimeInterval(self.timeout))
            }
        }
    }

    func webView(
        _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error
    ) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        finish(.failure(error))
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        finish(.failure(error))
    }

    // MARK: HTML 捕获

    private func pollForSourceRegex(deadline: Date) {
        let pattern = (request["sourceRegex"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        captureHTML { [weak self] html in
            guard let self else { return }
            let body = html ?? ""
            if let pattern, !pattern.isEmpty,
               body.range(of: pattern, options: .regularExpression) == nil,
               Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.pollForSourceRegex(deadline: deadline)
                }
                return
            }
            self.finishSuccess(html: body)
        }
    }

    private func captureHTML(_ done: @escaping (String?) -> Void) {
        guard let webView else {
            done(nil)
            return
        }
        webView.evaluateJavaScript("document.documentElement.outerHTML") { value, _ in
            done(value as? String)
        }
    }

    private func finishSuccess(html: String) {
        let finalUrl = webView?.url?.absoluteString ?? ((request["url"] as? String) ?? "")
        let host = webView?.url?.host
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            let pairs = cookies.filter { cookie in
                guard let host else { return false }
                let domain = cookie.domain.hasPrefix(".")
                    ? String(cookie.domain.dropFirst()) : cookie.domain
                return host == domain || host.hasSuffix("." + domain)
            }.map { "\($0.name)=\($0.value)" }
            let response = LegadoPlatformResponse(
                url: finalUrl,
                body: html,
                bodyData: nil,
                statusCode: self.statusCode > 0 ? self.statusCode : 200,
                headers: self.responseHeaders,
                multiHeaders: nil,
                isRedirect: self.didRedirect,
                cookieHeader: pairs.isEmpty ? nil : pairs.joined(separator: "; "))
            self.finish(.success(response))
        }
    }

    private func finish(_ result: Result<LegadoPlatformResponse, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        timeoutWork?.cancel()
        DispatchQueue.main.async {
            self.webView?.stopLoading()
            self.webView?.removeFromSuperview()
            self.webView?.navigationDelegate = nil
            self.webView = nil
        }
        completion?(result)
        completion = nil
    }
}

// MARK: - 最小 Toast（原创实现，不依赖第三方 UI 库）

private enum MoyueToast {
    static func show(_ message: String, isLong: Bool) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else { return }
        let label = UILabel()
        label.text = message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 14)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        label.layer.cornerRadius = 8
        label.clipsToBounds = true
        let maxWidth = window.bounds.width - 64
        let size = label.sizeThatFits(
            CGSize(width: maxWidth - 24, height: .greatestFiniteMagnitude))
        label.frame = CGRect(
            x: (window.bounds.width - size.width - 24) / 2,
            y: window.bounds.height - size.height - 120,
            width: size.width + 24,
            height: size.height + 16)
        window.addSubview(label)
        UIView.animate(
            withDuration: 0.3, delay: isLong ? 3.5 : 2.0, options: [.curveEaseOut],
            animations: { label.alpha = 0 },
            completion: { _ in label.removeFromSuperview() })
    }
}

#else

// 未放入 LegadoCoreEngine.xcframework 时的占位宿主：工程仍可编译，
// 插件 isAvailable 返回 false，Dart 侧走无引擎降级路径。
final class MoyueLegadoHost: NSObject {
    static let isEngineLinked = false

    let dataDirectory: URL
    let store: MoyueHostStore
    var onEvent: ((String, String?) -> Void)?

    init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
        let hostDir = dataDirectory.deletingLastPathComponent()
            .appendingPathComponent("MoyueLegadoHost", isDirectory: true)
        self.store = MoyueHostStore(directory: hostDir)
        super.init()
    }

    func cancelWebViewLoad(taskId: String) {}
}

#endif
