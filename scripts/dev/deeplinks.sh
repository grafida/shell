#!/usr/bin/env bash
# Grafida Shell — end-to-end check of deep links and the single instance (Linux and macOS).
#
# Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
#
# Runs a debug build with the automation channel against tests/apps/deeplinks (its manifest has
# `deepLinks: {schemes: [testscheme]}`), with HOME and the runtime directories in a throwaway
# directory, and checks, through the real shell.js (../shell-php/resources/shell.js, SHELL_JS
# overrides): a URL on the command line of a cold start reaches the page after it loads; a second
# launch hands its URL to the first and exits 0; a plain relaunch exits 0; other schemes are refused
# with exit 78; a stale socket (the first instance killed) is replaced; the socket is private.
#
#   cargo build --features automation && scripts/dev/deeplinks.sh
#
# On macOS also set PACKAGED_APP=<an .app built with deepLinks> to check LaunchServices
# (`open testscheme://…`) against it instead of the binary.

set -uo pipefail

SHELL_DIR=$(cd "$(dirname "$0")/../.." && pwd)
BIN=${SHELL_BIN:-$SHELL_DIR/target/debug/grafida-shell}
SHELL_JS=${SHELL_JS:-$SHELL_DIR/../shell-php/resources/shell.js}
APP=$SHELL_DIR/tests/apps/deeplinks
CLIENT="python3 -I $SHELL_DIR/scripts/dev/automation.py"
# A socket path is limited to about 100 bytes: keep the scratch directory short.
WORK=$(mktemp -d /tmp/dl.XXXXXX)
mkdir -p "$WORK/home" "$WORK/run" "$WORK/tmp"
chmod 700 "$WORK/run"
export SHELL_APP_ID=test.shell.deeplinks
FAILS=0
SHELL_PID=

trap 'stop_shell; rm -rf "$WORK"' EXIT

pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }
check() { # description, command...
    local what=$1
    shift
    if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}

isolated() {
    env HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/tmp/" XDG_RUNTIME_DIR="$WORK/run" \
        XDG_DATA_HOME="$WORK/home/data" XDG_CONFIG_HOME="$WORK/home/config" \
        XDG_CACHE_HOME="$WORK/home/cache" XDG_STATE_HOME="$WORK/home/state" "$@"
}

client() { isolated $CLIENT "$@"; }

start_shell() { # [url]
    # `exec`, so $SHELL_PID is the shell's own pid and kill -9 reaches it.
    (cd "$APP" && exec env HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/tmp/" \
        XDG_RUNTIME_DIR="$WORK/run" XDG_DATA_HOME="$WORK/home/data" XDG_CONFIG_HOME="$WORK/home/config" \
        XDG_CACHE_HOME="$WORK/home/cache" XDG_STATE_HOME="$WORK/home/state" \
        "$BIN" --dev "$APP" --automation "$@" >>"$WORK/shell.log" 2>&1) &
    SHELL_PID=$!
}

stop_shell() {
    if [ -n "$SHELL_PID" ]; then kill "$SHELL_PID" 2>/dev/null; wait "$SHELL_PID" 2>/dev/null; fi
    SHELL_PID=
}

# Loads the real shell.js into the page and subscribes; the URLs it delivers collect in __urls.
subscribe() {
    local js
    js=$(python3 -I -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read()))' "$SHELL_JS")
    cat >"$WORK/subscribe.js" <<JS
if (!window.GrafidaShell) { (0, eval)($js); }
window.__urls = window.__urls || [];
window.__stop = await GrafidaShell.onOpenUrl(url => window.__urls.push(url));
return true;
JS
    client eval-file "$WORK/subscribe.js" >/dev/null
}

