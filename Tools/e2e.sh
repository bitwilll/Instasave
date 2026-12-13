#!/bin/bash
# End-to-end test: runs the real app (WebKit login, page tokens, API, downloads) against the
# local mock of Instagram, twice (first backup, then an incremental one), and checks the files.
# The first run logs in with the password form, the second through the mock's Facebook popup.
# A third, short run logs in with a Facebook account that has no Instagram account connected and
# checks that the login window says so instead of silently going back to the login page. A fourth
# logs in with a Facebook account linked to several Instagram accounts through Savebox's account list.
# A fifth keeps only Recipes and Unsorted on the Mac and checks that nothing else was downloaded.
# An eighth asks for a second folder while the first is still syncing: both must download in that
# one sync. Refresh is pressed during it too, and must bring the folder numbers up to date.
# A sixth and seventh break one post's files on the mock: the post must be recorded under Failed to
# Download with a reason, and trying the failed posts again must download just its missing files.
#
# Usage: Tools/e2e.sh [work folder]       (the app window stays off screen)
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="${1:-$(mktemp -d -t savebox-e2e)}"
mkdir -p "$WORK"
APP="${SAVEBOX_BINARY:-.build/debug/Savebox}"

if [ -z "${SAVEBOX_BINARY:-}" ]; then swift build; fi
[ -f "$WORK/sample.mp4" ] || swift Tools/make_sample_video.swift "$WORK/sample.mp4" > /dev/null

PORT=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -I Tools/mock_instagram.py --port "$PORT" --auto-login --video "$WORK/sample.mp4" --cache "$WORK/cache" --delay 0.3 > "$WORK/mock.log" 2>&1 &
MOCK=$!
trap 'kill $MOCK 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/robots.txt" && break; sleep 0.1; done

run_app() {   # $1 = snapshot folder
  SAVEBOX_BASE_URL="http://127.0.0.1:$PORT" \
  SAVEBOX_BACKUP_DIR="${BACKUP_DIR:-$WORK/backup}" SAVEBOX_KEEP_OFFLINE="${KEEP_OFFLINE:-}" \
  SAVEBOX_AUTOLOGIN=1 SAVEBOX_AUTORUN=1 SAVEBOX_PACING=none SAVEBOX_EXIT_WHEN_DONE=1 \
  SAVEBOX_SNAPSHOT_DIR="$1" SAVEBOX_LOG_FILE="$1.log" SAVEBOX_EXIT_ON_LOGIN_NOTICE="${EXIT_ON_NOTICE:-}" \
  SAVEBOX_RETRY_FAILED="${RETRY_FAILED:-}" SAVEBOX_ADD_DURING_SYNC="${ADD_DURING_SYNC:-}" \
  SAVEBOX_REFRESH_DURING_SYNC="${REFRESH_DURING_SYNC:-}" \
  "$APP" > "$WORK/app.log" 2>&1 &
  local pid=$! waited=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; waited=$((waited + 1))
    if [ "$waited" -ge 240 ]; then kill "$pid"; echo "app did not finish in 240 s"; exit 1; fi
  done
  wait "$pid" || { echo "app exited with an error"; cat "$WORK/app.log"; exit 1; }
}

echo "== first backup"
start=$(date +%s)
run_app "$WORK/snapshots"
echo "   took $(( $(date +%s) - start )) s"
python3 -I Tools/check_backup.py "$WORK/backup" "http://127.0.0.1:$PORT"
# Opening a downloaded video, and a video streamed from Instagram, must show the player (these
# once stopped the app).
for shot in 6b-video 6c-remote-video; do
  [ -f "$WORK/snapshots/$shot.png" ] || { echo "FAILED: no picture of the video player ($shot)"; exit 1; }
done
streams=$(curl -s "http://127.0.0.1:$PORT/__stats" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["requests"].get("GET stream/…", 0))')
[ "$streams" -gt 0 ] || { echo "FAILED: the video was not streamed for viewing"; exit 1; }
echo "   videos open in the player; $streams streaming request(s) for viewing"

