import Foundation
import WebKit
import SaveboxCore

/// Describes the pages a login passes through, for the log. Only the host and path are kept, plus
/// any error Facebook or Instagram puts in the address. Sign-in codes, states and every other
/// query value are left out.
enum LoginTrail {
    static let errorKeys: Set<String> = ["error", "error_code", "error_reason", "error_description", "error_message"]

    static func describe(_ url: URL?) -> String {
        guard let url else { return "(no address)" }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return "a \(url.scheme ?? "non-web") link"
        }
        var text = (url.host ?? "") + (url.path.isEmpty ? "/" : url.path)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let errors = items.filter { errorKeys.contains($0.name) }.map { "\($0.name)=\(($0.value ?? "").prefix(120))" }
        if !errors.isEmpty { text += " [" + errors.joined(separator: ", ") + "]" }
        if items.contains(where: { $0.name == "code" }) { text += " (with a sign-in code)" }
        return text
    }
}

/// What the login page did, as reported by `LoginProbe`.
enum LoginEvent: Equatable {
    /// Instagram answered a login-related request. `fields` holds only safe summaries: counts,
    /// yes/no, numbers, and short status or error messages, never tokens, names or other text.
    case api(path: String, status: Int, fields: [String: String])
    /// The page changed its address without loading a new page (Instagram's own routing).
    case route(path: String)
}

/// Watches Instagram's login pages from inside the web view: what Instagram answered at each login
/// step, and where the page moved itself. Everything is logged, and passed on so the login window
/// can tell when Instagram gives up after a successful Facebook login.
@MainActor
final class LoginProbe: NSObject, WKScriptMessageHandler {
    nonisolated static let name = "saveboxLoginProbe"
    let log: Log
    var onEvent: ((LoginEvent) -> Void)?

    init(log: Log) {
        self.log = log
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, text.utf8.count < 16_000,
              let event = Self.event(from: Data(text.utf8)) else { return }
        switch event {
        case .route(let path):
            log.info("Login page moved to \(path)")
        case .api(let path, let status, let fields):
            let summary = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
            log.info("Login step: \(path) -> \(status)" + (summary.isEmpty ? "" : ", " + summary))
        }
        onEvent?(event)
    }

