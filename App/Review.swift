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
    @StateObject private var menu = PageMenu()

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView("Couldn't open the review", systemImage: "eye.slash", description: Text(failure))
                } else {
                    PageWeb(url: review.url, gone: "It was answered already, or the script no longer waits.",
                            menu: menu, failure: $failure, close: close)
                        .ignoresSafeArea(.keyboard)   // the web view makes room for the keyboard itself
                }
            }
            .navigationTitle(review.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { close() } label: { Label("Close", systemImage: "xmark") }
                }
                PageMenuItems(items: menu.items, tap: menu.tap)
            }
        }
    }
}

/// The buttons a page hands over on the iPhone Duo's inner screen (its `menu` message), as toolbar items: the system puts
/// only those in the side bar. A tap here clicks the page's own button, so what it does stays the page's business.
@MainActor
final class PageMenu: ObservableObject {
    struct Item: Decodable, Identifiable {
        let id: String
        let title: String
        let symbol: String
        let off: Bool
    }

    @Published var items: [Item] = []
    weak var web: WKWebView?

    func tap(_ item: Item) {
        web?.evaluateJavaScript("document.getElementById('\(item.id)').click()", completionHandler: nil)
    }
}

struct PageMenuItems: ToolbarContent {
    let items: [PageMenu.Item]   // not the PageMenu itself: SwiftUI wouldn't see that its list changed
    let tap: (PageMenu.Item) -> Void

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            ForEach(items) { item in
                Button { tap(item) } label: { Label(item.title, systemImage: item.symbol) }
                    .disabled(item.off)
            }
        }
    }
}

/// A page of the PC's, through the relay. `gone`: what its 404 means; `close`: the page is done.
struct PageWeb: UIViewRepresentable {
    let url: URL
    let gone: String
    let menu: PageMenu
    @Binding var failure: String?
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(gone: gone, menu: menu, failure: $failure, close: close) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.userContentController.add(context.coordinator, name: "sent")
        config.userContentController.add(context.coordinator, name: "menu")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false   // no white flash before the page is there
        web.backgroundColor = .black
        web.scrollView.bounces = false
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        menu.web = web
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
        private let gone: String
        private let menu: PageMenu
        private let failure: Binding<String?>
        private let close: () -> Void

        init(gone: String, menu: PageMenu, failure: Binding<String?>, close: @escaping () -> Void) {
            self.gone = gone
            self.menu = menu
            self.failure = failure
            self.close = close
        }

        /// `menu`: its buttons. `sent`: the page is done, the verdicts reached the script, or its address ran out.
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "menu" else { return close() }
            let json = Data((message.body as? String ?? "").utf8)
            menu.items = (try? JSONDecoder().decode([PageMenu.Item].self, from: json)) ?? []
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
