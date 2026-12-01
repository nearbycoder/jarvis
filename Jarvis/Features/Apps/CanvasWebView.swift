import SwiftUI
import WebKit

/// A trusted user interaction or explicit turn handoff emitted by a running canvas app.
struct CanvasUserActivity: Equatable, Sendable {
    let seq: Int
    let summary: String
    let changed: Bool
    let explicit: Bool
    let timestamp: Date
}

/// Runs a canvas app. Each app gets its own origin (`https://<id>.apps.jarvis.invalid/`), so its
/// localStorage persists between launches and stays separate from other apps. JavaScript errors are
/// reported back (shown in the panel and passed to the assistant when you ask for a fix).
struct CanvasWebView: UIViewRepresentable {
    var html: String
    var appID: String
    /// Bump to force a reload of the same HTML.
    var reloadToken: Int = 0
    var session: Coordinator?
    var fullScreen = false
    var onError: (String) -> Void = { _ in }
    var onActivity: (CanvasUserActivity) -> Void = { _ in }
    var onTurnModeHint: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { session ?? Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        context.coordinator.attach(host, fullScreen: fullScreen)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {
        context.coordinator.onError = onError
        context.coordinator.onActivity = onActivity
        context.coordinator.onTurnModeHint = onTurnModeHint
        context.coordinator.load(html, appID: appID, token: reloadToken)
    }

    static func dismantleUIView(_ host: UIView, coordinator: Coordinator) {
        coordinator.detach(host)
    }

    private static let errorReporter = """
    (function () {
      function send(message) { try { window.webkit.messageHandlers.jarvis.postMessage(String(message).slice(0, 400)); } catch (e) {} }
      window.addEventListener('error', function (e) {
        send((e.message || 'Error') + (e.lineno ? ' (line ' + e.lineno + ')' : ''));
      });
      window.addEventListener('unhandledrejection', function (e) {
        send('Unhandled promise rejection: ' + ((e.reason && e.reason.message) || e.reason));
      });
      var original = console.error;
      console.error = function () { send(Array.prototype.join.call(arguments, ' ')); original.apply(console, arguments); };
    })();
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var onError: (String) -> Void = { _ in }
        var onActivity: (CanvasUserActivity) -> Void = { _ in }
        var onTurnModeHint: (Bool) -> Void = { _ in }
        private var loadedHTML: String?
        private var loadedURL: URL?
        private var loadedToken = 0
        private weak var inlineHost: UIView?
        private weak var fullScreenHost: UIView?

        private lazy var webView: WKWebView = {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            config.allowsInlineMediaPlayback = true
            let content = config.userContentController
            content.addUserScript(WKUserScript(source: CanvasWebView.errorReporter, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            if let url = Bundle.main.url(forResource: "CanvasWebMCP", withExtension: "js"),
               let script = try? String(contentsOf: url, encoding: .utf8) {
                content.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            let handler = WeakMessageHandler(self)
            content.add(handler, name: "jarvis")
            content.add(handler, name: "jarvisEvent")
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.isInspectable = true
            view.isOpaque = false
            view.backgroundColor = .systemBackground
            view.scrollView.contentInsetAdjustmentBehavior = .always
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            return view
        }()

        // Both hosts exist during modal transitions. The fullscreen host keeps the live DOM
        // until UIKit dismisses it, even if rotation recreates the inline panel underneath.
        func attach(_ host: UIView, fullScreen: Bool) {
            if fullScreen { fullScreenHost = host } else { inlineHost = host }
            placeWebView()
        }

        func detach(_ host: UIView) {
            if inlineHost === host { inlineHost = nil }
            if fullScreenHost === host { fullScreenHost = nil }
            placeWebView()
        }

        private func placeWebView() {
            guard let host = fullScreenHost ?? inlineHost else {
                webView.removeFromSuperview()
                return
            }
            guard webView.superview !== host else { return }
            webView.frame = host.bounds
            host.addSubview(webView)
        }

        func load(_ html: String, appID: String, token: Int) {
            guard let url = URL(string: "https://\(appID).apps.jarvis.invalid/"),
                  url != loadedURL || html != loadedHTML || token != loadedToken else { return }
            loadedHTML = html
            loadedToken = token
            loadedURL = url
            webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        }

        func listWebTools() async throws -> String {
            try await webTools(name: nil, arguments: [:])
        }

        func callWebTool(name: String, arguments: [String: Any]) async throws -> String {
            try await webTools(name: name, arguments: arguments)
        }

        private func webTools(name: String?, arguments: [String: Any]) async throws -> String {
            guard let host = loadedURL?.host(), webView.url?.host() == host, !webView.isLoading else {
                throw ToolError("The canvas is loading or unavailable. Try again once it is open.")
            }
            let script = """
            if (location.origin !== "https://" + host || !window.__jarvisWebTools)
                throw Error("The canvas tools are unavailable on this page.");
            const result = await window.__jarvisWebTools(name, args);
            const json = JSON.stringify(result ?? null);
            if (json.length > 64000) throw Error("App tool result is too large.");
            return json;
            """
            try Task.checkCancellation()
            let result = try await webView.callAsyncJavaScript(script,
                arguments: ["host": host, "name": name as Any? ?? NSNull(), "args": arguments], in: nil, contentWorld: .page)
            guard let text = result as? String else { throw ToolError("The app returned an unreadable result.") }
            return text
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "jarvisEvent", let dict = message.body as? [String: Any],
               let type = dict["type"] as? String {
                switch type {
                case "userActivity", "turnReady":
                    let seq = (dict["seq"] as? NSNumber)?.intValue ?? 0
                    let summary = (dict["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Interacted with app"
                    let changed = (dict["changed"] as? Bool) ?? true
                    let explicit = (dict["explicit"] as? Bool) ?? (type == "turnReady")
                    let tsMs = (dict["timestamp"] as? NSNumber)?.doubleValue
                    let date = tsMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
                    onActivity(CanvasUserActivity(seq: seq, summary: summary, changed: changed, explicit: explicit, timestamp: date))
                case "turnMode":
                    if let enabled = dict["enabled"] as? Bool {
                        onTurnModeHint(enabled)
                    }
                default:
                    break
                }
                return
            }
            if let text = message.body as? String { onError(text) }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // Links that leave the app open in Safari.
            guard action.navigationType == .linkActivated, let url = action.request.url,
                  url.host()?.hasSuffix("apps.jarvis.invalid") != true,
                  let scheme = url.scheme?.lowercased(), ["http", "https", "mailto", "tel", "sms", "maps"].contains(scheme)
            else { return .allow }
            await UIApplication.shared.open(url)
            return .cancel
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo) async {
            await present(title: message, cancel: nil, confirm: "OK", from: webView)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo) async -> Bool {
            await present(title: message, cancel: "Cancel", confirm: "OK", from: webView)
        }

        @discardableResult
        private func present(title: String, cancel: String?, confirm: String, from view: WKWebView) async -> Bool {
            guard var top = view.window?.rootViewController else { return false }
            while let presented = top.presentedViewController { top = presented }
            return await withCheckedContinuation { continuation in
                let alert = UIAlertController(title: nil, message: title, preferredStyle: .alert)
                if let cancel { alert.addAction(UIAlertAction(title: cancel, style: .cancel) { _ in continuation.resume(returning: false) }) }
                alert.addAction(UIAlertAction(title: confirm, style: .default) { _ in continuation.resume(returning: true) })
                top.present(alert, animated: true)
            }
        }
    }
}

/// Breaks the retain cycle between WKUserContentController and the coordinator.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// A plain-text code editor (no smart quotes, dashes or autocorrect, which would break code).
struct CodeEditor: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardType = .asciiCapable
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 24, right: 10)
        view.delegate = context.coordinator
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        if view.text != text {
            let selection = view.selectedRange
            view.text = text
            view.selectedRange = NSRange(location: min(selection.location, (text as NSString).length), length: 0)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ textView: UITextView) { text.wrappedValue = textView.text }
    }
}