urls() { client eval 'return JSON.stringify(window.__urls)' | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"])'; }

wait_urls() { # expected JSON
    local i
    for i in $(seq 1 40); do
        [ "$(urls 2>/dev/null)" = "$1" ] && return 0
        sleep 0.25
    done
    return 1
}

wait_page() { client wait 'return document.readyState === "complete" && location.origin === "shell://app"' 60 >/dev/null; }

# ── cold start with a URL ─────────────────────────────────────────────────────────────────────
start_shell testscheme://x/cold
check "the app starts with a deep link on its command line" wait_page
check "a cold-start URL is delivered once the page subscribes" bash -c "$(declare -f subscribe urls client isolated); SHELL_APP_ID=$SHELL_APP_ID WORK=$WORK CLIENT='$CLIENT' SHELL_JS='$SHELL_JS' subscribe"
check "…and it is exactly that URL" wait_urls '["testscheme://x/cold"]'

# ── a second launch ───────────────────────────────────────────────────────────────────────────
second() { (cd "$APP" && isolated "$BIN" --dev "$APP" "$@" >/dev/null 2>&1); }
if second testscheme://x/1; then pass "a second launch with a URL exits 0"; else fail "a second launch with a URL exits 0"; fi
check "…and the running instance's page gets the URL" wait_urls '["testscheme://x/cold","testscheme://x/1"]'
if second; then pass "a plain second launch exits 0"; else fail "a plain second launch exits 0"; fi
second "TESTSCHEME://x/2?import=a" && pass "an uppercase scheme is accepted" || fail "an uppercase scheme is accepted"
check "…and delivered unchanged" wait_urls '["testscheme://x/cold","testscheme://x/1","TESTSCHEME://x/2?import=a"]'
second https://example.com/ >/dev/null 2>&1; [ $? -eq 78 ] && pass "another scheme exits 78" || fail "another scheme exits 78"
second --nope >/dev/null 2>&1; [ $? -eq 78 ] && pass "an unknown option still exits 78" || fail "an unknown option still exits 78"
check "nothing was delivered for the refused ones" wait_urls '["testscheme://x/cold","testscheme://x/1","TESTSCHEME://x/2?import=a"]'

# ── the socket ────────────────────────────────────────────────────────────────────────────────
SOCK=$(ls "$WORK"/run/test.shell.deeplinks/instance.sock "$WORK"/home/Library/Application\ Support/test.shell.deeplinks/run/instance.sock 2>/dev/null | head -1)
[ -S "$SOCK" ] && pass "the socket exists" || fail "the socket exists"
if [ "$(uname)" = Darwin ]; then MODE=$(stat -f %Lp "$SOCK"; stat -f %Lp "$(dirname "$SOCK")"); else MODE=$(stat -c %a "$SOCK"; stat -c %a "$(dirname "$SOCK")"); fi
[ "$MODE" = $'600\n700' ] && pass "the socket is 0600 in a 0700 directory" || fail "the socket is 0600 in a 0700 directory ($MODE)"

# ── a stale socket ────────────────────────────────────────────────────────────────────────────
kill -9 "$SHELL_PID" 2>/dev/null; wait "$SHELL_PID" 2>/dev/null; SHELL_PID=
pkill -f "fake_worker.py echo" 2>/dev/null
[ -S "$SOCK" ] && pass "a killed instance leaves its socket behind" || fail "a killed instance leaves its socket behind"
start_shell testscheme://x/after-kill
check "a stale socket is replaced by the new instance" wait_page
check "…which delivers its own URL" bash -c "$(declare -f subscribe urls client isolated); SHELL_APP_ID=$SHELL_APP_ID WORK=$WORK CLIENT='$CLIENT' SHELL_JS='$SHELL_JS' subscribe"
check "…and only that one" wait_urls '["testscheme://x/after-kill"]'

# ── a clean exit removes the socket ───────────────────────────────────────────────────────────
client eval 'await fetch("/_native/quit", {method: "POST"}); return true' >/dev/null
for _ in $(seq 1 40); do kill -0 "$SHELL_PID" 2>/dev/null || break; sleep 0.25; done
wait "$SHELL_PID" 2>/dev/null; SHELL_PID=
[ ! -e "$SOCK" ] && pass "a clean exit removes the socket" || fail "a clean exit removes the socket"

if [ -n "${PACKAGED_APP:-}" ] && [ "$(uname)" = Darwin ]; then
    echo "-- LaunchServices, $PACKAGED_APP"
    echo "(run by hand: open the app, then 'open testscheme://x/2', and read window.__urls)"
fi

echo
[ "$FAILS" -eq 0 ] && echo "all checks passed" || echo "$FAILS check(s) failed"
exit "$FAILS"
