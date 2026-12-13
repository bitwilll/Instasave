#!/usr/bin/env python3
"""Checks the Failed to Download records of a test backup.

  check_failed.py <backup folder> <mock base URL> failed <note file>
      one post's files were broken on the mock: it must be on record as failed, with a reason and
      no files, next to the post Instagram deleted; every other Recipes file must be on disk.
  check_failed.py <backup folder> <mock base URL> retried <app log> <note file>
      the failed posts were tried again with the mock healed: the broken post must now be complete
      and no longer failed, only its files were fetched, no folder was listed, and the deleted
      post stays listed. The note file carries the broken post's code from the first stage.
"""
import glob
import json
import os
import sys
import urllib.request


def main():
    root, base, stage = sys.argv[1:4]
    expected = json.load(urllib.request.urlopen(base + "/__expected"))
    library = os.path.join(root, expected["username"])
    posts = {}
    for part in glob.glob(os.path.join(library, "Savebox Data", "index", "posts-*.json")):
        posts.update(json.load(open(part)))
    failed = sorted(pk for pk, p in posts.items() if p.get("downloadFailure"))
    gone = sorted(pk for pk, p in posts.items() if p.get("unavailableReason"))
    recipes = next(c for c in expected["collections"].values() if c["name"] == "Recipes")
    on_disk = sorted(f for f in os.listdir(os.path.join(library, "Recipes")) if not f.startswith("."))
    problems = []

    if stage == "failed":
        broken = expected["broken"]
        if failed != broken:
            problems.append(f"posts on record as failed: {failed}, expected {broken}")
        for pk in broken:
            record = posts.get(pk, {})
            failure = record.get("downloadFailure") or {}
            if not failure.get("reason"):
                problems.append(f"post {pk} has no failure reason")
            if failure.get("attempts") != 1:
                problems.append(f"post {pk}: {failure.get('attempts')} attempts on record, expected 1")
            if record.get("files"):
                problems.append(f"post {pk} has files although its downloads were broken")
        code = posts[broken[0]]["post"]["shortcode"]
        open(sys.argv[4], "w").write(code)
        wanted = [f for f in recipes["files"] if code not in f]
        if on_disk != wanted:
            problems.append(f"Recipes: files differ (missing {sorted(set(wanted) - set(on_disk))}, unexpected {sorted(set(on_disk) - set(wanted))})")
        print(f"   failed: {failed} ({posts[broken[0]]['downloadFailure']['reason']})")
        print(f"   no longer on Instagram: {gone}; Recipes has {len(on_disk)} of {len(recipes['files'])} files")
    else:
        log, note = sys.argv[4:6]
        code = open(note).read().strip()
        wanted_files = len([f for f in recipes["files"] if code in f])
        lines = open(log, encoding="utf-8").read().splitlines()
        start = next((i for i, line in enumerate(lines) if "failed post(s) again" in line), None)
        end = next((i for i, line in enumerate(lines) if "Retry finished:" in line), None)
        if start is None or end is None:
            problems.append("the log has no retry")
        else:
            want = f"Retry finished: 1 downloaded ({wanted_files} file(s)), 0 failed again, 1 no longer on Instagram."
            if want not in lines[end]:
                problems.append(f"retry result was: {lines[end].split('] ', 1)[-1]!r}, expected {want!r}")
            listed = [line for line in lines[start:end] if "/feed/collection/" in line]
            if listed:
                problems.append(f"the retry listed a folder ({len(listed)} requests)")
            print("   " + lines[end].split("] ", 1)[-1])
        if failed:
            problems.append(f"still on record as failed after the retry: {failed}")
        if on_disk != recipes["files"]:
            problems.append(f"Recipes is not complete (missing {sorted(set(recipes['files']) - set(on_disk))})")
        print(f"   Recipes complete with {len(on_disk)} files; failed now: {failed}")
    if gone != expected["unavailable"]:
        problems.append(f"posts marked gone: {gone}, expected {expected['unavailable']}")
    if problems:
        print("FAILED")
        for problem in problems:
            print("  -", problem)
        sys.exit(1)
    print("OK")


if __name__ == "__main__":
    main()
