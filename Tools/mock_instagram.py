#!/usr/bin/env python3
"""A small stand-in for Instagram's web origin, for testing Savebox end to end.

It mimics what matters to Savebox, as observed on the real site in December 2026:
  * a login page that sets `sessionid` (HttpOnly), `ds_user_id` and `csrftoken` cookies;
  * a signed-in home page whose inline scripts carry PolarisViewer / DTSGInitialData / LSD;
  * REST saved feeds (/api/v1/feed/saved/posts/, /api/v1/feed/collection/{id}/posts/) with
    opaque `next_max_id` cursors containing + / = (so bad URL encoding breaks paging);
  * the GraphQL collections query (POST /api/graphql, `for (;;);` prefix, doc_id + fb_dtsg checked);
  * retired routes: /api/v1/collections/list/ answers 404 HTML, users/{id}/info answers 429;
  * signed CDN-style media URLs that expire (403 "URL signature expired") and a deleted post;
  * "Log in with Facebook" built the way Meta's popup flows work: the button fetches /oidc/state/
    first and only then opens the Facebook window (so the popup has no fresh click behind it),
    the "Facebook" page lives on another origin (localhost instead of 127.0.0.1) and answers
    through window.opener, and the page asks confirm() before going in.

Nothing here talks to the real Instagram. Usage:
  python3 -I mock_instagram.py --port 8765 [--auto-login [password|facebook]] [--video sample.mp4] [--cache DIR]
  GET /__auto?mode=password|facebook|off switches how the login page signs itself in.
"""

import argparse
import base64
import hashlib
import json
import os
import random
import secrets
import shutil
import struct
import subprocess
import sys
import threading
import time
import zlib
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlsplit

APP_ID = "936619743392459"
DOC_ID = "27584326974521636"
DTSG = "NAf+mock/DTSG=:42"
LSD = "mockLSDtoken"
USER_ID = "4242"
USERNAME = "mock.saver"
SESSION = "mock-session-" + hashlib.sha1(b"savebox").hexdigest()[:16]

AUTHORS = ["studio.lumen", "trail.notes", "slow.kitchen", "paper.and.ink", "north.light",
           "city.lines", "green.table", "field.records"]
CAPTIONS = [
    "Morning light over the hills ☀️\nShot on film.",
    "Three-ingredient pasta. Recipe in the comments 🍝",
    "Studio corner, rearranged again.",
    "Saving this for the next trip ✈️ #travel",
    "Type specimen: a quiet grotesque.",
    "",
    "Notes from the market — peaches are back 🍑",
    "Long exposure, 30s, f/11.",
]

state = {
    "requests": {},
    "problems": [],
    "first_media_hits": set(),
    "oidc_states": set(),
    "logins": {"password": 0, "facebook": 0},
    "lock": threading.Lock(),
}


def note(kind):
    with state["lock"]:
        state["requests"][kind] = state["requests"].get(kind, 0) + 1


def problem(text):
    with state["lock"]:
        state["problems"].append(text)


# ---------------------------------------------------------------- data set

def build_dataset(seed=7):
    rng = random.Random(seed)
    posts = []
    for i in range(46):
        pk = str(3900000000000000000 + i * 7919)
        code = "C" + base64.urlsafe_b64encode(hashlib.sha1(pk.encode()).digest()[:8]).decode().rstrip("=")
        roll = rng.random()
        if i == 3:
            kind = "carousel_video"
        elif roll < 0.55:
            kind = "image"
        elif roll < 0.8:
            kind = "carousel"
        else:
            kind = "video"
        count = rng.randint(2, 4) if kind.startswith("carousel") else 1
        posts.append({
            "pk": pk, "code": code, "kind": kind, "count": count,
            "author": AUTHORS[i % len(AUTHORS)],
            "caption": CAPTIONS[i % len(CAPTIONS)],
            "taken_at": 1767225600 + i * 86400 * 3,   # from 2026-01-01
            "portrait": i % 5 == 0,
            "hue": (i * 37) % 360,
        })
    collections = [
        {"id": "17890000000000001", "name": "Recipes", "members": [1, 2, 6, 9, 14, 18, 22, 27, 31, 40]},
        {"id": "17890000000000002", "name": "Travel / 2026", "members": [0, 3, 4, 9, 11, 15, 19, 23, 28, 33, 37, 44]},
        {"id": "17890000000000003", "name": "Design: Inspiration", "members": [5, 7, 12, 16, 21, 29, 35, 41]},
        {"id": "17890000000000004", "name": "Empty one", "members": []},
    ]
    for post in posts:
        post["collections"] = [c["id"] for c in collections if posts.index(post) in c["members"]]
    # Post 9 (in two collections) has an expired first link; post 22 was deleted on Instagram.
    expired = posts[9]["pk"]
    deleted = posts[22]["pk"]
    return posts, collections, expired, deleted


