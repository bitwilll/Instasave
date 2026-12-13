#!/bin/bash
# End-to-end test: runs the real app (WebKit login, page tokens, API, downloads) against the
# local mock of Instagram, twice (first backup, then an incremental one), and checks the files.
# The first run logs in with the password form, the second through the mock's Facebook popup.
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
  SAVEBOX_BACKUP_DIR="$WORK/backup" \
  SAVEBOX_AUTOLOGIN=1 SAVEBOX_AUTORUN=1 SAVEBOX_PACING=none SAVEBOX_EXIT_WHEN_DONE=1 \
  SAVEBOX_SNAPSHOT_DIR="$1" SAVEBOX_LOG_FILE="$1.log" \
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
echo "Work folder: $WORK"