    /// Reads one message from the page script. Anything unexpected is ignored.
    nonisolated static func event(from data: Data) -> LoginEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["path"] as? String else { return nil }
        let shortPath = String(path.prefix(200))
        switch object["kind"] as? String {
        case "route":
            return .route(path: shortPath)
        case "api":
            var fields: [String: String] = [:]
            for (key, value) in (object["fields"] as? [String: Any] ?? [:]).prefix(40) {
                fields[String(key.prefix(40))] = String("\(value)".prefix(140))
            }
            return .api(path: shortPath, status: (object["status"] as? NSNumber)?.intValue ?? 0, fields: fields)
        default:
            return nil
        }
    }

    nonisolated static func script(origin: String) -> String {
        let quotedOrigin = String(data: try! JSONSerialization.data(withJSONObject: [origin]), encoding: .utf8)!
        return """
        (function () {
          var origin = \(quotedOrigin)[0];
          if (location.origin !== origin || !window.webkit || !window.webkit.messageHandlers.\(name)) return;
          var handler = window.webkit.messageHandlers.\(name);
          var watched = /\\/oidc\\/|login|fxcal|facebook|fb_|two_factor|checkpoint|challenge|\\/api\\/v1\\/web\\/accounts\\//i;
          // Only these short server messages are kept as text; any other text becomes "yes" or "empty".
          var readable = { status: 1, message: 1, error_type: 1, errorSummary: 1, error: 1 };
          function scrub(text) { return String(text).replace(/@[A-Za-z0-9._]+/g, '@…').slice(0, 140); }
          function summarize(value, key) {
            if (value === null || value === undefined) return 'no';
            if (Array.isArray(value)) return '[' + value.length + ']';
            if (typeof value === 'object') return 'yes';
            if (typeof value === 'boolean' || typeof value === 'number') return String(value);
            if (readable[key]) return scrub(value);
            return value === '' ? 'empty' : 'yes';
          }
          function fields(text) {
            var out = {};
            try {
              var body = JSON.parse(String(text).replace(/^for \\(;;\\);/, ''));
              if (!body || typeof body !== 'object' || Array.isArray(body)) return out;
              var sources = [body];
              ['payload', 'data'].forEach(function (k) {
                if (body[k] && typeof body[k] === 'object' && !Array.isArray(body[k])) sources.push(body[k]);
              });
              sources.forEach(function (o) {
                Object.keys(o).slice(0, 30).forEach(function (k) {
                  if (o === body && sources.indexOf(o[k]) > 0) return;
                  out[k] = summarize(o[k], k);
                });
              });
            } catch (e) {
              out.body = /^\\s*</.test(String(text)) ? 'web page' : 'not JSON';
            }
            return out;
          }
          function post(event) { try { handler.postMessage(JSON.stringify(event)); } catch (e) {} }
          function report(url, status, text) {
            try {
              var path = new URL(url, location.href).pathname;
              if (watched.test(path)) post({ kind: 'api', path: path, status: status, fields: fields(text) });
            } catch (e) {}
          }
          var originalFetch = window.fetch;
          if (originalFetch) {
            window.fetch = function (input) {
              var url = typeof input === 'string' ? input : (input && input.url) || '';
              var result = originalFetch.apply(this, arguments);
              result.then(function (r) { r.clone().text().then(function (t) { report(url, r.status, t); }, function () {}); }, function () {});
              return result;
            };
          }
          var originalOpen = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (method, url) {
            this.addEventListener('load', function () {
              var text = '';
              try {
                if (this.responseType === 'json') text = JSON.stringify(this.response);
                else if (this.responseType === '' || this.responseType === 'text') text = this.responseText;
              } catch (e) {}
              report(String(url), this.status, text);
            });
            return originalOpen.apply(this, arguments);
          };
          // Instagram moves between its own pages without loading a new one; report those moves too.
          var lastPath = location.pathname;
          function moved() {
            if (location.pathname === lastPath) return;
            lastPath = location.pathname;
            post({ kind: 'route', path: lastPath });
          }
          ['pushState', 'replaceState'].forEach(function (name) {
            var original = history[name];
            history[name] = function () { var r = original.apply(this, arguments); moved(); return r; };
          });
          window.addEventListener('popstate', moved);
        })();
        """
    }
}

/// An Instagram account connected to the Facebook account that just signed in.
struct LinkedAccount: Identifiable, Equatable {
    let username: String
    let picture: URL?
    var id: String { username }
}

/// Small scripts run in Instagram's own login page (the page's JavaScript world, where Instagram's
/// modules live). They read and use the state Instagram's code keeps after a Facebook approval;
/// sign-in tokens stay in the page and never reach Savebox.
enum InstagramLoginPage {
    /// Finds Instagram's state store by walking React's data up from a page element to the
    /// store provider.
    private static let findStore = """
        function saveboxFindStore() {
          const nodes = document.querySelectorAll('body *');
          for (let i = 0; i < nodes.length && i < 300; i++) {
            const key = Object.keys(nodes[i]).find(k => k.startsWith('__reactFiber$'));
            if (!key) continue;
            for (let fiber = nodes[i][key], steps = 0; fiber && steps < 500; fiber = fiber.return, steps++) {
              const p = fiber.memoizedProps;
              const store = p && ((p.store && p.store.dispatch && p.store) || (p.value && p.value.store && p.value.store.dispatch && p.value.store));
              if (store && store.getState && store.getState() && store.getState().fb !== undefined) return store;
            }
          }
          return null;
        }
        function saveboxProfiles(fb) {
          const list = (fb.igProfiles && fb.igProfiles.length) ? fb.igProfiles : (fb.igProfile ? [fb.igProfile] : []);
          return list.filter(p => p && typeof (p.username || p.user_name) === 'string');
        }
        """

