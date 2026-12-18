import Foundation
import UIKit
import WebKit

/// 宿主网络会话层（zip 未包含）：带字节上限与重定向策略的 data task、
/// 接受源站证书的 URLSession、WebView cookie 镜像、WebView UA、阅读主题色。

protocol SourceRequestTask: AnyObject {
    func resume()
    func cancel()
}

extension URLSessionDataTask: SourceRequestTask {}

private var followedRedirectsKey: UInt8 = 0

extension URLResponse {
    /// 本响应之前跟随过的重定向响应（BoundedResponseLoader 记录）。
    var followedRedirects: [HTTPURLResponse] {
        get {
            objc_getAssociatedObject(self, &followedRedirectsKey)
                as? [HTTPURLResponse] ?? []
        }
        set {
            objc_setAssociatedObject(self, &followedRedirectsKey, newValue,
                                     .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }
}

/// 逐块读取、超限即失败的响应加载器；同时记录重定向链。
enum BoundedResponseLoader {
    private final class Loader: NSObject, URLSessionDataDelegate,
                                SourceRequestTask, @unchecked Sendable {
        let limit: Int
        let redirect: (@Sendable (URL) -> Bool)?
        let transport: String
        let completion: @Sendable (Data?, URLResponse?, (any Error)?) -> Void
        var task: URLSessionDataTask?
        var data = Data()
        var response: URLResponse?
        var redirects: [HTTPURLResponse] = []
        var finished = false
        let lock = NSLock()

        init(limit: Int, redirect: (@Sendable (URL) -> Bool)?, transport: String,
             completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) {
            self.limit = limit
            self.redirect = redirect
            self.transport = transport
            self.completion = completion
        }

        func resume() { task?.resume() }
        func cancel() { task?.cancel() }

        // 每任务独立 session 只挂了本 loader，若不在此应答服务器信任挑战，
        // 自签/过期证书的源站会直接 TLS 失败（sourceSites 的 delegate 被绕过）。
        func urlSession(_ session: URLSession,
                        didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let (disposition, credential) = ServerTrustPolicy.answer(challenge)
            completionHandler(disposition, credential)
        }

        private func finish(_ data: Data?, _ response: URLResponse?,
                            _ error: (any Error)?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            lock.unlock()
            if let response, !redirects.isEmpty {
                response.followedRedirects = redirects
            }
            completion(data, response, error)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            self.response = response
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive chunk: Data) {
            data.append(chunk)
            if data.count > limit {
                WebFetcher.logOversized(
                    url: dataTask.originalRequest?.url?.absoluteString ?? "",
                    bytes: data.count, limit: limit, transport: transport)
                dataTask.cancel()
                finish(nil, response, FetchError.emptyContent)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            if let redirect, let url = request.url, !redirect(url) {
                completionHandler(nil)
                return
            }
            redirects.append(response)
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: (any Error)?) {
            if let error {
                finish(nil, response, error)
            } else {
                finish(data, response, nil)
            }
        }
    }

    /// TLS 握手类失败（请求根本没发出去，重试安全）：源站 TLS 版本旧、
    /// 证书自签/过期、握手被重置都落在这里。重试顺序：原样再试一次
    /// （握手重置多为瞬时）→ https 降 http（老源站 TLS 已坏但 http 还通）。
    static func isTLSFailure(_ error: (any Error)?) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    static func httpDowngraded(_ request: URLRequest) -> URLRequest? {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = "http"
        // https 显式 443 端口降 http 后必然连不上，去掉让 http 走默认 80。
        if components.port == 443 { components.port = nil }
        guard let httpURL = components.url else { return nil }
        var downgraded = request
        downgraded.url = httpURL
        return downgraded
    }

    private final class RetryingTask: SourceRequestTask, @unchecked Sendable {
        private let lock = NSLock()
        private var current: (any SourceRequestTask)?
        private var cancelled = false
        private var attempt = 0
        let request: URLRequest
        let session: URLSession
        let limit: Int
        let redirect: (@Sendable (URL) -> Bool)?
        let transport: String
        let completion: @Sendable (Data?, URLResponse?, (any Error)?) -> Void

        init(request: URLRequest, session: URLSession, limit: Int,
             redirect: (@Sendable (URL) -> Bool)?, transport: String,
             completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) {
            self.request = request
            self.session = session
            self.limit = limit
            self.redirect = redirect
            self.transport = transport
            self.completion = completion
        }

        func resume() { start(request, legacyTLS: false) }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = current
            lock.unlock()
            task?.cancel()
        }

        private func start(_ request: URLRequest, legacyTLS: Bool) {
            let loader = Loader(limit: limit, redirect: redirect,
                                transport: transport) { [weak self] data, response, error in
                guard let self else { return }
                if BoundedResponseLoader.isTLSFailure(error) {
                    self.lock.lock()
                    let wasCancelled = self.cancelled
                    self.attempt += 1
                    let attempt = self.attempt
                    self.lock.unlock()
                    // TLS 1.0 下限只在正常握手已失败后才放宽：全局强制
                    // TLSv10 会让现代源站/CDN 拒绝降级 ClientHello，
                    // 发现页整页无书（build21 回归，build20 正常）。
                    if !wasCancelled, attempt == 1 {
                        self.start(self.request, legacyTLS: true)
                        return
                    }
                    if !wasCancelled, attempt == 2,
                       let downgraded = BoundedResponseLoader.httpDowngraded(self.request) {
                        self.start(downgraded, legacyTLS: false)
                        return
                    }
                }
                self.completion(data, response, error)
            }
            // 每个任务独立 session 以挂 delegate；配置沿用传入 session。
            // 正常请求保持系统默认 TLS 下限（1.2），只有 legacyTLS
            // 重试才放宽到 1.0 兼容老源站。
            let configuration = session.configuration
            if legacyTLS {
                configuration.tlsMinimumSupportedProtocolVersion = .TLSv10
            }
            let taskSession = URLSession(
                configuration: configuration, delegate: loader,
                delegateQueue: nil)
            loader.task = taskSession.dataTask(with: request)
            lock.lock()
            current = loader
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled {
                loader.cancel()
            } else {
                loader.resume()
            }
        }
    }

    static func dataTask(
        with request: URLRequest, session: URLSession,
        limit: Int = WebFetcher.responseByteLimit,
        redirect: (@Sendable (URL) -> Bool)? = nil, transport: String,
        completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void
    ) -> any SourceRequestTask {
        RetryingTask(request: request, session: session, limit: limit,
                     redirect: redirect, transport: transport,
                     completion: completionHandler)
    }

    static func load(
        _ request: URLRequest, session: URLSession, transport: String
    ) async throws -> (Data, URLResponse) {
        // 取消必须传到网络任务：否则切页取消后请求还挂满 60 秒，
        // isLoadingDiscover 不释放、回发现页也不重拉，整页空白。
        final class TaskBox: @unchecked Sendable {
            var task: (any SourceRequestTask)?
        }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let task = dataTask(with: request, session: session,
                                    transport: transport) { data, response, error in
                    if let error {
                        cont.resume(throwing: error)
                    } else if let data, let response {
                        cont.resume(returning: (data, response))
                    } else {
                        cont.resume(throwing: FetchError.emptyContent)
                    }
                }
                box.task = task
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            box.task?.cancel()
        }
    }
}

private final class SourceSitesDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = ServerTrustPolicy.answer(challenge)
        completionHandler(disposition, credential)
    }
}

