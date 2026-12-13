#!/usr/bin/env python3
"""Checks a test backup in which a second folder was asked for while the first was syncing.

  check_added.py <backup folder> <mock base URL> <app log>

Recipes was kept from the start and "Design: Inspiration" was added once the sync was running.
Both must be complete, from one sync, and nothing else may have been downloaded.
"""
import json
import os
import sys
import urllib.request


def main():
    root, base, log = sys.argv[1:4]
    expected = json.load(urllib.request.urlopen(base + "/__expected"))
    library = os.path.join(root, expected["username"])
    manifest = json.load(open(os.path.join(library, "Savebox Data", "library.json")))
    by_name = {c["name"]: c for c in expected["collections"].values()}

    def files(name):
        folder = next((c["folderName"] for c in manifest["collections"] if c["name"] == name), name)
        path = os.path.join(library, folder)
        return sorted(f for f in os.listdir(path) if not f.startswith(".")) if os.path.isdir(path) else []

    lines = open(log, encoding="utf-8").read().splitlines()
    started = [line for line in lines if "Backup started" in line]
    added = [line for line in lines if "Added to the running update: Design: Inspiration." in line]
    failures = []
    if len(started) != 1:
        failures.append(f"{len(started)} syncs ran; the folder should have joined the one that was running")
    if not added:
        failures.append("the log does not show the folder joining the running sync")
    for name in ("Recipes", "Design: Inspiration"):
        if files(name) != by_name[name]["files"]:
            failures.append(f"{name} is not complete ({len(files(name))} of {len(by_name[name]['files'])} files)")
    if files("Travel / 2026"):
        failures.append("Travel, which was never chosen, has files")
    kept = sorted(c["name"] for c in manifest["collections"] if c.get("keepOffline"))
    print(f"   one sync; kept on the Mac: {kept}; Recipes {len(files('Recipes'))} files, Design {len(files('Design: Inspiration'))} files")
    if failures:
        print("FAILED")
        for failure in failures:
            print("  -", failure)
        sys.exit(1)
    print("OK")


if __name__ == "__main__":
    main()
