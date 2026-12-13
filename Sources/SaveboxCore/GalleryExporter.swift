import Foundation

/// Writes a self-contained offline viewer next to the backup: `Open Gallery.html` plus a data
/// file. It needs no app and no internet connection — any browser can open it straight from disk.
public enum GalleryExporter {
    public static func write(manifest: LibraryManifest, to root: URL) throws {
        let dataFolder = root.appendingPathComponent(LibraryNaming.dataFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)

        let script = "window.SAVEBOX_DATA = " + dataJSON(manifest) + ";\n"
        try Data(script.utf8).write(to: dataFolder.appendingPathComponent("gallery-data.js"), options: .atomic)
        try Data(page.utf8).write(to: root.appendingPathComponent(LibraryNaming.galleryFile), options: .atomic)
    }

    /// The gallery's data as a JSON literal that is safe to embed in a `<script>` file.
    static func dataJSON(_ manifest: LibraryManifest) -> String {
        var posts: [String: Any] = [:]
        for (id, record) in manifest.posts {
            var entry: [String: Any] = [
                "u": record.post.username,
                "f": record.files.sorted { $0.index < $1.index }.map { ["n": $0.fileName, "k": $0.kind == .video ? "v" : "i"] },
            ]
            if let name = record.post.fullName { entry["n"] = name }
            if let caption = record.post.caption { entry["c"] = caption }
            if let taken = record.post.takenAt { entry["t"] = Int(taken.timeIntervalSince1970) }
            if let link = record.post.permalink { entry["l"] = link.absoluteString }
            if let likes = record.post.likeCount { entry["k"] = likes }
            if let place = record.post.locationName { entry["p"] = place }
            if let reason = record.unavailableReason { entry["x"] = reason }
            posts[id] = entry
        }
        let collections: [[String: Any]] = manifest.collections.map { collection in
            [
                "id": collection.id,
                "name": collection.kind == .allPosts ? "All Posts" : collection.name,
                "folder": collection.folderName,
                "posts": collection.postIDs,
                "removed": collection.removedPostIDs,
            ]
        }
        let root: [String: Any] = [
            "account": ["username": manifest.account.username, "name": manifest.account.fullName ?? ""],
            "updated": Int(manifest.updatedAt.timeIntervalSince1970),
            "collections": collections,
            "posts": posts,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
              var json = String(data: data, encoding: .utf8) else { return "{}" }
        // Keep the literal inert inside a script: no closing tags, no raw line separators.
        json = json.replacingOccurrences(of: "</", with: "<\\/")
        json = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
        json = json.replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return json
    }

    static let page = #"""
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Saved posts</title>
<style>
  :root {
    color-scheme: light dark;
    --bg: #f6f5f3; --panel: #ffffff; --ink: #1b1b1f; --muted: #6d6d78; --line: #e4e2de;
    --accent: #2f5fd0; --tile: #e9e7e3;
  }
  @media (prefers-color-scheme: dark) {
    :root { --bg: #151517; --panel: #1e1e22; --ink: #f1f0ee; --muted: #9a99a3; --line: #2d2d33; --accent: #7ea2ff; --tile: #26262b; }
  }
  * { box-sizing: border-box; }
  html, body { height: 100%; }
  body { margin: 0; background: var(--bg); color: var(--ink); font: 14px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; display: flex; }
  nav { width: 250px; flex: none; background: var(--panel); border-right: 1px solid var(--line); overflow-y: auto; padding: 18px 10px; }
  nav h1 { font-size: 15px; margin: 0 8px 2px; }
  nav .sub { color: var(--muted); font-size: 12px; margin: 0 8px 16px; }
  nav button { display: flex; width: 100%; justify-content: space-between; gap: 8px; align-items: baseline; border: 0; background: none; color: inherit; font: inherit; text-align: left; padding: 7px 8px; border-radius: 7px; cursor: pointer; }
  nav button:hover { background: var(--tile); }
  nav button[aria-current="true"] { background: var(--accent); color: #fff; }
  nav button span:first-child { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  nav button .n { font-size: 12px; opacity: .7; font-variant-numeric: tabular-nums; }
  main { flex: 1; min-width: 0; overflow-y: auto; padding: 18px 22px 40px; }
  header { display: flex; align-items: center; gap: 14px; margin-bottom: 16px; }
  header h2 { font-size: 20px; margin: 0; flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  header input { font: inherit; padding: 6px 10px; border-radius: 8px; border: 1px solid var(--line); background: var(--panel); color: inherit; width: 220px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(170px, 1fr)); gap: 10px; }
  .tile { position: relative; aspect-ratio: 1; border-radius: 9px; overflow: hidden; background: var(--tile); cursor: pointer; border: 0; padding: 0; }
  .tile img, .tile video { width: 100%; height: 100%; object-fit: cover; display: block; }
  .tile .badge { position: absolute; top: 7px; right: 7px; background: rgba(0,0,0,.6); color: #fff; font-size: 11px; padding: 2px 6px; border-radius: 20px; }
  .tile .who { position: absolute; left: 0; right: 0; bottom: 0; padding: 18px 8px 6px; color: #fff; font-size: 12px; text-align: left; background: linear-gradient(transparent, rgba(0,0,0,.6)); opacity: 0; transition: opacity .15s; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .tile:hover .who, .tile:focus-visible .who { opacity: 1; }
  .tile.missing { display: flex; align-items: center; justify-content: center; color: var(--muted); font-size: 12px; padding: 10px; text-align: center; cursor: default; }
  .empty { color: var(--muted); padding: 60px 0; text-align: center; }
  dialog { border: 0; padding: 0; background: var(--panel); color: inherit; border-radius: 14px; width: min(1100px, 94vw); height: min(760px, 90vh); overflow: hidden; }
  dialog::backdrop { background: rgba(0,0,0,.7); }
  .viewer { display: flex; height: 100%; }
  .stage { flex: 1; min-width: 0; background: #000; display: flex; align-items: center; justify-content: center; position: relative; }
  .stage img, .stage video { max-width: 100%; max-height: 100%; }
  .stage button { position: absolute; top: 50%; transform: translateY(-50%); border: 0; width: 38px; height: 38px; border-radius: 50%; background: rgba(255,255,255,.85); color: #000; font-size: 18px; cursor: pointer; }
  .stage .prev { left: 12px; } .stage .next { right: 12px; }
  .stage .count { position: absolute; bottom: 12px; left: 50%; transform: translateX(-50%); color: #fff; background: rgba(0,0,0,.55); padding: 2px 9px; border-radius: 20px; font-size: 12px; }
  .info { width: 320px; flex: none; padding: 18px; overflow-y: auto; border-left: 1px solid var(--line); }
  .info h3 { margin: 0; font-size: 15px; }
  .info .meta { color: var(--muted); font-size: 12px; margin: 2px 0 14px; }
  .info p { white-space: pre-wrap; overflow-wrap: anywhere; margin: 0 0 16px; }
  .info a { color: var(--accent); }
  .info .close { float: right; border: 0; background: none; color: var(--muted); font-size: 20px; cursor: pointer; line-height: 1; }
  @media (max-width: 760px) { nav { width: 170px; } .viewer { flex-direction: column; } .info { width: auto; border-left: 0; max-height: 40%; } }
</style>
</head>
<body>
<nav>
  <h1 id="title">Saved posts</h1>
  <div class="sub" id="subtitle"></div>
  <div id="collections"></div>
</nav>
<main>
  <header>
    <h2 id="heading"></h2>
    <input id="search" type="search" placeholder="Search captions and accounts" aria-label="Search">
  </header>
  <div class="grid" id="grid"></div>
  <div class="empty" id="empty" hidden></div>
</main>
<dialog id="viewer">
  <div class="viewer">
    <div class="stage" id="stage"></div>
    <div class="info" id="info"></div>
  </div>
</dialog>
<script src="Savebox%20Data/gallery-data.js"></script>
<script>
(function () {
  var data = window.SAVEBOX_DATA;
  var $ = function (id) { return document.getElementById(id); };
  if (!data) {
    $("heading").textContent = "No backup data found";
    $("empty").hidden = false;
    $("empty").textContent = "Keep this page next to the “Savebox Data” folder.";
    return;
  }
  var current = null, shown = [], viewing = null, slide = 0;

  function el(tag, attrs, text) {
    var node = document.createElement(tag);
    for (var key in attrs || {}) node.setAttribute(key, attrs[key]);
    if (text != null) node.textContent = text;
    return node;
  }
  function path(collection, file) {
    return encodeURIComponent(collection.folder) + "/" + encodeURIComponent(file.n);
  }
  function ids(collection) { return collection.posts.concat(collection.removed || []); }

  $("title").textContent = "@" + data.account.username;
  $("subtitle").textContent = "Saved posts · backed up " + new Date(data.updated * 1000).toLocaleDateString();
  document.title = "Saved posts — @" + data.account.username;

  data.collections.forEach(function (collection) {
    var button = el("button", { type: "button" });
    button.appendChild(el("span", {}, collection.name));
    button.appendChild(el("span", { "class": "n" }, String(ids(collection).length)));
    button.addEventListener("click", function () { select(collection); });
    collection.button = button;
    $("collections").appendChild(button);
  });

  var observer = new IntersectionObserver(function (entries) {
    entries.forEach(function (entry) {
      if (!entry.isIntersecting) return;
      var node = entry.target;
      node.src = node.dataset.src;
      observer.unobserve(node);
    });
  }, { rootMargin: "600px" });

  function select(collection) {
    current = collection;
    data.collections.forEach(function (c) { c.button.setAttribute("aria-current", c === collection ? "true" : "false"); });
    $("heading").textContent = collection.name;
    render();
  }

  function render() {
    var query = $("search").value.trim().toLowerCase();
    var grid = $("grid");
    grid.textContent = "";
    shown = ids(current).filter(function (id) {
      var post = data.posts[id];
      if (!post) return false;
      if (!query) return true;
      return (post.u + " " + (post.n || "") + " " + (post.c || "")).toLowerCase().indexOf(query) >= 0;
    });
    shown.forEach(function (id, index) {
      var post = data.posts[id];
      var first = post.f[0];
      if (!first) {
        grid.appendChild(el("div", { "class": "tile missing" }, post.x || "Not downloaded yet"));
        return;
      }
      var tile = el("button", { "class": "tile", type: "button", "aria-label": "Post by " + post.u });
      var media = first.k === "v"
        ? el("video", { muted: "", preload: "metadata", playsinline: "" })
        : el("img", { alt: "", loading: "lazy", decoding: "async" });
      media.dataset.src = path(current, first) + (first.k === "v" ? "#t=0.1" : "");
      observer.observe(media);
      tile.appendChild(media);
      if (post.f.length > 1) tile.appendChild(el("span", { "class": "badge" }, "1/" + post.f.length));
      else if (first.k === "v") tile.appendChild(el("span", { "class": "badge" }, "Video"));
      tile.appendChild(el("span", { "class": "who" }, "@" + post.u));
      tile.addEventListener("click", function () { open(index); });
      grid.appendChild(tile);
    });
    $("empty").hidden = shown.length > 0;
    $("empty").textContent = query ? "Nothing matches your search." : "This collection is empty.";
  }

  function open(index) {
    viewing = index;
    slide = 0;
    draw();
    if (!$("viewer").open) $("viewer").showModal();
  }

  function draw() {
    var post = data.posts[shown[viewing]];
    var stage = $("stage"), info = $("info");
    stage.textContent = "";
    info.textContent = "";
    var file = post.f[slide];
    if (file) {
      var media = file.k === "v"
        ? el("video", { controls: "", autoplay: "", playsinline: "", src: path(current, file) })
        : el("img", { alt: "", src: path(current, file) });
      stage.appendChild(media);
    }
    var prev = el("button", { "class": "prev", type: "button", "aria-label": "Previous" }, "‹");
    var next = el("button", { "class": "next", type: "button", "aria-label": "Next" }, "›");
    prev.addEventListener("click", function () { step(-1); });
    next.addEventListener("click", function () { step(1); });
    stage.appendChild(prev);
    stage.appendChild(next);
    if (post.f.length > 1) stage.appendChild(el("span", { "class": "count" }, (slide + 1) + " / " + post.f.length));

    var close = el("button", { "class": "close", type: "button", "aria-label": "Close" }, "×");
    close.addEventListener("click", function () { $("viewer").close(); });
    info.appendChild(close);
    info.appendChild(el("h3", {}, "@" + post.u));
    var meta = [];
    if (post.n) meta.push(post.n);
    if (post.t) meta.push(new Date(post.t * 1000).toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" }));
    if (post.p) meta.push(post.p);
    info.appendChild(el("div", { "class": "meta" }, meta.join(" · ")));
    if (post.c) info.appendChild(el("p", {}, post.c));
    if (post.l) {
      var link = el("a", { href: post.l, target: "_blank", rel: "noopener noreferrer" }, "Open on Instagram");
      info.appendChild(link);
    }
  }

  function step(direction) {
    var post = data.posts[shown[viewing]];
    var target = slide + direction;
    if (target >= 0 && target < post.f.length) { slide = target; draw(); return; }
    var index = viewing + direction;
    while (index >= 0 && index < shown.length && !data.posts[shown[index]].f.length) index += direction;
    if (index < 0 || index >= shown.length) return;
    viewing = index;
    slide = direction > 0 ? 0 : data.posts[shown[index]].f.length - 1;
    draw();
  }

  $("viewer").addEventListener("close", function () { $("stage").textContent = ""; });
  $("viewer").addEventListener("click", function (event) { if (event.target === $("viewer")) $("viewer").close(); });
  document.addEventListener("keydown", function (event) {
    if (!$("viewer").open) return;
    if (event.key === "ArrowLeft") step(-1);
    if (event.key === "ArrowRight") step(1);
  });
  $("search").addEventListener("input", render);

  if (data.collections.length) select(data.collections[0]);
  else { $("empty").hidden = false; $("empty").textContent = "Nothing has been backed up yet."; }
})();
</script>
</body>
</html>
"""#
}