POSTS, COLLECTIONS, EXPIRED_PK, DELETED_PK = build_dataset()
BY_PK = {p["pk"]: p for p in POSTS}


# ---------------------------------------------------------------- media

def png(width, height, hue, accent):
    def rgb(h, s, v):
        h = (h % 360) / 60.0
        c = v * s
        x = c * (1 - abs(h % 2 - 1))
        r, g, b = [(c, x, 0), (x, c, 0), (0, c, x), (0, x, c), (x, 0, c), (c, 0, x)][int(h) % 6]
        m = v - c
        return bytes([int((r + m) * 255), int((g + m) * 255), int((b + m) * 255)])

    rows = []
    box = (width // 4, height // 4, 3 * width // 4, 3 * height // 4)
    for y in range(height):
        base = rgb(hue + y * 40 / height, 0.55, 0.92 - 0.35 * y / height)
        if box[1] <= y < box[3]:
            mid = rgb(hue + 180 + accent, 0.6, 0.95)
            row = base * box[0] + mid * (box[2] - box[0]) + base * (width - box[2])
        else:
            row = base * width
        rows.append(b"\x00" + row)
    raw = zlib.compress(b"".join(rows), 6)

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", raw) + chunk(b"IEND", b""))


class Media:
    def __init__(self, cache, video_path):
        self.cache = cache
        self.video = open(video_path, "rb").read() if video_path and os.path.exists(video_path) else None
        self.ext = "jpg"
        os.makedirs(cache, exist_ok=True)

    def image(self, name, portrait, hue, accent):
        jpg = os.path.join(self.cache, name + ".jpg")
        if os.path.exists(jpg):
            return open(jpg, "rb").read(), "image/jpeg"
        data = png(640, 800 if portrait else 640, hue, accent)
        source = os.path.join(self.cache, name + ".png")
        with open(source, "wb") as f:
            f.write(data)
        if shutil.which("sips"):
            subprocess.run(["sips", "-s", "format", "jpeg", source, "--out", jpg],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if os.path.exists(jpg):
            return open(jpg, "rb").read(), "image/jpeg"
        self.ext = "png"
        return data, "image/png"

    def video_bytes(self):
        if self.video:
            return self.video, "video/mp4"
        return b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 4000, "video/mp4"


# ---------------------------------------------------------------- JSON shapes

def media_url(base, pk, index, kind, stamp):
    sig = hashlib.sha1(f"{pk}:{index}:{stamp}".encode()).hexdigest()[:12]
    ext = "mp4" if kind == "video" else "jpg"
    return f"{base}/cdn/{pk}_{index}.{ext}?oe={stamp}&oh={sig}"


def child_kinds(post):
    if post["kind"] == "video":
        return ["video"]
    if post["kind"] == "image":
        return ["image"]
    kinds = ["image"] * post["count"]
    if post["kind"] == "carousel_video":
        kinds[1] = "video"
    return kinds


def media_json(base, post, fresh=False):
    stamp = "fresh" if fresh else ("stale" if post["pk"] == EXPIRED_PK else "live")
    if post["pk"] == DELETED_PK:
        stamp = "gone"
    width, height = (640, 800) if post["portrait"] else (640, 640)

    def item(pk, index, kind):
        obj = {
            "id": f"{pk}_{USER_ID}",
            "pk": pk,
            "media_type": 2 if kind == "video" else 1,
            "original_width": width, "original_height": height,
            "image_versions2": {"candidates": [
                {"url": media_url(base, post["pk"], index, "image", stamp), "width": width, "height": height},
                {"url": media_url(base, post["pk"], index, "image", stamp) + "&s=150", "width": 150, "height": 150},
            ]},
        }
        if kind == "video":
            # The web sometimes leaves out video dimensions.
            obj["video_versions"] = [
                {"type": 101, "url": media_url(base, post["pk"], index, "video", stamp)},
                {"type": 102, "url": media_url(base, post["pk"], index, "video", stamp) + "&q=low", "width": 240, "height": 426},
            ]
            obj["video_duration"] = 2.0
        return obj

    kinds = child_kinds(post)
    if len(kinds) == 1:
        obj = item(post["pk"], 1, kinds[0])
        obj["product_type"] = "clips" if kinds[0] == "video" else "feed"
    else:
        obj = {"id": f"{post['pk']}_{USER_ID}", "pk": post["pk"], "media_type": 8, "product_type": "carousel_container",
               "carousel_media_count": len(kinds),
               "carousel_media": [item(str(int(post["pk"]) + 100 + n), n + 1, k) for n, k in enumerate(kinds)]}
    obj.update({
        "code": post["code"],
        "taken_at": post["taken_at"],
        "user": {"pk": str(1000 + AUTHORS.index(post["author"])), "username": post["author"],
                 "full_name": post["author"].replace(".", " ").title()},
        "caption": {"text": post["caption"], "pk": "1"} if post["caption"] else None,
        "like_count": 100 + int(post["pk"]) % 900,
        "saved_collection_ids": post["collections"],
        "has_liked": False,
    })
    if int(post["pk"]) % 3 == 0:
        obj["location"] = {"pk": 99, "name": "Lisbon, Portugal"}
    return obj


CURSORS = {}


def cursor_for(scope, offset):
    token = "QVFE" + base64.b64encode(f"{scope}:{offset}".encode()).decode() + "+/x=="
    CURSORS[token] = (scope, offset)
    return token


def feed(base, scope, pks, max_id, page=7):
    offset = 0
    if max_id:
        found = CURSORS.get(max_id)
        if not found or found[0] != scope:
            problem(f"bad cursor for {scope}: {max_id!r}")
            return 400, {"message": "Invalid max_id", "status": "fail"}
        offset = found[1]
    chunk = pks[offset:offset + page]
    more = offset + page < len(pks)
    body = {
        "num_results": len(chunk),
        "more_available": more,
        "items": [{"media": media_json(base, BY_PK[pk])} for pk in chunk],
        "auto_load_more_enabled": True,
        "status": "ok",
    }
    if more:
        body["next_max_id"] = cursor_for(scope, offset + page)
    return 200, body


# ---------------------------------------------------------------- HTTP

LOGIN_PAGE = """<!DOCTYPE html><html><head><meta charset="utf-8"><title>Instagram (test)</title>
<style>body{font:15px -apple-system,sans-serif;background:#fafafa;display:flex;justify-content:center;padding-top:60px}
form{background:#fff;border:1px solid #dbdbdb;padding:36px 40px;width:300px;display:flex;flex-direction:column;gap:8px}
h1{font:italic 600 30px Georgia,serif;text-align:center;margin:0 0 20px}input{padding:9px;border:1px solid #dbdbdb;border-radius:3px;background:#fafafa}
button{margin-top:10px;padding:8px;border:0;border-radius:8px;background:#4a5df9;color:#fff;font-weight:600}
p{color:#8e8e8e;font-size:12px;text-align:center}</style></head>
<body><form id="login_form" method="post" action="/accounts/login/ajax/">
<h1>Instagram</h1><p>Local test server — not the real Instagram</p>
<input name="email" placeholder="Phone number, username or email" autocomplete="username">
<input name="pass" type="password" placeholder="Password" autocomplete="current-password">
<button type="submit">Log in</button>
<button type="button" id="fb_login">Log in with Facebook</button><p id="msg"></p></form>
<script>__FACEBOOK__</script><script>__AUTO__</script></body></html>"""

FACEBOOK_SCRIPT = """document.getElementById('fb_login').addEventListener('click', async function () {
  var r = await fetch('/oidc/state/', {method: 'POST'});
  var state = (await r.json()).state;
  var fbHost = location.hostname === '127.0.0.1' ? 'localhost' : '127.0.0.1';
  var url = location.protocol + '//' + fbHost + ':' + location.port + '/fb/dialog?state=' + encodeURIComponent(state)
    + '&return_origin=' + encodeURIComponent(location.origin);
  if (!window.open(url, 'fb_login', 'width=480,height=600'))
    document.getElementById('msg').textContent = 'The Facebook window was blocked.';
});
window.addEventListener('message', async function (e) {
  if (!e.data || e.data.type !== 'fb_code') return;
  var r = await fetch('/oidc/verifystate/', {method: 'POST', headers: {'Content-Type': 'application/x-www-form-urlencoded'},
    body: 'code=' + encodeURIComponent(e.data.code) + '&state=' + encodeURIComponent(e.data.state)});
  var data = await r.json();
  if (data.is_csrf_verified && data.authenticated && confirm('Continue as @mock.saver?')) location.href = '/';
  else document.getElementById('msg').textContent = 'Facebook login did not finish.';
});"""

FACEBOOK_DIALOG = """<!DOCTYPE html><html><head><meta charset="utf-8"><title>Facebook (test)</title>
<style>body{font:15px -apple-system,sans-serif;text-align:center;padding-top:60px}
button{padding:9px 16px;border:0;border-radius:6px;background:#1877f2;color:#fff;font-weight:600}</style></head>
<body><h1>facebook</h1><p>Local test server — not the real Facebook</p>
<button id="go">Continue as Mock Saver</button><p id="msg"></p>
<script>var q = new URLSearchParams(location.search);
document.getElementById('go').onclick = function () {
  if (!window.opener) { document.getElementById('msg').textContent = 'The Instagram window that opened this login is gone.'; return; }
  window.opener.postMessage({type: 'fb_code', code: 'mock-fb-code', state: q.get('state')}, q.get('return_origin'));
  window.close();
};</script><script>__AUTO__</script></body></html>"""

AUTO_FACEBOOK_SCRIPT = "setTimeout(function(){document.getElementById('fb_login').click();}, 2500);"
AUTO_FACEBOOK_DIALOG_SCRIPT = "setTimeout(function(){document.getElementById('go').click();}, 1000);"

AUTO_SCRIPT = """setTimeout(function(){var f=document.getElementById('login_form');
f.email.value='test-account';f.pass.value='not-a-real-password';f.submit();}, 2500);"""


class Handler(BaseHTTPRequestHandler):
    server_version = "MockInstagram/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        if self.server.verbose:
            sys.stderr.write("%s\n" % (fmt % args))

    # helpers
    @property
    def base(self):
        return f"http://{self.headers.get('Host')}"

    def cookies(self):
        jar = SimpleCookie()
        try:
            jar.load(self.headers.get("Cookie", ""))
        except Exception:
            pass
        return {k: v.value for k, v in jar.items()}

    def session_cookies(self):
        return [
            ("Set-Cookie", f"sessionid={SESSION}; Path=/; Max-Age=31536000; HttpOnly"),
            ("Set-Cookie", f"ds_user_id={USER_ID}; Path=/; Max-Age=7776000"),
            ("Set-Cookie", "csrftoken=mockcsrf456; Path=/; Max-Age=31536000"),
        ]

    def signed_in(self):
        return self.cookies().get("sessionid") == SESSION

    def send(self, status, body=b"", ctype="text/html; charset=utf-8", headers=()):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def json(self, status, obj, prefix="", headers=()):
        self.send(status, prefix + json.dumps(obj), "application/json; charset=utf-8", headers)

    def redirect(self, location, headers=()):
        self.send(302, b"", headers=[("Location", location)] + list(headers))

    def check_api_headers(self):
        cookies = self.cookies()
        missing = []
        if self.headers.get("X-IG-App-ID") != APP_ID:
            missing.append("X-IG-App-ID")
        if not cookies.get("csrftoken") or self.headers.get("X-CSRFToken") != cookies.get("csrftoken"):
            missing.append("X-CSRFToken")
        if self.headers.get("X-Requested-With") != "XMLHttpRequest":
            missing.append("X-Requested-With")
        if not self.headers.get("X-IG-WWW-Claim"):
            missing.append("X-IG-WWW-Claim")
        if missing:
            problem(f"{self.command} {self.path}: missing {', '.join(missing)}")
            return False
        return True

    # routes
    def do_GET(self):
        url = urlsplit(self.path)
        path = url.path
        query = parse_qs(url.query, keep_blank_values=True)
        note("GET " + (path if not path.startswith(("/cdn/", "/api/v1/feed/collection/", "/api/v1/media/")) else path.split("/")[1] + "/" + path.split("/")[2] + "/…"))

        if path == "/robots.txt":
            return self.send(200, "User-agent: *\nDisallow: /\n", "text/plain")
        if path in ("/accounts/login/", "/accounts/login"):
            auto = {"password": AUTO_SCRIPT, "facebook": AUTO_FACEBOOK_SCRIPT}.get(self.server.auto_login, "")
            page = LOGIN_PAGE.replace("__FACEBOOK__", FACEBOOK_SCRIPT).replace("__AUTO__", auto)
            return self.send(200, page, headers=[("Set-Cookie", "csrftoken=mockcsrf123; Path=/; Max-Age=31536000")])
        if path == "/":
            if not self.signed_in():
                return self.redirect("/accounts/login/")
            return self.send(200, self.home_page())
        if path == "/fb/dialog":
            auto = AUTO_FACEBOOK_DIALOG_SCRIPT if self.server.auto_login == "facebook" else ""
            return self.send(200, FACEBOOK_DIALOG.replace("__AUTO__", auto))
        if path == "/__auto":
            self.server.auto_login = (query.get("mode") or ["off"])[0]
            return self.json(200, {"auto_login": self.server.auto_login})
        if path == "/__stats":
            with state["lock"]:
                return self.json(200, {"requests": state["requests"], "problems": state["problems"], "logins": state["logins"]})
        if path == "/__expected":
            return self.json(200, self.expected())
        if path.startswith("/cdn/"):
            return self.media(path, query)

        if path.startswith("/api/"):
            if not self.signed_in():
                if path.startswith("/api/v1/media/"):
                    return self.json(401, {"message": "Please wait a few minutes before you try again.", "require_login": True, "status": "fail"})
                return self.redirect("/accounts/login/?next=" + quote(self.path, safe=""))
            if not self.check_api_headers():
                return self.json(400, {"message": "CSRF token missing or incorrect", "status": "fail"})
            claim = [("x-ig-set-www-claim", "hmac.mock-claim")]
            if path == "/api/v1/feed/saved/posts/":
                if "count" in query:
                    problem("saved feed was sent count=, which the web client never sends")
                status, body = feed(self.base, "saved", [p["pk"] for p in POSTS][::-1], (query.get("max_id") or [None])[0])
                return self.json(status, body, headers=claim)
            if path.startswith("/api/v1/feed/collection/"):
                parts = path.strip("/").split("/")
                cid = parts[4]
                collection = next((c for c in COLLECTIONS if c["id"] == cid), None)
                if collection is None:
                    return self.json(404, {"message": "Not found", "status": "fail"})
                if parts[-1] == "all":
                    return self.json(200, {"save_media_response": {"collection_id": cid, "collection_name": collection["name"], "items": []}, "status": "ok"})
                if "max_id" not in query:
                    problem("collection feed called without max_id")
                pks = [POSTS[i]["pk"] for i in collection["members"]][::-1]
                status, body = feed(self.base, cid, pks, query.get("max_id", [""])[0] or None, page=5)
                return self.json(status, body, headers=claim)
            if path.startswith("/api/v1/media/") and path.endswith("/info/"):
                pk = path.split("/")[4]
                if pk == DELETED_PK or pk not in BY_PK:
                    return self.json(400, {"message": "Media not found or unavailable", "status": "fail"})
                return self.json(200, {"items": [media_json(self.base, BY_PK[pk], fresh=True)], "num_results": 1, "status": "ok"})
            if path == "/api/v1/collections/list/":
                return self.send(404, "<!DOCTYPE html><html><body>PolarisErrorRoot</body></html>")
            if path.startswith("/api/v1/users/"):
                return self.json(429, {"message": "Please wait a few minutes before you try again.", "status": "fail"})
            return self.send(404, "<!DOCTYPE html><html><body>Page Not Found</body></html>")
        return self.send(404, "<!DOCTYPE html><html><body>Page Not Found</body></html>")

    def do_POST(self):
        url = urlsplit(self.path)
        length = int(self.headers.get("Content-Length") or 0)
        form = parse_qs(self.rfile.read(length).decode(), keep_blank_values=True)
        note("POST " + url.path)
        if url.path in ("/accounts/login/ajax/", "/accounts/login/"):
            with state["lock"]:
                state["logins"]["password"] += 1
            return self.redirect("/", headers=self.session_cookies())
        if url.path == "/oidc/state/":
            token = secrets.token_urlsafe(24)
            with state["lock"]:
                state["oidc_states"].add(token)
            return self.json(200, {"state": token, "status": "ok"})
        if url.path == "/oidc/verifystate/":
            field = lambda name: (form.get(name) or [""])[0]
            with state["lock"]:
                verified = field("state") in state["oidc_states"]
                state["oidc_states"].discard(field("state"))
                if verified and field("code") == "mock-fb-code":
                    state["logins"]["facebook"] += 1
                    return self.json(200, {"is_csrf_verified": True, "authenticated": True, "id_token": "mock", "access_token": "mock"},
                                     headers=self.session_cookies())
            return self.json(200, {"is_csrf_verified": verified, "authenticated": False, "id_token": None, "access_token": None})
        if not self.signed_in():
            return self.json(200, {"error": 1357001, "errorSummary": "Please log in to continue."}, prefix="for (;;);")
        if url.path == "/api/v1/web/accounts/logout/ajax/":
            return self.json(200, {"status": "ok"}, headers=[("Set-Cookie", "sessionid=; Path=/; Max-Age=0")])
        if url.path == "/api/graphql":
            if not self.check_api_headers():
                return self.json(200, {"error": 1357004, "errorSummary": "Sorry, something went wrong"}, prefix="for (;;);")
            field = lambda name: (form.get(name) or [""])[0]
            if field("fb_dtsg") != DTSG:
                problem(f"graphql fb_dtsg mismatch: {field('fb_dtsg')!r}")
                return self.json(200, {"error": 1357004, "errorSummary": "Sorry, something went wrong"}, prefix="for (;;);")
            if field("doc_id") != DOC_ID or field("fb_api_req_friendly_name") != "PolarisProfileSavedTabContentQuery":
                problem("graphql doc_id or friendly name mismatch")
                return self.json(200, {"errors": [{"message": "Unknown query"}]}, prefix="for (;;);")
            if self.headers.get("X-FB-Friendly-Name") != "PolarisProfileSavedTabContentQuery":
                problem("graphql X-FB-Friendly-Name missing")
            expected_jazoest = "2" + str(sum(ord(c) for c in DTSG))
            if field("jazoest") != expected_jazoest:
                problem(f"graphql jazoest {field('jazoest')!r} != {expected_jazoest!r}")
            variables = json.loads(field("variables") or "{}")
            return self.json(200, self.collections_page(variables), prefix="for (;;);")
        return self.json(404, {"message": "Not found", "status": "fail"})

    do_HEAD = do_GET

    # pages
    def home_page(self):
        define = [
            ["PolarisViewer", [], {"id": USER_ID, "data": {"id": USER_ID, "username": USERNAME, "full_name": "Mock Saver",
                                                          "fbid": "17841400000004242", "profile_pic_url": self.base + "/cdn/avatar.jpg"}}, 7290],
            ["DTSGInitialData", [], {"token": DTSG}, 258],
            ["LSD", [], {"token": LSD}, 323],
            ["CurrentUserInitialData", [], {"ACCOUNT_ID": "17841400000004242", "USER_ID": "0", "NAME": "Mock Saver"}, 270],
            ["SiteData", [], {"client_revision": 1058777364, "server_revision": 1058777364}, 317],
        ]
        payload = json.dumps({"require": [["ScheduledServerJS", "handle", None, [{"define": define}]]]}, separators=(",", ":"))
        return ("<!DOCTYPE html><html><head><meta charset='utf-8'><title>Instagram (test)</title>"
                f"<script type=\"application/json\" data-sjs>{payload}</script></head>"
                "<body><main>Signed in to the local test server.</main></body></html>")

    def collections_page(self, variables):
        first = min(int(variables.get("first") or 12), 3)   # small pages, to exercise paging
        types = variables.get("collection_types") or []
        nodes = [{"__typename": "IGAllMediaAutoCollection", "collection_id": "ALL_MEDIA_AUTO_COLLECTION",
                  "collection_name": "All posts", "collection_media_count": len(POSTS),
                  "cover_media_list": [{"id": "x", "image_versions2": {"candidates": [{"url": self.base + "/cdn/cover.jpg"}]}}],
                  "id": "all"}]
        if "AUDIO_AUTO_COLLECTION" in types:
            nodes.append({"__typename": "XDTAudioAutoCollection", "collection_id": "AUDIO_AUTO_COLLECTION",
                          "collection_name": "Audio", "cover_audio_list": [], "id": "audio"})
        for c in COLLECTIONS:
            nodes.append({"__typename": "MediaCollection", "collection_id": c["id"], "collection_name": c["name"],
                          "collection_media_count": len(c["members"]), "cover_media": None, "id": c["id"]})
        start = int(variables.get("after") or 0)
        page = nodes[start:start + first]
        has_next = start + first < len(nodes)
        return {"data": {"viewer": {"collections_unified_with_auto_collections": {
            "edges": [{"node": n, "cursor": str(start + i + 1)} for i, n in enumerate(page)],
            "page_info": {"end_cursor": str(start + first) if has_next else None, "has_next_page": has_next},
        }}}, "extensions": {"is_final": True}}

    def media(self, path, query):
        name = path[len("/cdn/"):]
        stamp = (query.get("oe") or [""])[0]
        if name.startswith(("avatar", "cover")):
            data, ctype = self.server.media.image(name.split(".")[0], False, 200, 0)
            return self.send(200, data, ctype)
        stem, ext = name.rsplit(".", 1)
        pk, index = stem.rsplit("_", 1)
        if stamp in ("stale", "gone"):
            return self.send(403, "URL signature expired", "text/plain")
        post = BY_PK.get(pk)
        if not post:
            return self.send(404, "Not found", "text/plain")
        if ext == "mp4":
            data, ctype = self.server.media.video_bytes()
        else:
            data, ctype = self.server.media.image(f"{pk}_{index}", post["portrait"], post["hue"], int(index) * 40)
        time.sleep(self.server.delay)
        return self.send(200, data, ctype)

    def expected(self):
        def files(post):
            kinds = child_kinds(post)
            names = []
            for n, kind in enumerate(kinds, start=1):
                ext = "mp4" if kind == "video" else self.server.media.ext
                suffix = f"_{n}" if len(kinds) > 1 else ""
                names.append(f"{post['author']}_{post['code']}{suffix}.{ext}")
            return names

        result = {"username": USERNAME, "collections": {}, "unavailable": [DELETED_PK]}
        result["collections"]["ALL_MEDIA_AUTO_COLLECTION"] = {
            "name": "All Posts", "posts": len(POSTS),
            "files": sorted(f for p in POSTS if p["pk"] != DELETED_PK for f in files(p))}
        for c in COLLECTIONS:
            members = [POSTS[i] for i in c["members"]]
            result["collections"][c["id"]] = {
                "name": c["name"], "posts": len(members),
                "files": sorted(f for p in members if p["pk"] != DELETED_PK for f in files(p))}
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--auto-login", nargs="?", const="password", default="off", choices=["off", "password", "facebook"],
                        help="the login page signs itself in after 2.5 s, with the password form or through Facebook")
    parser.add_argument("--video", help="an .mp4 file served for every video")
    parser.add_argument("--cache", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".mock-cache"))
    parser.add_argument("--delay", type=float, default=0.05, help="seconds to wait before serving each media file")
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.auto_login = args.auto_login
    server.media = Media(args.cache, args.video)
    server.delay = args.delay
    server.verbose = args.verbose
    print(f"mock instagram listening on http://127.0.0.1:{server.server_address[1]}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
