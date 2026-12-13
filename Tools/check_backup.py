#!/usr/bin/env python3
"""Checks a Savebox backup made against mock_instagram.py.

Usage: python3 -I check_backup.py <backup folder> <mock base URL>
Exits non-zero, listing what is wrong, if any expected file is missing or unexpected.
"""
import json
import os
import sys
import urllib.request


def main():
    root, base = sys.argv[1], sys.argv[2].rstrip("/")
    expected = json.load(urllib.request.urlopen(base + "/__expected"))
    stats = json.load(urllib.request.urlopen(base + "/__stats"))
    library = os.path.join(root, expected["username"])
    data = os.path.join(library, "Savebox Data")
    manifest = json.load(open(os.path.join(data, "library.json")))
    folders = {c["id"]: c for c in manifest["collections"]}
    failures = []

    for cid, want in expected["collections"].items():
        record = folders.get(cid)
        if record is None:
            failures.append(f"collection {want['name']!r} is not in library.json")
            continue
        name = record["folderName"]
        if "/" in name or ":" in name:
            failures.append(f"unsafe folder name {name!r}")
        folder = os.path.join(library, name)
        present = sorted(f for f in os.listdir(folder) if not f.startswith(".")) if os.path.isdir(folder) else []
        missing = [f for f in want["files"] if f not in present]
        extra = [f for f in present if f not in want["files"]]
        empty = [f for f in present if os.path.getsize(os.path.join(folder, f)) == 0]
        listed = len(record["postIDs"])
        print(f"  {want['name']!r:24} → {name!r:24} {len(present):3} files (expected {len(want['files'])}), "
              f"{listed} posts listed (expected {want['posts']})")
        if missing:
            failures.append(f"{want['name']}: missing {missing}")
        if extra:
            failures.append(f"{want['name']}: unexpected {extra}")
        if empty:
            failures.append(f"{want['name']}: empty files {empty}")
        if listed != want["posts"]:
            failures.append(f"{want['name']}: {listed} posts listed, expected {want['posts']}")

    for pk in expected["unavailable"]:
        post = manifest["posts"].get(pk)
        if not post or not post.get("unavailableReason"):
            failures.append(f"post {pk} should be marked unavailable")

    raw = os.listdir(os.path.join(data, "posts"))
    total = expected["collections"]["ALL_MEDIA_AUTO_COLLECTION"]["posts"]
    print(f"  metadata files: {len(raw)} (expected {total})")
    if len(raw) != total:
        failures.append(f"{len(raw)} metadata files, expected {total}")
    for name in ("Open Gallery.html",):
        if not os.path.exists(os.path.join(library, name)):
            failures.append(f"{name} was not written")
    if not os.path.exists(os.path.join(data, "gallery-data.js")):
        failures.append("gallery-data.js was not written")
    if not manifest.get("lastBackupAt"):
        failures.append("lastBackupAt was not set")

    print("  requests:", json.dumps(stats["requests"], sort_keys=True))
    for issue in stats["problems"]:
        failures.append("server saw: " + issue)

    if failures:
        print("FAILED")
        for failure in failures:
            print("  -", failure)
        sys.exit(1)
    print("OK")


if __name__ == "__main__":
    main()
