import SwiftUI
import AppKit
import WebKit

/// Renders the bundled offline User Guide (`UserGuide/index.html`) in a
/// `WKWebView`. Falls back to a short message + repo link if the bundled
/// resource can't be located at runtime.
struct DCPUserGuideView: View {
    var body: some View {
        if let index = DCPGuideResources.indexURL() {
            DCPUserGuideWebView(indexURL: index)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "book.closed")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("User Guide not available")
                    .font(.headline)
                Text("The guide couldn't be found in this build. The latest version is online.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Link("Open online guide",
                     destination: URL(string: "https://alpha-sub.com/alphadcp.html")!)
            }
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// `WKWebView` wrapper that loads a local HTML file, granting read access to
/// the guide directory so relative `img/…` and `guide.css` references resolve.
private struct DCPUserGuideWebView: NSViewRepresentable {
    let indexURL: URL

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground") // honour page background
        webView.loadFileURL(indexURL, allowingReadAccessTo: indexURL.deletingLastPathComponent())
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Keep file navigation inside the web view; send external links (http/https)
    /// and mailto to the system browser / mail client instead.
    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" || scheme == "mailto" {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}

/// Owns a single reusable window for the User Guide so repeated menu invocations
/// bring the existing window forward instead of spawning duplicates.
@MainActor
final class DCPUserGuideWindowController {
    static let shared = DCPUserGuideWindowController()
    private var window: NSWindow?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: DCPUserGuideView())
        let window = NSWindow(contentViewController: hosting)
        window.title = String(localized: "AlphaDCP User Guide")
        window.setContentSize(NSSize(width: 900, height: 720))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("AlphaDCPUserGuide")
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
