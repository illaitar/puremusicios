import SwiftUI
import WebKit

struct ZaycevAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var dataStore = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "D3E64C47-B116-47CF-A15E-9CC675EEDF86")!)
    @State private var pageID = UUID()
    @State private var isLoading = true
    @State private var error: String?
    @State private var confirmsReset = false
    @State private var isResetting = false

    var body: some View {
        NavigationStack {
            ZaycevAccountWebView(
                dataStore: dataStore, isLoading: $isLoading, error: $error
            )
            .id(pageID)
            .overlay(alignment: .top) {
                if isLoading || isResetting {
                    ProgressView().padding(12)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error {
                    VStack(spacing: 8) {
                        Text(error)
                        Button("Открыть страницу заново", action: reload)
                    }
                    .font(.footnote)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(.regularMaterial)
                }
            }
            .allowsHitTesting(!isResetting)
            .navigationTitle("Аккаунт Zaycev.net")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово") { dismiss() }
                        .disabled(isResetting)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu("Ещё", systemImage: "ellipsis.circle") {
                        Link(
                            "Открыть Zaycev.net в браузере", destination: ZaycevAccountWebView.home)
                        Button("Очистить веб-сессию", role: .destructive) { confirmsReset = true }
                    }
                    .disabled(isResetting)
                }
            }
            .confirmationDialog("Очистить веб-сессию Zaycev.net?", isPresented: $confirmsReset) {
                Button("Очистить веб-сессию", role: .destructive) {
                    Task { await resetSession() }
                }
            } message: {
                Text("Сайт попросит войти снова при следующем открытии.")
            }
            .interactiveDismissDisabled(isResetting)
        }
    }

    private func reload() {
        isLoading = true
        error = nil
        pageID = UUID()
    }

    private func resetSession() async {
        isResetting = true
        await dataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        reload()
        isResetting = false
    }
}

private struct ZaycevAccountWebView: UIViewRepresentable {
    static let home = URL(string: "https://zaycev.net/")!

    let dataStore: WKWebsiteDataStore
    @Binding var isLoading: Bool
    @Binding var error: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: Self.home))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let page: ZaycevAccountWebView

        init(_ page: ZaycevAccountWebView) { self.page = page }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
            -> WKNavigationActionPolicy
        {
            guard action.targetFrame?.isMainFrame != false else { return .allow }
            guard let url = action.request.url, url.scheme == "https",
                let host = url.host, host == "zaycev.net" || host.hasSuffix(".zaycev.net")
            else {
                page.error = """
                    В приложении доступен вход по логину и паролю. Для другого способа открой сайт из меню «Ещё». \
                    Сессия браузера хранится отдельно.
                    """
                return .cancel
            }
            if action.targetFrame == nil {
                webView.load(action.request)
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!)
        {
            page.isLoading = true
            page.error = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            page.isLoading = false
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            showLoadFailure(error)
        }

        func webView(
            _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error
        ) {
            showLoadFailure(error)
        }

        private func showLoadFailure(_ error: Error) {
            guard (error as? URLError)?.code != .cancelled, (error as NSError).code != 102 else {
                return
            }
            page.isLoading = false
            page.error = "Сайт Zaycev.net не открылся. Проверь подключение и повтори попытку."
        }
    }
}
