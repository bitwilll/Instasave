import AppKit
import WebKit
import SaveboxCore

/// The Instagram sign-in, kept inside WebKit.
///
/// The person logs in on Instagram's own login page in a web view. Savebox never sees the password
/// and never reads the session cookie's value: API requests are made by `fetch()` inside a hidden
/// web view that shares the same cookie store, exactly as Instagram's own web client makes them.
@MainActor
final class WebSession: NSObject, ObservableObject {
    let environment: InstagramEnvironment
    let dataStore: WKWebsiteDataStore
    let log: Log
    /// Appended to WebKit's user agent so Instagram sees an ordinary Safari.
    let applicationName: String

    @Published private(set) var state: SessionState = .checking
    /// Where the login window opens: the login page, or a page Instagram wants the person to see.
    @Published var loginURL: URL

    private var worker: WKWebView?
    private var workerWaiter: LoadWaiter?
    private var workerReady = false
    private var workerLoading: Task<WKWebView, Error>?
    private var claim = "0"
    private var context: PageContext?
    private var contextTask: Task<PageContext, Error>?
    private var observing = false

    init(environment: InstagramEnvironment, persistent: Bool, log: Log) {
        self.environment = environment
        self.dataStore = persistent ? .default() : .nonPersistent()
        self.log = log
        let version = ProcessInfo.processInfo.operatingSystemVersion
        self.applicationName = "Version/\(version.majorVersion).\(version.minorVersion) Safari/605.1.15"
        self.loginURL = environment.url(path: environment.loginPath)
        super.init()
    }

