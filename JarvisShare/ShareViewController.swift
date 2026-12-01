import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Share sheet entry point: reads what was shared, lets you pick an assistant and say what you
/// want, then queues it for the app (App Group inbox) and opens the app to send it.
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let root = ShareView(model: model,
                             onCancel: { [weak self] in self?.cancel() },
                             onSend: { [weak self] in self?.send() })
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        Task { await model.load(from: items) }
    }

    private func cancel() {
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    private func send() {
        guard let article = model.makeArticle() else { return }
        guard ShareInbox.post(article) else {
            model.error = "Couldn't hand this to Jarvis. Open the app once, then try again."
            return
        }
        ShareInbox.lastAssistantID = article.assistantID
        model.sent = true
        // Open the app so it sends right away. If iOS doesn't allow it, the app picks the article up
        // the next time it opens.
        if let scheme = ShareInbox.urlScheme, let url = URL(string: "\(scheme)://share") {
            openContainingApp(url)
        }
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// Share extensions can't call `UIApplication.open` directly (it's extension-unavailable), so find
    /// the host application in the responder chain and call `open(_:options:completionHandler:)`
    /// through the runtime. If that ever stops working, the app still picks the article up on launch.
    private func openContainingApp(_ url: URL) {
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current is UIApplication, current.responds(to: selector) {
                let open = unsafeBitCast(current.method(for: selector), to: OpenURL.self)
                open(current, selector, url as NSURL, NSDictionary(), nil)
                return
            }
            responder = current.next
        }
    }
}