echo "== second backup (nothing new), logging in through the Facebook popup"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__auto?mode=facebook"
before=$(curl -s "http://127.0.0.1:$PORT/__stats")
run_app "$WORK/snapshots-2"
after=$(curl -s "http://127.0.0.1:$PORT/__stats")
python3 -I - "$before" "$after" <<'EOF'
import json, sys
before, after = (json.loads(a)["requests"] for a in sys.argv[1:3])
delta = {k: after[k] - before.get(k, 0) for k in after if after[k] - before.get(k, 0)}
print("   requests:", json.dumps(delta, sort_keys=True))
cdn = sum(v for k, v in delta.items() if k.startswith("GET cdn"))
if cdn:
    sys.exit(f"FAILED: the second backup downloaded {cdn} files again")
logins = json.loads(sys.argv[2])["logins"]
print("   logins:", json.dumps(logins, sort_keys=True))
if logins != {"password": 1, "facebook": 1}:
    sys.exit("FAILED: expected one password login and one Facebook login")
print("OK")
EOF
for step in "opened a popup" "Login popup closed itself" "is_csrf_verified=true"; do
  grep -q "$step" "$WORK/snapshots-2.log" || { echo "FAILED: the log has no \"$step\" step"; exit 1; }
done
echo "   login trail:"; grep -E "Login (window|popup|step)" "$WORK/snapshots-2.log" | sed -E 's/^[^]]*\] ?//; s/^/     /' | cut -c1-150
python3 -I Tools/check_backup.py "$WORK/backup" "http://127.0.0.1:$PORT" > /dev/null && echo "   files still complete"
if grep -q "Login notice:" "$WORK/snapshots.log" "$WORK/snapshots-2.log"; then echo "FAILED: a successful login showed a login notice"; exit 1; fi

echo "== Facebook login with no Instagram account connected"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__auto?mode=facebook-unlinked"
EXIT_ON_NOTICE=1 run_app "$WORK/snapshots-3"
for step in "is_csrf_verified=true" "fb_profile/ -> 200" "igAccount=no" "Login page moved to /fxcal/disclosure/" "Login notice: Facebook signed you in, but Instagram didn't"; do
  grep -qF "$step" "$WORK/snapshots-3.log" || { echo "FAILED: the log has no \"$step\" step"; exit 1; }
done
if grep -E "Login step:.*(mock-access-token|mock-id-token|Mock Person|example\.invalid)" "$WORK/snapshots-3.log"; then
  echo "FAILED: the login log contains a token, name or email"; exit 1
fi
[ -f "$WORK/snapshots-3/2-login-notice.png" ] || { echo "FAILED: no picture of the login notice"; exit 1; }
echo "   login trail:"; grep -E "Login (window|popup|step|page|notice)" "$WORK/snapshots-3.log" | sed -E 's/^[^]]*\] ?//; s/^/     /' | cut -c1-170
echo "OK"

echo "== Facebook login linked to several Instagram accounts"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__auto?mode=facebook-multi"
run_app "$WORK/snapshots-4"
for step in "igAccounts=[3]" "showing the 3 linked accounts in Savebox" "login/ajax/facebook/ -> 200, authenticated=true"; do
  grep -qF "$step" "$WORK/snapshots-4.log" || { echo "FAILED: the log has no \"$step\" step"; exit 1; }
