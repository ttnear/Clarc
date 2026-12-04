import SwiftUI
import WebKit
import ClarcCore

/// Detects localhost URLs and shows a "View Result" button that,
/// when clicked, provides an in-app web view preview.
struct WebPreviewButton: View {
    let messages: [ChatMessage]
    @State private var showPreview = false

    var body: some View {
        if let url = detectedURL {
            Button {
                showPreview = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                    Text("View Result", bundle: .module)
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .font(.subheadline)
            }
            .buttonStyle(ClaudeAccentButtonStyle())
            .sheet(isPresented: $showPreview) {
                WebPreviewSheet(url: url)
            }
        }
    }

    private var detectedURL: URL? {
        Self.latestURL(in: messages)
    }

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func latestURL(in messages: [ChatMessage]) -> URL? {
        for message in messages.reversed() {
            let text = message.content
            let matches = links?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
            for match in matches.reversed() {
                guard let url = match.url, let scheme = url.scheme?.lowercased(),
                      ["http", "https"].contains(scheme),
                      ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url.host?.lowercased() ?? ""),
                      url.user == nil, url.password == nil else { continue }
                return url
            }
        }
        return nil
    }
}

// MARK: - Web Preview Sheet

struct WebPreviewSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = true
    @State private var loadError: String?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "globe")
                    .foregroundStyle(ClaudeTheme.accent)

                Text(url.absoluteString)
                    .font(.subheadline)
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(1)

                Spacer()

                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }

                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help("Open in browser")

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
                .buttonStyle(.borderless)
                .help("Close")
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(ClaudeTheme.surfaceElevated)

            ClaudeThemeDivider()

            // Web View
            WebViewWrapper(url: url, isLoading: $isLoading, loadError: $loadError)
                .overlay {
                    if let loadError {
                        Text(loadError).multilineTextAlignment(.center).padding()
                    }
                }
        }
        .frame(minWidth: 500, idealWidth: 800, minHeight: 360, idealHeight: 600)
    }
}

// MARK: - WebView Wrapper

struct WebViewWrapper: NSViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: WebViewWrapper

        init(_ parent: WebViewWrapper) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loadError = nil
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in parent.isLoading = false }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finishWithError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finishWithError(error)
        }

        private func finishWithError(_ error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            parent.isLoading = false
            parent.loadError = error.localizedDescription
        }
    }
}

#Preview {
    WebPreviewButton(messages: [
        ChatMessage(role: .assistant, content: "Server started. Check it at http://localhost:3000."),
    ])
    .padding()
}
