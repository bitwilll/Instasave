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

/// Reports what Instagram answered at each login step (yes/no facts and short messages, never
/// tokens), so a login that ends back on the login page leaves a trail in the log.
final class LoginProbe: NSObject, WKScriptMessageHandler {
    static let name = "saveboxLoginProbe"
    let log: Log

    init(log: Log) {
        self.log = log
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String else { return }
        log.info("Login step: " + String(text.prefix(400)))
    }

    static func script(origin: String) -> String {
        let quotedOrigin = String(data: try! JSONSerialization.data(withJSONObject: [origin]), encoding: .utf8)!
        return """
        (function () {
          var origin = \(quotedOrigin)[0];
          if (location.origin !== origin || !window.webkit || !window.webkit.messageHandlers.\(name)) return;
          var watched = /\\/oidc\\/|login|fxcal|facebook|two_factor|checkpoint|challenge/i;
          var flags = ['authenticated', 'is_csrf_verified', 'two_factor_required', 'spam', 'lock'];
          var texts = ['status', 'error_type', 'message', 'errorSummary', 'error'];
          function short(v) { return String(v).slice(0, 140); }
          function describe(path, status, text) {
            var parts = [path + ' -> ' + status];
            try {
              var body = JSON.parse(String(text).replace(/^for \\(;;\\);/, ''));
              var data = body && body.payload && typeof body.payload === 'object' ? body.payload : body;
              if (!data || typeof data !== 'object') return parts[0];
              flags.forEach(function (k) { if (k in data) parts.push(k + '=' + !!data[k]); });
              if ('id_token' in data) parts.push('id_token=' + (data.id_token ? 'yes' : 'no'));
              if ('access_token' in data) parts.push('access_token=' + (data.access_token ? 'yes' : 'no'));
              if (data.checkpoint_url) parts.push('checkpoint=yes');
              [body, data].forEach(function (o) {
                texts.forEach(function (k) { if (o[k] != null && typeof o[k] !== 'object') parts.push(k + '=' + short(o[k])); });
              });
            } catch (e) {
              parts.push(/^\\s*</.test(text) ? 'a web page' : 'not JSON');
            }
            return parts.filter(function (p, i) { return parts.indexOf(p) === i; }).join(', ');
          }
          function report(url, status, text) {
            try {
              var path = new URL(url, location.href).pathname;
              if (!watched.test(path)) return;
              window.webkit.messageHandlers.\(name).postMessage(describe(path, status, text));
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
              try { text = this.responseType === '' || this.responseType === 'text' ? this.responseText : ''; } catch (e) {}
              report(String(url), this.status, text);
            });
            return originalOpen.apply(this, arguments);
          };
        })();
        """
    }
}
