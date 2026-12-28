import SwiftUI
import WebKit

struct OpenReview: Identifiable {
    let title: String
    let url: URL
    var id: URL { url }
}

/// QC sheets to accept or reject: the PC's own review page (DeskWidget's assets/review.html), which has a layout for
/// phones. The PC saves every verdict as it is made, so closing this loses none.
struct ReviewScreen: View {
    let review: OpenReview
    let close: () -> Void
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView("Couldn't open the review", systemImage: "eye.slash", description: Text(failure))
                } else {
                    PageWeb(url: review.url, gone: "It was answered already, or the script no longer waits.",
                            failure: $failure, close: close)
                        .ignoresSafeArea(.keyboard)   // the web view makes room for the keyboard itself
                }
            }
            .navigationTitle(review.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { close() } label: { Label("Close", systemImage: "xmark") }
                }
            }
        }
    }
}

/// A page of the PC's, through the relay. `gone`: what its 404 means; `close`: the page is done.
struct PageWeb: UIViewRepresentable {
    let url: URL
    let gone: String
    @Binding var failure: String?
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(gone: gone, failure: $failure, close: close) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.userContentController.add(context.coordinator, name: "sent")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false   // no white flash before the page is there
        web.backgroundColor = .black
        web.scrollView.bounces = false
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
        private let gone: String
        private let failure: Binding<String?>
        private let close: () -> Void

        init(gone: String, failure: Binding<String?>, close: @escaping () -> Void) {
            self.gone = gone
            self.failure = failure
            self.close = close
        }

        /// The page is done: the verdicts reached the script, or its address ran out.
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            close()
        }

        /// The page itself didn't come (the PC is off, the review is over): say why instead of showing a bare text.
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if response.isForMainFrame, let status = (response.response as? HTTPURLResponse)?.statusCode, status != 200 {
                failure.wrappedValue = status == 503 ? "The PC doesn't answer. Is it on?" : gone
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if failure.wrappedValue == nil { failure.wrappedValue = error.localizedDescription }   // not after .cancel above
        }

        /// iOS ended the page's process (memory): the verdicts are saved on the PC, it opens at the next sheet.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }

        /// "Accept the other 40?": a web view shows no question by itself.
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo) async -> Bool {
            var top = webView.window?.rootViewController
            while let next = top?.presentedViewController { top = next }
            guard let top else { return false }
            return await withCheckedContinuation { answer in
                let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answer.resume(returning: false) })
                alert.addAction(UIAlertAction(title: "Accept", style: .default) { _ in answer.resume(returning: true) })
                top.present(alert, animated: true)
            }
        }
    }
}