    /// Returns JSON: `{accounts: [{username, picture}], canLogIn}` or `{error}`.
    static let linkedAccounts = findStore + """
        const store = saveboxFindStore();
        if (!store) return JSON.stringify({ error: 'no store' });
        const accounts = [];
        for (const p of saveboxProfiles(store.getState().fb || {})) {
          const name = p.username || p.user_name;
          if (!/^[A-Za-z0-9._]{1,30}$/.test(name)) continue;
          const pic = p.profile_pic_url || p.profilePicUrl || p.profile_picture_url || null;
          accounts.push({ username: name, picture: typeof pic === 'string' && pic.startsWith('https://') ? pic : null });
        }
        let canLogIn = false;
        try { canLogIn = typeof require('PolarisLoginActionLoginWithFBAccessToken').loginWithFBAccessToken === 'function'; } catch (e) {}
        return JSON.stringify({ accounts: accounts, canLogIn: canLogIn });
        """

    /// Starts Instagram's own "log in with this Facebook-linked account" step for `username`,
    /// exactly as Instagram does when only one account is linked. Returns "started" or a reason.
    static let logIn = findStore + """
        const store = saveboxFindStore();
        if (!store) return 'no store';
        const fb = store.getState().fb || {};
        if (!saveboxProfiles(fb).some(p => (p.username || p.user_name) === username)) return 'unknown account';
        let action;
        try { action = require('PolarisLoginActionLoginWithFBAccessToken').loginWithFBAccessToken; } catch (e) { return 'no login action'; }
        if (typeof action !== 'function') return 'no login action';
        store.dispatch(action({ pageID: 'fbSignupPage', skipped: true, source: 'fbSignupPage' }, username, fb.deletionNonce));
        return 'started';
        """

    static func parseAccounts(_ json: String) -> (accounts: [LinkedAccount], canLogIn: Bool)? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let list = object["accounts"] as? [[String: Any]] else { return nil }
        let accounts = list.prefix(50).compactMap { item -> LinkedAccount? in
            guard let name = item["username"] as? String, !name.isEmpty, name.count <= 30 else { return nil }
            return LinkedAccount(username: name, picture: (item["picture"] as? String).flatMap(URL.init(string:)))
        }
        return (accounts, object["canLogIn"] as? Bool ?? false)
    }
}

/// Explains, in the login window, why a Facebook login did not sign in to Instagram.
struct LoginNotice: Equatable {
    let title: String
    let message: String

    /// Facebook said yes, but Instagram went back to its login page. `lookup` is what Instagram
    /// answered when it looked for the Instagram account connected to that Facebook account.
    static func facebookNotLinked(lookup: (status: Int, fields: [String: String])?) -> LoginNotice {
        var reason = "Instagram didn't finish logging you in with it."
        if let lookup {
            let fields = lookup.fields
            let account = fields["igAccount"] ?? fields["ig_account"]
            let accounts = (fields["igAccounts"] ?? fields["ig_accounts"]).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) }
            if lookup.status >= 400 || fields["status"] == "fail" {
                let detail = fields["message"].map { "“\($0)”" } ?? "error \(lookup.status)"
                reason = "Instagram couldn't look up the Instagram account connected to it (\(detail))."
            } else if let accounts, accounts > 1 {
                reason = "That Facebook account is connected to \(accounts) Instagram accounts, and Instagram's account picker doesn't appear inside apps."
            } else if account == "no", (accounts ?? 0) == 0 {
                reason = "Instagram didn't find an Instagram account connected to that Facebook account."
            }
        }
        return LoginNotice(
            title: "Facebook signed you in, but Instagram didn't",
            message: reason + " If you have another Facebook account, switch to it below. Otherwise log in with your Instagram username and password; “Forgot password?” lets you set one."
        )
    }
}
