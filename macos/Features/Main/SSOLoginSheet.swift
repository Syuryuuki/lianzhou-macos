import SwiftUI
import WebKit

enum SSONavigationDecision: Equatable {
    case allow
    case cancel
    case confirm(URL)
}

enum SSONavigationPolicy {
    static func decision(
        for url: URL,
        mainFrame: Bool,
        navigationType: WKNavigationType,
        method: String?,
        request: SSOLoginRequest
    ) -> SSONavigationDecision {
        guard url.scheme?.lowercased() == "https" else { return .cancel }
        guard request.isCallbackEndpoint(url) else { return .allow }

        // URLRequest treats a missing method as GET.
        let isGET = method.map { $0.caseInsensitiveCompare("GET") == .orderedSame } ?? true
        guard mainFrame,
              navigationType == .other,
              isGET,
              request.callbackValue(url) != nil else {
            return .cancel
        }
        return .confirm(url)
    }
}

@MainActor
struct SSOLoginSheet: View {
    let request: SSOLoginRequest
    let onSubmit: (URL) -> Bool
    let onCancel: () -> Void

    @State private var candidate: URL?
    @State private var errorMessage: String?
    @State private var webViewID = UUID()
    @State private var isLoading = true
    @State private var didSubmit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if candidate != nil {
                confirmation
            } else {
                if let errorMessage {
                    errorNotice(errorMessage)
                }
                webView
            }
            footer
        }
        .padding(20)
        .frame(width: 760, height: 640)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundStyle(Color(nsColor: .systemBlue))
            Text("网页登录").font(.headline)
            if isLoading && candidate == nil {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Text("登录数据只用于本次连接")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var webView: some View {
        SSOLoginWebView(
            startURL: request.startURL,
            request: request,
            onCandidate: handleCandidate,
            onLoadFinished: handleLoadFinished,
            onFailure: handleFailure
        )
        .id(webViewID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private var confirmation: some View {
        VStack(spacing: 10) {
            Label("网页登录结果待验证", systemImage: "lock.shield")
                .font(.title3.weight(.semibold))
            let port = request.callbackPort == 443 ? "" : ":\(request.callbackPort)"
            Text("提交后，VPN 核心会向 \(request.callbackHost)\(port) 验证登录结果。")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func errorNotice(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text(message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("重试", action: reload)
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            Button("取消", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
            if candidate != nil {
                Button("重新打开登录页", action: reload)
                    .disabled(didSubmit)
                Button("提交登录结果", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(didSubmit)
                    // 保留用户主动确认，回车不默认提交。
            }
        }
    }

    private func handleCandidate(_ url: URL) {
        if candidate != nil || didSubmit { return }
        candidate = url
        errorMessage = nil
        isLoading = false
    }

    private func handleLoadFinished() {
        isLoading = false
    }

    private func handleFailure(_ message: String) {
        if candidate != nil || didSubmit { return }
        isLoading = false
        errorMessage = message
    }

    private func reload() {
        guard !didSubmit else { return }
        candidate = nil
        errorMessage = nil
        isLoading = true
        webViewID = UUID()
    }

    private func submit() {
        guard !didSubmit, let candidate else { return }
        didSubmit = onSubmit(candidate)
        if !didSubmit {
            self.candidate = nil
            handleFailure("无法提交网页登录结果，请重试。")
        }
    }
}

@MainActor
private struct SSOLoginWebView: NSViewRepresentable {
    let startURL: URL
    let request: SSOLoginRequest
    let onCandidate: (URL) -> Void
    let onLoadFinished: () -> Void
    let onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.load(URLRequest(url: startURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: SSOLoginWebView
        private var didConfirm = false

        init(parent: SSOLoginWebView) { self.parent = parent }

        // 不拦截证书挑战，交给 WebKit 默认 HTTPS 校验。

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @MainActor @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url,
                  let targetFrame = navigationAction.targetFrame else {
                decisionHandler(.cancel)
                if navigationAction.navigationType == .linkActivated {
                    parent.onFailure("登录页链接尝试打开新窗口。请在当前页面重试。")
                }
                return
            }

            let decision = SSONavigationPolicy.decision(
                for: url, mainFrame: targetFrame.isMainFrame,
                navigationType: navigationAction.navigationType,
                method: navigationAction.request.httpMethod, request: parent.request
            )

            switch decision {
            case .allow:
                decisionHandler(.allow)
            case .confirm(let callbackURL):
                decisionHandler(.cancel)
                guard !didConfirm else { return }
                didConfirm = true
                parent.onCandidate(callbackURL)
            case .cancel:
                if targetFrame.isMainFrame {
                    if url.scheme?.lowercased() != "https" {
                        parent.onFailure("已阻止非 HTTPS 页面，请重试。")
                    } else if parent.request.isCallbackEndpoint(url) {
                        parent.onFailure("未获取到有效的登录结果，请重试。")
                    }
                }
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !didConfirm else { return }
            parent.onLoadFinished()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            notifyFailure(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            notifyFailure(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !didConfirm else { return }
            parent.onFailure("登录页进程意外结束，请重试。")
        }

        private func notifyFailure(_ error: Error) {
            let nsError = error as NSError
            let cancelled = (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
                || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102)
            guard !didConfirm, !cancelled else { return }
            parent.onFailure("登录页加载失败，请检查网络或证书后重试。")
        }
    }
}
