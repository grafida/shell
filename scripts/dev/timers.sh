#!/usr/bin/env bash
# Grafida Shell — the background-timer probe (Linux and macOS): do a page's timers keep running while
# the window is minimised? (manifest `webview.backgroundThrottling`)
#
# Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
#
#   scripts/dev/timers.sh [minutes, default 20] [app dir, default tests/apps/notifications]
#
# Starts the debug automation build with --automation, runs `setInterval` every 10 s in the page,
# minimises the window for the given minutes, restores it, and prints the largest gap between two
# ticks: PASS when it is at most 75 s. The default app has `backgroundThrottling: false`; run it
# against tests/apps/echo (the default policy) to see what the platform does without the setting.
#
# On macOS run it against a binary linked like a release, because WebKit's behaviour follows the SDK
# the shell is linked against, and a local `cargo build` links against whatever Xcode is installed:
#
#   SHELL_BIN=dist/<label>/debug-automation/macos-arm64/grafida-shell scripts/dev/timers.sh 20
#
# (`scripts/release/local-release.sh build` makes it.) Needs python3 only.

set -uo pipefail

SHELL_DIR=$(cd "$(dirname "$0")/../.." && pwd)
BIN=${SHELL_BIN:-$SHELL_DIR/target/debug/grafida-shell}
MINUTES=${1:-20}
APP=${2:-$SHELL_DIR/tests/apps/notifications}
CLIENT="python3 -I $SHELL_DIR/scripts/dev/automation.py"
LIMIT=75
WORK=$(mktemp -d /tmp/tm.XXXXXX)
mkdir -p "$WORK/home" "$WORK/run" "$WORK/tmp"
chmod 700 "$WORK/run"
SHELL_PID=

APP=$(cd "$APP" && pwd)
SHELL_APP_ID=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1] + "/shell.json"))["id"])' "$APP")
export SHELL_APP_ID

trap 'stop_shell; rm -rf "$WORK"' EXIT

stop_shell() {
    if [ -n "$SHELL_PID" ]; then kill "$SHELL_PID" 2>/dev/null; wait "$SHELL_PID" 2>/dev/null; fi
    SHELL_PID=
    pkill -f "fake_worker.py echo" 2>/dev/null
}

isolated() {
    env HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/tmp/" XDG_RUNTIME_DIR="$WORK/run" \
        XDG_DATA_HOME="$WORK/home/data" XDG_CONFIG_HOME="$WORK/home/config" \
        XDG_CACHE_HOME="$WORK/home/cache" XDG_STATE_HOME="$WORK/home/state" "$@"
}

# shellcheck disable=SC2086  # CLIENT is a command and its arguments
client() { isolated $CLIENT "$@"; }

raw() { # a JSON command → the channel's JSON answer
    isolated python3 -I -c '
import json, os, socket, sys, tempfile
base = os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir()
info = json.load(open(os.path.join(base, os.environ["SHELL_APP_ID"] + ".automation.json")))
cmd = json.loads(sys.argv[1]); cmd["token"] = info["token"]
s = socket.create_connection(("127.0.0.1", info["port"]), 30)
s.sendall((json.dumps(cmd) + "\n").encode())
print(s.makefile().readline().strip())' "$1"
}

(cd "$APP" && exec env HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/tmp/" XDG_RUNTIME_DIR="$WORK/run" \
    XDG_DATA_HOME="$WORK/home/data" XDG_CONFIG_HOME="$WORK/home/config" \
    XDG_CACHE_HOME="$WORK/home/cache" XDG_STATE_HOME="$WORK/home/state" \
    "$BIN" --dev "$APP" --automation >>"$WORK/shell.log" 2>&1) &
SHELL_PID=$!
client wait 'return document.readyState === "complete" && location.origin === "shell://app"' 60 >/dev/null || {
    echo "FAIL the app did not start"
    exit 1
}

client eval 'window.__ticks = []; setInterval(() => __ticks.push(Date.now()), 10000); return true' >/dev/null
sleep 12
case $(raw '{"cmd":"window-state","state":"minimised"}') in
    *'"ok":true'*) ;;
    *) echo "FAIL the window could not be minimised"; exit 1 ;;
esac
echo "minimised for $MINUTES minute(s) ($(date +%H:%M:%S))"
sleep "${MINUTES}m"
raw '{"cmd":"window-state","state":"normal"}' >/dev/null
sleep 15

GAP=$(client eval 'const t = window.__ticks; let max = 0; for (let i = 1; i < t.length; i++) { max = Math.max(max, t[i] - t[i - 1]); } return Math.round(max / 1000)' |
    python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"])')
echo "ticks: $(client eval 'return window.__ticks.length' | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"])')"
echo "max gap: $GAP s"
if [ "$GAP" -le "$LIMIT" ]; then
    echo "PASS (at most $LIMIT s)"
else
    echo "FAIL (more than $LIMIT s)"
    exit 1
fi
