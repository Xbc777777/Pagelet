import Foundation
import WebKit

/// 套件依赖的宿主网络层（zip 未包含），浮页侧真实实现：
/// WebFetcher = URLSession 抓取 + 编码解码（GBK/Big5 等中文站常见编码），
/// WebViewFetcher = WKWebView 渲染抓取，请求头按 OkHttp 习惯补齐。

enum HTMLResponseDecoder {
    static func encoding(forIANA name: String?) -> String.Encoding? {
        guard let name = name?.trimmingCharacters(in: .whitespaces).lowercased(),
              !name.isEmpty else { return nil }
        switch name {
        case "utf-8", "utf8": return .utf8
        case "gbk", "gb2312", "gb-2312", "gb_2312-80", "x-gbk", "gb18030":
            return String.Encoding(rawValue:
                CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        case "big5", "big5-hkscs", "cn-big5":
            return String.Encoding(rawValue:
                CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.big5.rawValue)))
        case "shift_jis", "shift-jis", "sjis":
            return .shiftJIS
        case "euc-jp": return .japaneseEUC
        case "iso-2022-jp": return .iso2022JP
        case "euc-kr": return String.Encoding(rawValue:
            CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))
        case "windows-1252", "iso-8859-1", "latin1": return .windowsCP1252
        case "utf-16", "utf-16le": return .utf16LittleEndian
        case "utf-16be": return .utf16BigEndian
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard cf != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        }
    }

    static func charsetInHeader(_ contentType: String?) -> String? {
        guard let contentType else { return nil }
        for part in contentType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("charset=") {
                return String(trimmed.dropFirst("charset=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
        }
        return nil
    }

    /// 解码响应体：声明 charset > Content-Type > meta charset > UTF-8/GB18030 兜底。
    static func decode(data: Data, response: URLResponse?,
                       declaredCharset: String?) -> String? {
        if let encoding = encoding(forIANA: declaredCharset),
           let text = String(data: data, encoding: encoding) {
            return text
        }
        if let http = response as? HTTPURLResponse,
           let contentType = http.value(forHTTPHeaderField: "Content-Type"),
           let encoding = encoding(forIANA: charsetInHeader(contentType)),
           let text = String(data: data, encoding: encoding) {
            return text
        }
        // meta charset 只看前 4KB（ASCII 安全区）。
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        if let range = head.range(of: #"charset\s*=\s*["']?([\w-]+)"#,
                                  options: .regularExpression) {
            let match = String(head[range])
            if let eq = match.firstIndex(of: "=") {
                let name = String(match[match.index(after: eq)...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if let encoding = encoding(forIANA: name),
                   let text = String(data: data, encoding: encoding) {
                    return text
                }
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let encoding = encoding(forIANA: "gb18030"),
           let text = String(data: data, encoding: encoding) { return text }
        return String(decoding: data, as: UTF8.self)
    }
}

enum LegadoOutgoingHeaders {
    enum Client {
        case okHttp, jsoup
    }

    private static let jsoupMarker = "X-Fuye-Client"

    static func markingJsoup(_ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue("jsoup", forHTTPHeaderField: jsoupMarker)
        return request
    }

    static func client(of request: URLRequest) -> Client {
        request.value(forHTTPHeaderField: jsoupMarker) == "jsoup" ? .jsoup : .okHttp
    }

    /// 按客户端习惯补齐请求头：缺 User-Agent 时补 Legado 默认桌面 UA，
    /// 不覆盖书源自己声明的任何头。
    static func prepared(_ request: URLRequest, as client: Client) -> URLRequest {
        var request = request
        request.setValue(nil, forHTTPHeaderField: jsoupMarker)
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(AppConfig.userAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        }
        return request
    }
}

final class WebFetcher: @unchecked Sendable {
    static let shared = WebFetcher()
    static let sourceRequestTimeout: TimeInterval = 60
    static let responseByteLimit = 16 * 1024 * 1024
    static let binaryResponseByteLimit = 32 * 1024 * 1024

    enum Client {
        case okHttp
    }

    struct DecodedPage {
        var html: String
        var finalURL: URL
        var statusCode: Int
    }

    struct RawPage {
        var request: URLRequest
        var data: Data
        var response: URLResponse?
        var statusCode: Int
    }

    static func logOversized(url: String, bytes: Int, limit: Int, transport: String) {
        AppLogger.network("response over byte limit", context: [
            "url": String(url.prefix(120)), "bytes": bytes,
            "limit": limit, "transport": transport,
        ], level: .warning)
    }

    private func buildRequest(
        url: URL, method: String, body: String?,
        headers: [String: String], charset: String?
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Self.sourceRequestTimeout
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body, method.uppercased() != "GET" {
            let encoding = HTMLResponseDecoder.encoding(forIANA: charset) ?? .utf8
            request.httpBody = body.data(using: encoding)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue(
                    "application/x-www-form-urlencoded; charset=\(charset ?? "UTF-8")",
                    forHTTPHeaderField: "Content-Type")
            }
        }
        return LegadoOutgoingHeaders.prepared(request, as: .okHttp)
    }

    func fetchPage(
        url: URL, method: String, body: String?,
        headers: [String: String], baseURL: String,
        bodyCharset: String? = nil, client: Client = .okHttp,
        cookieJar: Bool = false
    ) async throws -> RawPage {
        let request = buildRequest(
            url: url, method: method, body: body, headers: headers,
            charset: bodyCharset)
        let (data, response) = try await URLSession.sourceSites.sourceData(for: request)
        if data.count > Self.responseByteLimit {
            Self.logOversized(url: url.absoluteString, bytes: data.count,
                              limit: Self.responseByteLimit, transport: "http")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        WebCrawlerDebugger.logResponse(
            url: url.absoluteString, statusCode: status,
            htmlBody: HTMLResponseDecoder.decode(
                data: data, response: response, declaredCharset: bodyCharset) ?? "")
        return RawPage(request: request, data: data, response: response,
                       statusCode: status)
    }

    func fetchDecodedPage(
        url: URL, method: String, body: String?,
        headers: [String: String], baseURL: String,
        charset: String? = nil, throwsOnErrorStatus: Bool = true,
        client: Client = .okHttp, cookieJar: Bool = false
    ) async throws -> DecodedPage {
        let page = try await fetchPage(
            url: url, method: method, body: body, headers: headers,
            baseURL: baseURL, bodyCharset: charset, client: client,
            cookieJar: cookieJar)
        if throwsOnErrorStatus, !(200...299).contains(page.statusCode),
           page.statusCode != 0 {
            throw FetchError.httpError(page.statusCode)
        }
        guard let html = HTMLResponseDecoder.decode(
            data: page.data, response: page.response, declaredCharset: charset)
        else { throw FetchError.encodingError }
        return DecodedPage(
            html: html,
            finalURL: page.response?.url ?? url,
            statusCode: page.statusCode)
    }

    func fetchHTML(
        url: URL, method: String, body: String?,
        headers: [String: String], baseURL: String,
        charset: String? = nil, client: Client = .okHttp,
        cookieJar: Bool = false
    ) async throws -> String {
        try await fetchDecodedPage(
            url: url, method: method, body: body, headers: headers,
            baseURL: baseURL, charset: charset, throwsOnErrorStatus: true,
            client: client, cookieJar: cookieJar).html
    }
}

/// WKWebView 渲染抓取（宿主实现）：加载页面、等待、取 outerHTML。
@MainActor
final class WebViewFetcher: NSObject, WKNavigationDelegate {
    static let shared = WebViewFetcher()

    private var webView: WKWebView?
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?

    private func load(url: URL, headers: [String: String],
                      timeout: TimeInterval) async throws -> WKWebView {
        // 单例单槽：并发第二路直接失败，不覆盖先到者的 continuation
        // （覆盖会让先到任务永久挂起、WebView 泄漏、重试越叠越多）。
        guard continuation == nil else { throw FetchError.emptyContent }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                             configuration: config)
        view.navigationDelegate = self
        view.customUserAgent = headers["User-Agent"] ?? AppConfig.userAgent
        webView = view
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        for (key, value) in headers where key != "User-Agent" {
            request.setValue(value, forHTTPHeaderField: key)
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            continuation = cont
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finishLoad(.failure(FetchError.emptyContent))
            }
            view.load(request)
        }
        return view
    }

    private func finishLoad(_ result: Result<Void, Error>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let cont = continuation
        continuation = nil
        switch result {
        case .success: cont?.resume()
        case .failure(let error): cont?.resume(throwing: error)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        finishLoad(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                 withError error: Error) {
        guard webView === self.webView else { return }
        finishLoad(.failure(error))
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        guard webView === self.webView else { return }
        finishLoad(.failure(error))
    }

    /// evaluate 带 15 秒期限：webJs 死循环不永久挂住。
    private func evaluate(_ view: WKWebView, _ js: String) async throws -> Any? {
        try await withThrowingTaskGroup(of: Any?.self) { group in
            group.addTask { @MainActor in try await view.evaluateJavaScript(js) }
            group.addTask {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                await MainActor.run { view.stopLoading() }
                throw FetchError.emptyContent
            }
            let result = try await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    func fetchHTML(url: URL, headers: [String: String],
                   timeout: TimeInterval, jsWait: TimeInterval) async throws -> String {
        let view = try await load(url: url, headers: headers, timeout: timeout)
        if jsWait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(min(jsWait, 10) * 1_000_000_000))
        }
        let html = try await evaluate(view, "document.documentElement.outerHTML") as? String ?? ""
        if html.isEmpty { throw FetchError.emptyContent }
        return html
    }

    func fetchHTMLWithCustomJS(
        url: URL, headers: [String: String], jsAfterLoad: String,
        timeout: TimeInterval, jsWait: TimeInterval
    ) async throws -> String {
        let view = try await load(url: url, headers: headers, timeout: timeout)
        _ = try? await evaluate(view, jsAfterLoad)
        if jsWait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(min(jsWait, 10) * 1_000_000_000))
        }
        let html = try await evaluate(view, "document.documentElement.outerHTML") as? String ?? ""
        if html.isEmpty { throw FetchError.emptyContent }
        return html
    }

    func fetchWebContentViaJS(
        url: URL, headers: [String: String],
        timeout: TimeInterval, jsWait: TimeInterval
    ) async throws -> String {
        let view = try await load(url: url, headers: headers, timeout: timeout)
        if jsWait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(min(jsWait, 10) * 1_000_000_000))
        }
        let text = try await evaluate(view, "document.body ? document.body.innerText : ''") as? String ?? ""
        return text
    }
}

/// 与 Legado 一致：书源站点接受其服务器证书（大量自签/过期证书的源站靠这个）。
enum ServerTrustPolicy {
    static func answer(
        _ challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}

extension WebFetcher {
    static func logOversized(url: URL, bytes: Int, limit: Int, transport: String) {
        logOversized(url: url.absoluteString, bytes: bytes, limit: limit,
                     transport: transport)
    }
}

/// 后台 WebView 资源拦截：不加载网络图片/字体（同 Legado BackstageWebView）。
enum SourcePageResourceBlocking {
    private static var cached: WKContentRuleList?
    private static var compiled = false

    @MainActor
    static func ruleList() async -> WKContentRuleList? {
        if compiled { return cached }
        compiled = true
        let rules = """
        [{"trigger":{"url-filter":".*","resource-type":["image","font"]},
          "action":{"type":"block"}}]
        """
        cached = try? await WKContentRuleListStore.default()
            .compileContentRuleList(forIdentifier: "fuye.sourcePageBlocking",
                                    encodedContentRuleList: rules)
        return cached
    }
}

/// 等页面自身请求排空再读 HTML：注入计数器跟踪 fetch/XHR 在途数。
enum PageRequestDrain {
    private static let script = """
    (function(){if(window.__fuyePending!==undefined)return;window.__fuyePending=0;
    var of=window.fetch;if(of){window.fetch=function(){window.__fuyePending++;
    return of.apply(this,arguments).then(function(r){window.__fuyePending--;return r;},
    function(e){window.__fuyePending--;throw e;});};}
    var oo=XMLHttpRequest.prototype.open,os=XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send=function(){window.__fuyePending++;var x=this;
    x.addEventListener('loadend',function(){window.__fuyePending--;});
    return os.apply(this,arguments);};})();
    """

    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script, injectionTime: .atDocumentStart,
            forMainFrameOnly: false))
    }

    @MainActor
    static func wait(in webView: WKWebView) async {
        // 至多等约 3 秒，请求排空即返回。
        for _ in 0..<30 {
            let pending = (try? await webView.evaluateJavaScript(
                "window.__fuyePending || 0")) as? Int ?? 0
            if pending <= 0 { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