done
if grep -E "Login" "$WORK/snapshots-4.log" | grep -qE "mock\.(brand|shop|saver)"; then echo "FAILED: the login trail contains an account name"; exit 1; fi
[ -f "$WORK/snapshots-4/2-login-accounts.png" ] || { echo "FAILED: no picture of the account list"; exit 1; }
curl -s "http://127.0.0.1:$PORT/__stats" | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print("   chose:", d["last_facebook_choice"]); sys.exit(0 if d["last_facebook_choice"] == "mock.brand" and d["logins"].get("facebook_chosen") == 1 else "FAILED: the chosen account was not logged in")'
echo "   login trail:"; grep -E "Login (window|popup|step|page|notice|:)" "$WORK/snapshots-4.log" | sed -E 's/^[^]]*\] ?//; s/^/     /' | cut -c1-170
echo "OK"
echo "== only the chosen folders: Recipes and Unsorted"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__auto?mode=password"
BACKUP_DIR="$WORK/backup-chosen" KEEP_OFFLINE="Recipes,Unsorted" run_app "$WORK/snapshots-5"
python3 -I - "$WORK/backup-chosen" "http://127.0.0.1:$PORT" <<'EOF'
import json, os, sys, urllib.request
root, base = sys.argv[1:3]
expected = json.load(urllib.request.urlopen(base + "/__expected"))
library = os.path.join(root, expected["username"])
manifest = json.load(open(os.path.join(library, "Savebox Data", "library.json")))
def files(name):
    folder = os.path.join(library, name)
    return sorted(f for f in os.listdir(folder) if not f.startswith(".")) if os.path.isdir(folder) else []
by_name = {c["name"]: c for c in expected["collections"].values()}
recipes, others = by_name["Recipes"]["files"], expected["others"]["files"]
wanted = set(recipes) | set(others)
failures = []
if files("Recipes") != recipes: failures.append("Recipes is not complete")
others_folder = next(c["folderName"] for c in manifest["collections"] if c.get("kind") == "others")
if files(others_folder) != others: failures.append("Unsorted is not complete")
for record in manifest["collections"]:
    extra = set(files(record["folderName"])) - wanted
    if extra: failures.append(f"{record['folderName']} has files that were not chosen: {sorted(extra)[:3]}")
kept = sorted(c["name"] for c in manifest["collections"] if c.get("keepOffline"))
print(f"   kept on the Mac: {kept}; {len(wanted)} files wanted, Recipes {len(files('Recipes'))}, Unsorted {len(files(others_folder))}")
if failures: sys.exit("FAILED: " + "; ".join(failures))
print("OK")
EOF
echo "== a post that fails to download is listed under Failed to Download"
# Dataset post 6 is in Recipes only; post 22 (also in Recipes) was deleted on Instagram.
curl -s -o /dev/null "http://127.0.0.1:$PORT/__break?post=6"
BACKUP_DIR="$WORK/backup-failed" KEEP_OFFLINE="Recipes" run_app "$WORK/snapshots-6"
python3 -I Tools/check_failed.py "$WORK/backup-failed" "http://127.0.0.1:$PORT" failed "$WORK/broken-post.txt"
[ -f "$WORK/snapshots-6/5d-failed.png" ] || { echo "FAILED: no picture of the Failed to Download page"; exit 1; }

echo "== trying failed posts again downloads only what is missing"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__break"
BACKUP_DIR="$WORK/backup-failed" RETRY_FAILED=1 run_app "$WORK/snapshots-7"
python3 -I Tools/check_failed.py "$WORK/backup-failed" "http://127.0.0.1:$PORT" retried "$WORK/snapshots-7.log" "$WORK/broken-post.txt"
echo "== a folder chosen while another is syncing joins the same sync"
# Downloads are slowed so the sync lasts a few seconds. During it, the mock starts reporting 7 more
# posts in every collection and Refresh is pressed: the folder numbers must follow.
curl -s -o /dev/null "http://127.0.0.1:$PORT/__delay?s=1.2"
BACKUP_DIR="$WORK/backup-added" KEEP_OFFLINE="Recipes" ADD_DURING_SYNC="Design: Inspiration" \
  REFRESH_DURING_SYNC="/__bump?by=7" run_app "$WORK/snapshots-8"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__bump?by=0"
curl -s -o /dev/null "http://127.0.0.1:$PORT/__delay?s=0.3"
python3 -I Tools/check_added.py "$WORK/backup-added" "http://127.0.0.1:$PORT" "$WORK/snapshots-8.log"
echo "Work folder: $WORK"