private let sourceSitesDelegate = SourceSitesDelegate()

extension URLSession {
    /// 默认书源站点会话。
    static let sourceSites: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = WebFetcher.sourceRequestTimeout
        return sourceSites(config)
    }()

    /// 书源站点会话：接受源站证书（同 Legado），共享 cookie 存储。
    static func sourceSites(_ configuration: URLSessionConfiguration) -> URLSession {
        configuration.httpCookieStorage = .shared
        configuration.httpShouldSetCookies = true
        // 不全局放宽 TLS 下限：强制 TLSv10 会被现代源站/CDN 拒绝，
        // 正常源整页加载不出。老源站走失败后的 legacy 重试。
        return URLSession(configuration: configuration,
                          delegate: sourceSitesDelegate, delegateQueue: nil)
    }

    /// 登录等路径用的源站请求（接受源站证书）。TLS 握手失败自动重试：
    /// 放宽 TLS 下限一次 → https 降 http，与 BoundedResponseLoader 同策略。
    func sourceData(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await data(for: request)
        } catch {
            guard BoundedResponseLoader.isTLSFailure(error),
                  !Task.isCancelled else { throw error }
        }
        do {
            let legacyConfig = configuration
            legacyConfig.tlsMinimumSupportedProtocolVersion = .TLSv10
            let legacy = URLSession(configuration: legacyConfig,
                                    delegate: sourceSitesDelegate,
                                    delegateQueue: nil)
            defer { legacy.finishTasksAndInvalidate() }
            return try await legacy.data(for: request)
        } catch {
            guard BoundedResponseLoader.isTLSFailure(error),
                  !Task.isCancelled,
                  let downgraded = BoundedResponseLoader.httpDowngraded(request)
            else { throw error }
            return try await data(for: downgraded)
        }
    }
}

/// java.setWebCookie：把 cookie 写进 WebView 的 cookie 存储。
enum WebViewCookieMirror {
    static func setBrowserCookies(url: String, cookie: String) {
        guard let url = URL(string: url), let host = url.host else { return }
        let pairs = cookie.split(separator: ";").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        Task { @MainActor in
            let store = WKWebsiteDataStore.default().httpCookieStore
            for pair in pairs {
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let name = String(pair[..<eq])
                let value = String(pair[pair.index(after: eq)...])
                guard !name.isEmpty,
                      let httpCookie = HTTPCookie(properties: [
                          .domain: host, .path: "/", .name: name, .value: value,
                      ]) else { continue }
                await store.setCookie(httpCookie)
            }
        }
    }
}

/// WebView 呈现的手机浏览器身份（java.getWebViewUA）。
enum SourceWebIdentity {
    static var phoneUserAgent: String {
        let version = UIDevice.current.systemVersion.replacingOccurrences(
            of: ".", with: "_")
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(version) like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
            + "Mobile/15E148 Safari/604.1"
    }
}

/// 阅读主题色（java.getReadBookConfig 用）：浮页奶油纸面 + 夜间深色。
struct ReaderTheme {
    var background: UIColor
    var text: UIColor

    static var lastLightTheme: ReaderTheme {
        ReaderTheme(
            background: UIColor(red: 0.980, green: 0.965, blue: 0.933, alpha: 1),
            text: UIColor(red: 0.110, green: 0.102, blue: 0.086, alpha: 1))
    }

    static var night: ReaderTheme {
        ReaderTheme(
            background: UIColor(red: 0.071, green: 0.071, blue: 0.078, alpha: 1),
            text: UIColor(red: 0.788, green: 0.780, blue: 0.761, alpha: 1))
    }

    var uiBackgroundColor: UIColor { background }

    func uiTextColor(textColorOverrides: [String: String]) -> UIColor { text }
}
