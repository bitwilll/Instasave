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
                Text("Choose which of your saved folders to keep on this Mac. Savebox downloads their photos and videos into matching folders, with captions and details, so you keep them even if they disappear from Instagram. Posts saved in no collection go into Unsorted.")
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
            if let accounts = browser.accountChoices {
                LinkedAccountPicker(accounts: accounts, choose: { browser.chooseAccount($0) }, cancel: { browser.cancelAccountChoice() })
                Divider()
            } else if let username = browser.loggingInAs {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Logging in as @\(username)…").font(.callout)
                    Spacer()
                }
                .padding(12)
                Divider()
            }
            if let notice = browser.notice {
                LoginNoticeBanner(notice: notice, switchAccount: { browser.switchFacebookAccount() }, dismiss: { browser.dismissNotice() })
                Divider()
            }
            WebViewHost(webView: browser.webView)
            Divider()
            Label("You're on Instagram's own page. Savebox never sees your password.", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 7)
        }
        .frame(width: 520, height: 720)
        .onAppear { browser.attach(to: session) }
        .onDisappear { browser.closePopups() }
    }
}

/// The web view in the login sheet, plus any popup windows its pages open.
///
/// Facebook login and Meta's Accounts Center work through popups that report back to the page
/// that opened them (`window.opener`), so popups get real windows of their own instead of
/// replacing the login page. Page dialogs (`alert`, `confirm`, `prompt`) are shown as alerts;
/// without that, WebKit answers every `confirm()` with "Cancel".
@MainActor
final class LoginBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    @Published private(set) var webView: WKWebView?
    @Published private(set) var host = ""
    @Published private(set) var isSecure = true
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    /// Shown above the page when a Facebook login came back without signing in to Instagram.
    @Published private(set) var notice: LoginNotice?
    /// The Instagram accounts linked to the Facebook login, when Instagram's own account picker
    /// did not appear (it needs Facebook cookies that WebKit blocks inside Instagram's page).
    @Published private(set) var accountChoices: [LinkedAccount]?
    /// The account Savebox asked Instagram to log in to, until the login finishes or fails.
    @Published private(set) var loggingInAs: String?
    private var linkedAccountCount = 0
    private var reportedLoad = false
    private var log: Log?
    private weak var session: WebSession?
    private var popups: [ObjectIdentifier: (view: WKWebView, window: NSWindow)] = [:]
    /// Facebook approved this login attempt and Instagram accepted the code.
    private var facebookApproved = false
    /// What Instagram answered when it looked for the Instagram account behind the Facebook login.
    private var accountLookup: (status: Int, fields: [String: String])?
    private var deadEndCheck: Task<Void, Never>?

    private var automation: Automation? { (NSApp.delegate as? AppDelegate)?.automation }

    func attach(to session: WebSession) {
        guard webView == nil else { return }
        log = session.log
        self.session = session
        let view = session.makeLoginWebView { [weak self] event in self?.handle(event) }
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        log?.info("Login window opened.")
        view.load(URLRequest(url: session.loginURL))
        update(view)
    }

    func reload() { webView?.reload() }
    func goBack() { webView?.goBack() }

    func dismissNotice() {
        notice = nil
    }

    /// Asks Instagram's page to log in to `account`, the way it does when only one account is linked.
    func chooseAccount(_ account: LinkedAccount) {
        guard let webView else { return }
        accountChoices = nil
        loggingInAs = account.username
        log?.info("Login: starting Instagram's login for the chosen linked account.")
        Task { [weak self] in
            let answer = (try? await webView.callAsyncJavaScript(InstagramLoginPage.logIn, arguments: ["username": account.username], in: nil, contentWorld: .page)) as? String
            guard let self, answer != "started" else { return }
            self.loggingInAs = nil
            self.log?.warning("Login: Instagram's page could not start that login (\(answer ?? "no answer")).")
            self.showNotice(LoginNotice.facebookNotLinked(lookup: self.accountLookup))
        }
    }

    func cancelAccountChoice() {
        accountChoices = nil
        showNotice(LoginNotice.facebookNotLinked(lookup: accountLookup))
    }

    private func showNotice(_ notice: LoginNotice) {
        self.notice = notice
        log?.info("Login notice: \(notice.title). \(notice.message)")
        automation?.loginNoticeShown()
    }

    /// Signs the web view out of Facebook only, then starts again from Instagram's login page.
    func switchFacebookAccount() {
        notice = nil
        accountChoices = nil
        loggingInAs = nil
        facebookApproved = false
        accountLookup = nil
        linkedAccountCount = 0
        guard let session else { return }
        Task { [weak self] in
            await session.forgetFacebookLogin()
            self?.webView?.load(URLRequest(url: session.environment.url(path: session.environment.loginPath)))
        }
    }

    // MARK: Facebook login dead end

    private func handle(_ event: LoginEvent) {
        switch event {
        case .api(let path, let status, let fields):
            if path.hasPrefix("/oidc/state") {
                // A new attempt.
                facebookApproved = false
                accountLookup = nil
                linkedAccountCount = 0
                notice = nil
                accountChoices = nil
                loggingInAs = nil
            } else if path.hasPrefix("/oidc/verifystate") {
                facebookApproved = fields["is_csrf_verified"] == "true" && fields["access_token"] == "yes"
            } else if path.contains("fb_profile") {
                accountLookup = (status, fields)
                let count = (fields["igAccounts"] ?? fields["ig_accounts"]).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) }
                linkedAccountCount = count ?? 0
            } else if let username = loggingInAs, path.contains("login") {
                loginAnswered(as: username, status: status, fields: fields)
            }
        case .route(let path):
            pageMoved(to: path)
        }
    }

    /// After a Facebook approval, Instagram either logs in or, when it can't use the Facebook
    /// account, moves to its Accounts Center step, which sends a signed-out visitor back to the
    /// login page. Without a word, that looks like nothing happened; say what happened instead.
    private func pageMoved(to path: String) {
        guard facebookApproved, notice == nil, accountChoices == nil, loggingInAs == nil else { return }
        let deadEnds = ["/fxcal/disclosure", "/accounts/login"]
        guard path == "/" || deadEnds.contains(where: { path.hasPrefix($0) }) else { return }
        deadEndCheck?.cancel()
        deadEndCheck = Task { [weak self] in
            // A successful login also lands on "/"; by then the session cookie is there.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled, self.facebookApproved, self.notice == nil,
                  self.accountChoices == nil, self.loggingInAs == nil else { return }
            if case .signedIn = self.session?.state { return }
            if self.linkedAccountCount > 1, await self.offerLinkedAccounts() { return }
            self.showNotice(LoginNotice.facebookNotLinked(lookup: self.accountLookup))
        }
    }

    /// Instagram's own picker for several linked accounts falls back to the plain login form in an
    /// app's web view, so offer the same choice here. Returns false when the page can't do it.
    private func offerLinkedAccounts() async -> Bool {
        guard let webView,
              let json = (try? await webView.callAsyncJavaScript(InstagramLoginPage.linkedAccounts, contentWorld: .page)) as? String,
              let found = InstagramLoginPage.parseAccounts(json), found.canLogIn, !found.accounts.isEmpty else {
            log?.warning("Login: Instagram's account picker did not appear, and its linked accounts could not be read from the page.")
            return false
        }
        accountChoices = found.accounts
        log?.info("Login: Instagram's account picker did not appear; showing the \(found.accounts.count) linked accounts in Savebox.")
        automation?.accountChoicesShown()
        if automation?.autoLogin == true {
            let pick = found.accounts.count > 1 ? found.accounts[1] : found.accounts[0]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.chooseAccount(pick) }
        }
        return true
    }

    /// Instagram answered the login started from the account list.
    private func loginAnswered(as username: String, status: Int, fields: [String: String]) {
        if fields["authenticated"] == "true" { return } // The session cookie arrives with this answer.
        loggingInAs = nil
        if fields["two_factor_required"] == "true" { return } // Instagram shows its own code page.
        guard status >= 400 || fields["authenticated"] == "false" || fields["status"] == "fail" else { return }
        let detail = fields["message"].map { " (“\($0)”)" } ?? ""
        showNotice(LoginNotice(
            title: "Instagram didn't log in to @\(username)",
            message: "Instagram turned down the login for that account\(detail). Try another account from Facebook, or log in with that account's username and password."
        ))
    }

    /// Closes popups that are still open, for example when the login sheet is dismissed.
    func closePopups() {
        for popup in popups.values {
            popup.view.stopLoading()
            popup.window.delegate = nil
            popup.window.close()
        }
        popups.removeAll()
    }

    private func update(_ view: WKWebView) {
        guard view === webView else { return }
        host = view.url?.host ?? ""
        isSecure = view.url?.scheme == "https" || view.url?.host == "127.0.0.1" || view.url?.host == "localhost"
        canGoBack = view.canGoBack
    }

    private func name(of view: WKWebView) -> String {
        view === webView ? "Login window" : "Login popup"
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView { isLoading = true }
        update(webView)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        log?.info("\(name(of: webView)): redirected to \(LoginTrail.describe(webView.url))")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        log?.info("\(name(of: webView)): \(LoginTrail.describe(webView.url))")
        update(webView)
        if webView === self.webView, let url = webView.url, url.host == session?.environment.baseURL.host {
            pageMoved(to: url.path.isEmpty ? "/" : url.path)
        }
        popups[ObjectIdentifier(webView)]?.window.title = webView.url?.host ?? "Log In"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoading = false
        update(webView)
        if !reportedLoad {
            reportedLoad = true
            automation?.snapshot("2-login", after: 0.8)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(webView, error)
    }

    private func failed(_ webView: WKWebView, _ error: Error) {
        if webView === self.webView { isLoading = false }
        update(webView)
        let error = error as NSError
        // Cancelled loads and pages replaced by a newer navigation are part of normal browsing.
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
        let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        log?.warning("\(name(of: webView)) could not open \(LoginTrail.describe(url)): \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        log?.warning("\(name(of: webView)) stopped unexpectedly and was reloaded.")
        webView.reload()
    }

    // MARK: Popups

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // WebKit loads the request into the returned view itself, and only a view made from this
        // configuration keeps its link to the page that opened it.
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self

        let width = min(max(windowFeatures.width.map { CGFloat($0.doubleValue) } ?? 520, 360), 900)
        let height = min(max(windowFeatures.height.map { CGFloat($0.doubleValue) } ?? 680, 400), 900)
        let window = MainWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = navigationAction.request.url?.host ?? "Log In"
        window.contentView = popup
        window.delegate = self
        if automation?.keepsWindowOffscreen == true {
            window.allowsOffscreen = true
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window.orderFront(nil)
        } else {
            if let parent = webView.window {
                let frame = parent.frame
                window.setFrameOrigin(NSPoint(x: frame.midX - width / 2 + 24, y: frame.midY - height / 2 - 24))
            } else {
                window.center()
            }
            window.makeKeyAndOrderFront(nil)
        }
        popups[ObjectIdentifier(popup)] = (popup, window)
        log?.info("\(name(of: webView)) opened a popup: \(LoginTrail.describe(navigationAction.request.url))")
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let popup = popups.removeValue(forKey: ObjectIdentifier(webView)) else { return }
        log?.info("Login popup closed itself.")
        popup.window.delegate = nil
        popup.window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let key = popups.first(where: { $0.value.window === window })?.key else { return }
        popups[key]?.view.stopLoading()
        popups.removeValue(forKey: key)
        log?.info("Login popup was closed.")
    }

    // MARK: Page dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        log?.info("\(name(of: webView)): the page showed a message.")
        if automation?.autoLogin == true { return }
        let alert = dialog(message, frame)
        alert.addButton(withTitle: "OK")
        _ = await present(alert, over: webView)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        log?.info("\(name(of: webView)): the page asked for confirmation.")
        if automation?.autoLogin == true { return true }
        let alert = dialog(message, frame)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await present(alert, over: webView) == .alertFirstButtonReturn
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        log?.info("\(name(of: webView)): the page asked for text.")
        if automation?.autoLogin == true { return defaultText ?? "" }
        let alert = dialog(prompt, frame)
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return await present(alert, over: webView) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    private func dialog(_ message: String, _ frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        let host = frame.securityOrigin.host
        alert.messageText = host.isEmpty ? "This page says:" : "\(host) says:"
        alert.informativeText = message
        return alert
    }

    private func present(_ alert: NSAlert, over webView: WKWebView) async -> NSApplication.ModalResponse {
        if let window = webView.window, window.attachedSheet == nil {
            return await alert.beginSheetModal(for: window)
        }
        return alert.runModal()
    }
}

struct LinkedAccountPicker: View {
    let accounts: [LinkedAccount]
    let choose: (LinkedAccount) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose the Instagram account to back up")
                .font(.callout.weight(.semibold))
            Text("Your Facebook account is connected to \(accounts.count) Instagram accounts.")
                .font(.callout)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(accounts) { account in
                        Button {
                            choose(account)
                        } label: {
                            HStack(spacing: 10) {
                                AsyncImage(url: account.picture) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Circle().fill(.quaternary)
                                        .overlay(Text(account.username.prefix(1).uppercased()).font(.caption.weight(.semibold)))
                                }
                                .frame(width: 28, height: 28)
                                .clipShape(Circle())
                                Text("@" + account.username)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: min(260, CGFloat(accounts.count) * 40))
            Button("Cancel", action: cancel)
                .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08))
    }
}

struct LoginNoticeBanner: View {
    let notice: LoginNotice
    let switchAccount: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.large)
            VStack(alignment: .leading, spacing: 6) {
                Text(notice.title)
                    .font(.callout.weight(.semibold))
                Text(notice.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Use a Different Facebook Account", action: switchAccount)
                    Button("Dismiss", action: dismiss)
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.10))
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
