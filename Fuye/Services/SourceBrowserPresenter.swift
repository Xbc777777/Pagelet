import SwiftUI
import UIKit
import WebKit

/// 书源浏览器等待确认流程：`java.startBrowserAwait` / `startBrowser`
/// 的全局呈现器（此前从未安装，登录/设置中心一调用就
/// "dismissed without confirmation"）。
/// 页面以 sheet 弹出：点「完成」同步 cookie 并把页面 HTML 交回
/// 阻塞中的书源 JS；点「取消」/下滑关闭才算未确认（nil）。
enum SourceBrowserPresenter {
    static func install() {
        LegadoJSBridge.sharedBrowserPresenter = { request, completion in
            Task { @MainActor in
                SourceBrowserQueue.shared.enqueue(request, completion: completion)
            }
        }
    }
}

@MainActor
private final class SourceBrowserQueue {
    static let shared = SourceBrowserQueue()
    private var pending: [(SourceBrowserRequest, @Sendable (String?) -> Void)] = []
    private var presenting = false

    func enqueue(_ request: SourceBrowserRequest,
                 completion: @escaping @Sendable (String?) -> Void) {
        pending.append((request, completion))
        presentNext()
    }

    private func presentNext() {
        guard !presenting, !pending.isEmpty else { return }
        guard let top = Self.topViewController() else {
            // 界面还没起来：稍后再试，不直接判未确认。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                self.presentNext()
            }
            return
        }
        presenting = true
        let (request, completion) = pending.removeFirst()
        var finished = false
        let finish: (String?) -> Void = { [weak self] value in
            guard !finished else { return }
            finished = true
            completion(value)
            self?.presenting = false
            self?.presentNext()
        }
        let view = SourceBrowserSheet(request: request) { value in
            finish(value)
        }
        let host = UIHostingController(rootView: view)
        host.modalPresentationStyle = .pageSheet
        host.presentationController?.delegate = DismissDelegate {
            finish(nil)
        }
        // 保留 delegate（presentationController 只弱引用）。
        objc_setAssociatedObject(host, "fuye.dismissDelegate",
                                 host.presentationController?.delegate,
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        request.withdrawal?.onWithdraw { [weak host] in
            host?.dismiss(animated: true)
            finish(nil)
        }
        top.present(host, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private final class DismissDelegate: NSObject, UIAdaptivePresentationControllerDelegate {
        private let onDismiss: () -> Void
        init(onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }
        func presentationControllerDidDismiss(
            _ presentationController: UIPresentationController) {
            onDismiss()
        }
    }
}

/// 书源页面 sheet：WKWebView + 完成/取消。完成时回写 cookie 并
/// 返回当前页 HTML（startBrowserAwait 的确认语义）。
private struct SourceBrowserSheet: View {
    var request: SourceBrowserRequest
    var onFinish: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var webView: WKWebView?
    @State private var finishing = false

    var body: some View {
        NavigationStack {
            SourceBrowserPage(request: request) { webView = $0 }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(request.title.isEmpty ? "书源页面" : request.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") {
                            onFinish(nil)
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { confirm() }
                            .fontWeight(.semibold)
                            .disabled(finishing)
                    }
                }
        }
        .interactiveDismissDisabled(finishing)
    }

    private func confirm() {
        guard !finishing else { return }
        finishing = true
        Task { @MainActor in
            // cookie 回写：WK jar → HTTPCookieStorage + 书源 CookieStore，
            // 后续 java.ajax/搜索/正文带上登录态。
            let cookies = await WKWebsiteDataStore.default()
                .httpCookieStore.allCookies()
            for cookie in cookies {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
            var byDomain: [String: [String]] = [:]
            for cookie in cookies {
                byDomain[cookie.domain, default: []]
                    .append("\(cookie.name)=\(cookie.value)")
            }
            CookieStore.shared.set(byDomain.map { domain, pairs in
                (url: "https://\(domain.hasPrefix(".") ? String(domain.dropFirst()) : domain)/",
                 cookie: pairs.joined(separator: "; "))
            })
            var html = ""
            if let webView,
               let result = try? await webView.evaluateJavaScript(
                   "document.documentElement ? document.documentElement.outerHTML : ''"),
               let text = result as? String {
                html = text
            }
            onFinish(html)
            dismiss()
        }
    }
}

private struct SourceBrowserPage: UIViewRepresentable {
    var request: SourceBrowserRequest
    var onWebView: (WKWebView) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero)
        webView.allowsBackForwardNavigationGestures = true
        // 已有 cookie 先灌入，免得每次重新登录。
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in HTTPCookieStorage.shared.cookies ?? [] {
            store.setCookie(cookie)
        }
        if let html = request.html, !html.isEmpty {
            webView.loadHTMLString(html, baseURL: URL(string: request.url))
        } else if let urlRequest = request.urlRequest {
            webView.load(urlRequest)
        } else if request.url.hasPrefix("data:"),
                  let url = URL(string: request.url) {
            webView.load(URLRequest(url: url))
        } else if let url = URL(string: request.url) {
            webView.load(URLRequest(url: url))
        }
        DispatchQueue.main.async { onWebView(webView) }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
