import SwiftUI
import WebKit
import SaveboxCore

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var session: WebSession

    var body: some View {
        Group {
            switch session.state {
            case .checking:
                ProgressView("Opening…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .signedOut:
                WelcomeView()
            case .signedIn:
                LibraryView()
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .sheet(isPresented: $model.showLogin) {
            LoginView()
        }
        .alert(
            model.alert?.title ?? "",
            isPresented: Binding(get: { model.alert != nil && !model.showLogin }, set: { if !$0 { model.alert = nil } }),
            presenting: model.alert
        ) { alert in
            if alert.offersLogin {
                Button("Open Instagram") { model.alert = nil; model.showLogin = true }
            }
            Button("OK", role: .cancel) { model.alert = nil }
        } message: { alert in
            Text(alert.message)
        }
    }
}

// MARK: - Welcome

struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var preferences: Preferences

    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 112, height: 112)
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            VStack(spacing: 10) {
                Text("Keep your saved Instagram posts")
                    .font(.largeTitle.weight(.semibold))
                Text("Savebox downloads every post you've saved — All Posts and each of your collections — into folders on this Mac, with captions and details, so you keep them even if they disappear from Instagram.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 560)
            }
            Button {
                model.logIn()
            } label: {
                Text("Log In to Instagram")
                    .frame(minWidth: 200)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)

            Label("You log in on Instagram's own page. Savebox never sees your password.", systemImage: "lock.shield")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text("Backups are saved in")
                Text(preferences.backupFolder.path.abbreviatingHome)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Show") {
                    try? FileManager.default.createDirectory(at: preferences.backupFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([preferences.backupFolder])
                }
                .buttonStyle(.link)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.bottom, 22)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Login

struct LoginView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var session: WebSession
    @StateObject private var browser = LoginBrowser()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    browser.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                .disabled(!browser.canGoBack)
                .help("Back")
                Image(systemName: browser.isSecure ? "lock.fill" : "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                Text(browser.host)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if browser.isLoading {
                    ProgressView().controlSize(.small)
                }
                Button {
                    browser.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload")
                Button("Done") { model.showLogin = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            Divider()
            WebViewHost(webView: browser.webView)
            Divider()
            Label("You're on Instagram's own page. Savebox never sees your password.", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 7)
        }
        .frame(width: 520, height: 720)
        .onAppear { browser.attach(to: session) }
    }
}

@MainActor
final class LoginBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var webView: WKWebView?
    @Published private(set) var host = ""
    @Published private(set) var isSecure = true
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    private var reportedLoad = false

    func attach(to session: WebSession) {
        guard webView == nil else { return }
        let view = session.makeLoginWebView()
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        view.load(URLRequest(url: session.loginURL))
        update(view)
    }

    func reload() { webView?.reload() }
    func goBack() { webView?.goBack() }

    private func update(_ view: WKWebView) {
        host = view.url?.host ?? ""
        isSecure = view.url?.scheme == "https" || view.url?.host == "127.0.0.1" || view.url?.host == "localhost"
        canGoBack = view.canGoBack
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        update(webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        update(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        update(webView)
        if !reportedLoad, let delegate = NSApp.delegate as? AppDelegate {
            reportedLoad = true
            delegate.automation.snapshot("2-login", after: 0.8)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        update(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        update(webView)
    }

    /// Links that would open a new window (for example "Log in with Facebook") open in place.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(navigationAction.request)
        return nil
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView?

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard let webView, webView.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}

extension String {
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}