    /// The user agent WebKit sends, reused for media downloads.
    var userAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(applicationName)"
    }

    func start() async {
        if !observing {
            dataStore.httpCookieStore.add(self)
            observing = true
        }
        await refreshFromCookies()
    }

    // MARK: Sign-in state

    private func sessionCookies() async -> (hasSession: Bool, userID: String?) {
        let now = Date()
        let cookies = await dataStore.httpCookieStore.allCookies().filter {
            environment.ownsCookieDomain($0.domain) && ($0.expiresDate.map { $0 > now } ?? true) && !$0.value.isEmpty
        }
        let hasSession = cookies.contains { $0.name == "sessionid" }
        let userID = cookies.first { $0.name == "ds_user_id" }?.value
        return (hasSession, userID)
    }

    private func refreshFromCookies() async {
        let cookies = await sessionCookies()
        if cookies.hasSession, let userID = cookies.userID {
            if state != .signedIn(userID: userID) {
                context = nil
                claim = "0"
                state = .signedIn(userID: userID)
                log.info("Signed in to Instagram.")
            }
        } else if !cookies.hasSession, state != .signedOut {
            if case .signedIn = state { log.info("Signed out of Instagram.") }
            context = nil
            claim = "0"
            state = .signedOut
        }
    }

    /// Instagram says the session is no longer valid: forget it so the person can log in again.
    func invalidateSession() async {
        let cookies = await dataStore.httpCookieStore.allCookies()
        for cookie in cookies where environment.ownsCookieDomain(cookie.domain) && (cookie.name == "sessionid" || cookie.name == "ds_user_id") {
            await dataStore.httpCookieStore.deleteCookie(cookie)
        }
        loginURL = environment.url(path: environment.loginPath)
        await refreshFromCookies()
    }

    /// Logs out on Instagram (best effort), then removes every cookie and stored page data.
    func signOut() async {
        if case .signedIn(let userID) = state, workerReady {
            let request = TransportRequest(
                method: .post,
                path: "/api/v1/web/accounts/logout/ajax/",
                form: [URLQueryItem(name: "one_tap_app_login", value: "0"), URLQueryItem(name: "user_id", value: userID)],
                timeout: 8
            )
            _ = try? await send(request)
        }
        tearDownWorker()
        context = nil
        claim = "0"
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await dataStore.removeData(ofTypes: types, modifiedSince: .distantPast)
        loginURL = environment.url(path: environment.loginPath)
        await refreshFromCookies()
    }

    /// Signs Savebox's web views out of Facebook only (the Instagram session is left alone), so
    /// the next "Log in with Facebook" asks which Facebook account to use instead of reusing the
    /// last one without showing it.
    func forgetFacebookLogin() async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let facebookSites: Set<String> = ["facebook.com", "messenger.com", "fbcdn.net", "facebook.net", "fbsbx.com"]
        let records = await dataStore.dataRecords(ofTypes: types).filter { facebookSites.contains($0.displayName.lowercased()) }
        if !records.isEmpty {
            await dataStore.removeData(ofTypes: types, for: records)
        }
        log.info("Signed Savebox's web views out of Facebook (\(records.count) site\(records.count == 1 ? "" : "s")).")
    }

    // MARK: Web views

    /// A web view for the login window. `onEvent` hears what the login pages do (see `LoginProbe`).
    func makeLoginWebView(onEvent: @escaping (LoginEvent) -> Void) -> WKWebView {
        let configuration = configuration()
        // "Log in with Facebook" and Meta's Accounts Center open popups after a network request,
        // which WebKit blocks by default because the click is no longer "fresh".
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let probe = LoginProbe(log: log)
        probe.onEvent = onEvent
        configuration.userContentController.add(probe, contentWorld: .page, name: LoginProbe.name)
        configuration.userContentController.addUserScript(
            WKUserScript(source: LoginProbe.script(origin: environment.origin), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
        )
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: configuration)
        view.allowsBackForwardNavigationGestures = true
        return view
    }

    private func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = applicationName
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        return configuration
    }

    private func makeHiddenWebView() -> WKWebView {
        let configuration = configuration()
        // Requests go through this page, which is never on screen. Left to its defaults, WebKit
        // slows or pauses pages that are not visible, which made requests time out mid-sync.
        configuration.preferences.inactiveSchedulingPolicy = .none
        return WKWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
    }

    private func tearDownWorker() {
        worker?.stopLoading()
        worker?.navigationDelegate = nil
        worker = nil
        workerWaiter = nil
        workerReady = false
        workerLoading?.cancel()
        workerLoading = nil
    }

    /// A hidden web view showing a plain page on the Instagram origin, from which requests are made.
    private func readyWorker() async throws -> WKWebView {
        if let worker, workerReady { return worker }
        if let loading = workerLoading { return try await loading.value }
        let task = Task { @MainActor [weak self] () throws -> WKWebView in
            guard let self else { throw TransportError.notReady("Savebox is closing.") }
            defer { self.workerLoading = nil }
            let view = self.makeHiddenWebView()
            let waiter = LoadWaiter()
            waiter.onTerminate = { [weak self, weak view] in
                guard let self, let view, self.worker === view else { return }
                self.log.warning("The background web page stopped; it will be reopened.")
                self.workerReady = false
            }
            view.navigationDelegate = waiter
            self.worker = view
            self.workerWaiter = waiter
            var lastError: Error = TransportError.notReady("Instagram could not be reached.")
            // robots.txt is a tiny same-origin document that runs no scripts of its own.
            for path in ["/robots.txt", "/"] {
                do {
                    try await waiter.load(URLRequest(url: self.environment.url(path: path)), in: view, timeout: 30)
                    let origin = try await Self.callJS(view, "return location.origin;", world: .defaultClient, timeout: 10)
                    if origin == self.environment.origin {
                        self.workerReady = true
                        return view
                    }
                    lastError = TransportError.notReady("Instagram sent the page somewhere else (\(origin ?? "?")).")
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }
        workerLoading = task
        return try await task.value
    }

    // MARK: Requests

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        var attempt = 0
        while true {
            let view = try await readyWorker()
            var headers = request.headers
            headers["Accept"] = "*/*"
            headers["X-IG-App-ID"] = environment.appID
            headers["X-ASBD-ID"] = environment.asbdID
            headers["X-IG-WWW-Claim"] = claim
            headers["X-Requested-With"] = "XMLHttpRequest"
            if request.method == .post {
                headers["Content-Type"] = "application/x-www-form-urlencoded"
                if let revision = context?.clientRevision { headers["X-Instagram-AJAX"] = revision }
            }
            do {
                let text = try await Self.callJS(
                    view, Self.fetchScript,
                    arguments: [
                        "url": request.relativeURL,
                        "method": request.method.rawValue,
                        "extraHeaders": headers,
                        "body": request.formBody,
                        "timeoutMs": Int(request.timeout * 1000),
                    ],
                    world: .defaultClient,
                    timeout: request.timeout + 10
                )
                guard let text, let data = text.data(using: .utf8),
                      let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw TransportError.network("The page returned nothing.")
                }
                if let error = reply["error"] as? String {
                    throw error == "timeout" ? TransportError.timedOut : TransportError.network(error)
                }
                if let newClaim = reply["claim"] as? String, !newClaim.isEmpty { claim = newClaim }
                return TransportResponse(
                    status: (reply["status"] as? NSNumber)?.intValue ?? 0,
                    body: Data(((reply["body"] as? String) ?? "").utf8),
                    redirected: (reply["redirected"] as? Bool) ?? false,
                    finalURL: reply["url"] as? String
                )
            } catch let error as TransportError {
                if case .network = error { throw error }
                // A hung or replaced page: start a fresh one and try once more.
                guard attempt == 0 else { throw error }
                attempt += 1
                tearDownWorker()
            } catch {
                guard attempt == 0 else { throw TransportError.network(error.localizedDescription) }
                attempt += 1
                tearDownWorker()
            }
        }
    }

    /// Reads Instagram's signed-in home page for the viewer and its page tokens.
    func pageContext(refresh: Bool) async throws -> PageContext {
        if !refresh, let context { return context }
        if let running = contextTask { return try await running.value }
        let task = Task { @MainActor () throws -> PageContext in
            defer { self.contextTask = nil }
            let view = self.makeHiddenWebView()
            let waiter = LoadWaiter()
            view.navigationDelegate = waiter
            defer {
                view.stopLoading()
                view.navigationDelegate = nil
            }
            try await waiter.load(URLRequest(url: self.environment.url(path: "/")), in: view, timeout: 45)

            var parsed = PageContext()
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
                var merged: [String: Any] = [:]
                if let text = try? await Self.callJS(view, Self.contextScript, world: .defaultClient, timeout: 15),
                   let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                    merged = object
                }
                if let text = try? await Self.callJS(view, Self.pageWorldScript, world: .page, timeout: 10),
                   let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                    merged["page"] = object["page"]
                }
                guard let data = try? JSONSerialization.data(withJSONObject: merged) else { continue }
                parsed = PageContext.parse(data)
                if Self.isLoginURL(parsed.finalURL) || Self.isChallengeURL(parsed.finalURL) { break }
                if parsed.isSignedIn && parsed.dtsg != nil { break }
            }

            if Self.isChallengeURL(parsed.finalURL), let url = parsed.finalURL.flatMap(URL.init(string:)) {
                self.loginURL = url
                throw InstagramError.challengeRequired
            }
            if Self.isLoginURL(parsed.finalURL) {
                throw InstagramError.notLoggedIn
            }
            if !parsed.isSignedIn {
                self.log.warning("Instagram's page did not say who is signed in.")
            }
            if parsed.dtsg == nil {
                self.log.warning("Instagram's page did not include its request token; collection names may be unavailable.")
            }
            self.context = parsed
            return parsed
        }
        contextTask = task
        return try await task.value
    }

    static func isLoginURL(_ url: String?) -> Bool {
        guard let url = url?.lowercased() else { return false }
        return url.contains("/accounts/login")
    }

    static func isChallengeURL(_ url: String?) -> Bool {
        guard let url = url?.lowercased() else { return false }
        return url.contains("/challenge") || url.contains("/checkpoint") || url.contains("/auth_platform")
            || url.contains("/accounts/suspended") || url.contains("/accounts/disabled")
    }

    // MARK: JavaScript

    /// Runs an async function body in the page and returns the string it returns, or times out.
    /// A pending call never completes if the page navigates away, hence the timeout.
    static func callJS(
        _ view: WKWebView,
        _ source: String,
        arguments: [String: Any] = [:],
        world: WKContentWorld,
        timeout: TimeInterval
    ) async throws -> String? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            let once = Once()
            view.callAsyncJavaScript(source, arguments: arguments, in: nil, in: world) { result in
                guard once.claim() else { return }
                switch result {
                case .success(let value):
                    continuation.resume(returning: value as? String)
                case .failure(let error):
                    let ns = error as NSError
                    if let message = ns.userInfo["WKJavaScriptExceptionMessage"] as? String {
                        continuation.resume(throwing: TransportError.network(message))
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                if once.claim() { continuation.resume(throwing: TransportError.timedOut) }
            }
        }
    }

    static let fetchScript = #"""
    const headers = Object.assign({}, extraHeaders);
    const match = document.cookie.match(/(?:^|;\s*)csrftoken=([^;]*)/);
    if (match) headers["X-CSRFToken"] = decodeURIComponent(match[1]);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const response = await fetch(url, {
        method,
        headers,
        body: method === "POST" ? body : undefined,
        credentials: "include",
        redirect: "follow",
        cache: "no-store",
        signal: controller.signal
      });
      const text = await response.text();
      return JSON.stringify({
        status: response.status,
        redirected: response.redirected,
        url: response.url,
        claim: response.headers.get("x-ig-set-www-claim") || "",
        body: text
      });
    } catch (e) {
      return JSON.stringify({ error: (e && e.name === "AbortError") ? "timeout" : String((e && e.message) || e) });
    } finally {
      clearTimeout(timer);
    }
    """#

    /// Finds the server-rendered config objects in the page's inline scripts.
    static let contextScript = #"""
    const names = ["PolarisViewer", "DTSGInitialData", "DTSGInitData", "LSD", "CurrentUserInitialData", "SiteData", "InstagramWebPushInfo"];
    let html = "";
    for (const script of document.scripts) {
      const text = script.textContent;
      if (text && text.length) html += text + "\n";
    }
    function objectAfter(marker) {
      const at = html.indexOf(marker);
      if (at < 0) return null;
      const start = html.indexOf("{", at + marker.length);
      if (start < 0 || start - (at + marker.length) > 4) return null;
      let depth = 0, inString = false, escaped = false;
      for (let i = start; i < html.length; i++) {
        const c = html[i];
        if (inString) {
          if (escaped) escaped = false;
          else if (c === "\\") escaped = true;
          else if (c === "\"") inString = false;
          continue;
        }
        if (c === "\"") inString = true;
        else if (c === "{") depth++;
        else if (c === "}") { depth--; if (depth === 0) return html.slice(start, i + 1); }
      }
      return null;
    }
    const blocks = {};
    for (const name of names) {
      const raw = objectAfter("\"" + name + "\",[],");
      if (raw) blocks[name] = raw;
    }
    return JSON.stringify({ href: location.href, blocks });
    """#

    /// Asks the page's own module system for the same values (only works once they are loaded).
    static let pageWorldScript = #"""
    const page = {};
    try {
      if (typeof require === "function") {
        try { page.dtsg = require("DTSGInitialData").token; } catch (e) {}
        try { page.lsd = require("LSD").token; } catch (e) {}
        try { const v = require("PolarisViewer"); if (v && v.data) page.viewer = { id: v.id, data: { id: v.data.id, username: v.data.username, full_name: v.data.full_name, profile_pic_url: v.data.profile_pic_url, fbid: v.data.fbid } }; } catch (e) {}
        try { page.docID = require("PolarisProfileSavedTabContentQuery$Parameters").params.id; } catch (e) {}
      }
    } catch (e) {}
    return JSON.stringify({ page });
    """#
}

extension WebSession: WKHTTPCookieStoreObserver {
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.refreshFromCookies() }
    }
}

/// Bridges the core's transport protocol to the web session.
final class WebViewTransport: InstagramTransport, @unchecked Sendable {
    private weak var session: WebSession?

    init(session: WebSession) {
        self.session = session
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        guard let session = await MainActor.run(body: { self.session }) else { throw TransportError.notReady("The app is closing.") }
        return try await session.send(request)
    }

    func pageContext(refresh: Bool) async throws -> PageContext {
        guard let session = await MainActor.run(body: { self.session }) else { throw TransportError.notReady("The app is closing.") }
        return try await session.pageContext(refresh: refresh)
    }
}

/// Resolves when a web view finishes loading its main document.
@MainActor
final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var token = 0
    var onTerminate: (() -> Void)?

    func load(_ request: URLRequest, in view: WKWebView, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation?.resume(throwing: CancellationError())
            self.token += 1
            let token = self.token
            self.continuation = continuation
            view.load(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.token == token, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume(throwing: TransportError.timedOut)
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        pending.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        finish(.failure(TransportError.network(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        finish(.failure(TransportError.network(error.localizedDescription)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(TransportError.network("The web page stopped unexpectedly.")))
        onTerminate?()
    }
}

/// A flag that can be claimed once (used on the main thread only).
final class Once {
    private var done = false
    func claim() -> Bool {
        if done { return false }
        done = true
        return true
    }
}
