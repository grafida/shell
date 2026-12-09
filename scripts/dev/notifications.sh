#!/usr/bin/env bash
# Grafida Shell — end-to-end check of system notifications (Linux and macOS).
#
# Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
#
# Runs a debug build with the automation channel against tests/apps/notifications (its manifest has
# `notifications: {}` and `deepLinks: {schemes: [testscheme]}`), with the notification *recorder* in
# place of the system (so nothing appears on the desktop), HOME and the runtime directories in a
# throwaway directory, and checks through the real shell.js (../shell-php/resources/shell.js,
# SHELL_JS overrides): the status, notify() and what it records, a click reaching onOpenUrl()
# exactly once, a click restoring a minimised window, the refusals (a foreign url, a bad title),
# the denied, prompt and unsupported permissions, the rate limit, and an app without `notifications`.
# On macOS it ends with the real backend in an unbundled run, which must report `unbundled` and
# not crash.
#
#   cargo build --features automation && scripts/dev/notifications.sh
#
# From a worktree set SHELL_JS to the shell.js of the shell-php checkout under test.

set -uo pipefail

SHELL_DIR=$(cd "$(dirname "$0")/../.." && pwd)
BIN=${SHELL_BIN:-$SHELL_DIR/target/debug/grafida-shell}
SHELL_JS=${SHELL_JS:-$SHELL_DIR/../shell-php/resources/shell.js}
APP=$SHELL_DIR/tests/apps/notifications
ECHO_APP=$SHELL_DIR/tests/apps/echo
CLIENT="python3 -I $SHELL_DIR/scripts/dev/automation.py"
# A socket path is limited to about 100 bytes: keep the scratch directory short.
WORK=$(mktemp -d /tmp/nt.XXXXXX)
mkdir -p "$WORK/home" "$WORK/run" "$WORK/tmp"
chmod 700 "$WORK/run"
export SHELL_APP_ID=test.shell.notifications
FAILS=0
SHELL_PID=

trap 'stop_shell; rm -rf "$WORK"' EXIT

pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }

isolated() {
    env HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/tmp/" XDG_RUNTIME_DIR="$WORK/run" \
        XDG_DATA_HOME="$WORK/home/data" XDG_CONFIG_HOME="$WORK/home/config" \
        XDG_CACHE_HOME="$WORK/home/cache" XDG_STATE_HOME="$WORK/home/state" "$@"
}

# shellcheck disable=SC2086  # CLIENT is a command and its arguments
client() { isolated $CLIENT "$@"; }

start_shell() { # app dir, app id [VAR=value…]
    local dir=$1 id=$2
    shift 2
    # `exec`, so $SHELL_PID is the shell's own pid.
    (cd "$dir" && exec env SHELL_APP_ID="$id" HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/tmp/" \
        XDG_RUNTIME_DIR="$WORK/run" XDG_DATA_HOME="$WORK/home/data" XDG_CONFIG_HOME="$WORK/home/config" \
        XDG_CACHE_HOME="$WORK/home/cache" XDG_STATE_HOME="$WORK/home/state" ${1+"$@"} \
        "$BIN" --dev "$dir" --automation >>"$WORK/shell.log" 2>&1) &
    SHELL_PID=$!
    export SHELL_APP_ID=$id
    wait_page
}

stop_shell() {
    if [ -n "$SHELL_PID" ]; then kill "$SHELL_PID" 2>/dev/null; wait "$SHELL_PID" 2>/dev/null; fi
    SHELL_PID=
    pkill -f "fake_worker.py echo" 2>/dev/null
    sleep 0.5
}

wait_page() { client wait 'return document.readyState === "complete" && location.origin === "shell://app"' 60 >/dev/null; }

# Loads the real shell.js into the page (once).
load_shell_js() {
    local js
    js=$(python3 -I -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read()))' "$SHELL_JS")
    printf 'if (!window.GrafidaShell) { (0, eval)(%s); }\nreturn typeof GrafidaShell.notify;\n' "$js" >"$WORK/load.js"
    client eval-file "$WORK/load.js" >/dev/null
}

# The result of a script (an async function body), as compact JSON; empty on failure.
js() {
    printf '%s\n' "$1" >"$WORK/step.js"
    client eval-file "$WORK/step.js" 2>/dev/null |
        python3 -I -c 'import json,sys
d = json.load(sys.stdin)
print(json.dumps(d["result"], sort_keys=True, separators=(",", ":")) if d.get("ok") else "ERROR " + str(d))'
}

expect() { # description, script, expected JSON (keys sorted, compact)
    local got
    got=$(js "$2")
    if [ "$got" = "$3" ]; then pass "$1"; else fail "$1 (got $got, wanted $3)"; fi
}

# A script's result matches a Python expression over `r`.
expect_py() { # description, script, python expression
    local got
    got=$(js "$2")
    if printf '%s' "$got" | python3 -I -c "import json,sys; r=json.loads(sys.stdin.read()); sys.exit(0 if ($3) else 1)" 2>/dev/null; then
        pass "$1"
    else
        fail "$1 (got $got)"
    fi
}

# The code a notify() rejected with, or "resolved".
rejects() { printf 'try { await GrafidaShell.notify(%s); return "resolved"; } catch (e) { return e.code || e.name; }' "$1"; }

# A channel command that must answer ok.
command_ok() { # description, JSON command
    if [[ $(raw "$2") == *'"ok":true'* ]]; then pass "$1"; else fail "$1"; fi
}

wait_for() { # description, script, expected JSON
    local got
    for _ in $(seq 1 40); do
        got=$(js "$2")
        [ "$got" = "$3" ] && { pass "$1"; return; }
        sleep 0.25
    done
    fail "$1 (got $got, wanted $3)"
}

# ── the recorder ──────────────────────────────────────────────────────────────────────────────
start_shell "$APP" test.shell.notifications || fail "the app starts"
load_shell_js

expect "notificationStatus() is granted, with clicks" \
    'return await GrafidaShell.notificationStatus()' \
    '{"clicks":true,"permission":"granted","reason":null,"supported":true}'

expect_py "notify() answers a 16-character hex id" \
    'window.__id = (await GrafidaShell.notify({title: "T", body: "B", url: "testscheme://ticket/42"})).id; return window.__id' \
    'isinstance(r, str) and len(r) == 16 and all(c in "0123456789abcdef" for c in r)'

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
notified_ok() { raw '{"cmd":"notified"}' | python3 -I -c "import json,sys; r=json.load(sys.stdin)['result']; sys.exit(0 if ($1) else 1)"; }

if notified_ok 'len(r) == 1 and r[0]["title"] == "T" and r[0]["body"] == "B" and r[0]["url"] == "testscheme://ticket/42" and r[0]["sound"] is True'; then
    pass "the recorder holds the notification as the page sent it"
else
    fail "the recorder holds the notification as the page sent it ($(raw '{"cmd":"notified"}'))"
fi

# A subscriber, then a click: exactly one delivery per click.
expect "onOpenUrl() subscribes" \
    'window.__urls = []; window.__stop = await GrafidaShell.onOpenUrl(u => window.__urls.push(u)); return true' 'true'
ID=$(js 'return window.__id' | tr -d '"')
command_ok "a click is accepted" "{\"cmd\":\"notification-click\",\"id\":\"$ID\"}"
wait_for "the click reaches onOpenUrl() once" 'return window.__urls' '["testscheme://ticket/42"]'
raw "{\"cmd\":\"notification-click\",\"id\":\"$ID\"}" >/dev/null
wait_for "a second click delivers it exactly twice in all" 'return window.__urls' '["testscheme://ticket/42","testscheme://ticket/42"]'
sleep 1
expect "…and never a third time" 'return window.__urls.length' '2'

# A click restores a minimised window.
command_ok "the window is minimised" '{"cmd":"window-state","state":"minimised"}'
sleep 1
raw "{\"cmd\":\"notification-click\",\"id\":\"$ID\"}" >/dev/null
wait_for "a click brings the minimised window back" 'return document.visibilityState' '"visible"'
if grep -q 'deep link received' "$WORK/shell.log"; then pass "the log says a deep link was received"; else fail "the log says a deep link was received"; fi
command_ok "the window is hidden" '{"cmd":"window-state","state":"hidden"}'
sleep 1
raw "{\"cmd\":\"notification-click\",\"id\":\"$ID\"}" >/dev/null
wait_for "a click brings the hidden window back" 'return document.visibilityState' '"visible"'

# Refusals.
BEFORE=$(raw '{"cmd":"notified"}')
expect "a foreign url is refused" "$(rejects '{title: "x", url: "https://evil.example/"}')" '"unsupported_url"'
expect "a javascript: url is refused" "$(rejects '{title: "x", url: "javascript:alert(1)"}')" '"unsupported_url"'
if [ "$(raw '{"cmd":"notified"}')" = "$BEFORE" ]; then pass "…and nothing was recorded for them"; else fail "…and nothing was recorded for them"; fi
expect "an empty title is a bad request" "$(rejects '{title: ""}')" '"bad_request"'
expect "a control-character title is a bad request" "$(rejects '{title: "\u0007"}')" '"bad_request"'

# Permissions.
raw '{"cmd":"notification-permission","value":"denied"}' >/dev/null
expect "denied: notify() rejects notifications_denied" "$(rejects '{title: "x"}')" '"notifications_denied"'
expect_py "…and notificationStatus() says denied" 'return await GrafidaShell.notificationStatus()' \
    'r["permission"] == "denied" and r["supported"] is True'
raw '{"cmd":"notification-permission","value":"prompt"}' >/dev/null
expect_py "prompt: notificationStatus() does not prompt" 'return await GrafidaShell.notificationStatus()' \
    'r["permission"] == "prompt"'
expect_py "…requestNotificationPermission() grants it" 'return await GrafidaShell.requestNotificationPermission()' \
    'r["permission"] == "granted"'
raw '{"cmd":"notification-permission","value":"unsupported"}' >/dev/null
expect_py "unsupported: notificationStatus() says so" 'return await GrafidaShell.notificationStatus()' \
    'r["supported"] is False and r["permission"] == "unsupported"'
expect "…and notify() rejects notifications_unsupported" "$(rejects '{title: "x"}')" '"notifications_unsupported"'
raw '{"cmd":"notification-permission","value":"granted"}' >/dev/null

# The rate limit, on a fresh shell: the 31st call in a minute is refused.
stop_shell
start_shell "$APP" test.shell.notifications || fail "the app starts again"
load_shell_js
expect_py "the 31st notify() in a minute rejects too_many_notifications" \
    'const out = []; for (let i = 0; i < 31; i++) { try { await GrafidaShell.notify({title: "n" + i}); out.push("ok"); } catch (e) { out.push(e.code); } } return out' \
    'r[:30] == ["ok"] * 30 and r[30] == "too_many_notifications"'
stop_shell

# An app without `notifications`.
start_shell "$ECHO_APP" test.shell.echo || fail "the echo app starts"
load_shell_js
expect_py "without notifications: not_enabled" 'return await GrafidaShell.notificationStatus()' \
    'r["supported"] is False and r["reason"] == "not_enabled" and r["permission"] == "unsupported"'
expect "…and notify() rejects not_found" "$(rejects '{title: "x"}')" '"not_found"'
stop_shell

# macOS: the real backend in an unbundled run reports unbundled, and does not crash.
if [ "$(uname)" = Darwin ]; then
    : >"$WORK/shell.log"
    start_shell "$APP" test.shell.notifications SHELL_NOTIFICATIONS=system || fail "the app starts with the real backend"
    load_shell_js
    expect_py "unbundled: notificationStatus() says so" 'return await GrafidaShell.notificationStatus()' \
        'r["supported"] is False and r["reason"] == "unbundled"'
    expect "…and notify() rejects notifications_unsupported" "$(rejects '{title: "x"}')" '"notifications_unsupported"'
    if kill -0 "$SHELL_PID" 2>/dev/null; then pass "…and the shell did not crash"; else fail "…and the shell did not crash"; fi
    if grep -q 'notifications: unsupported (not running from an .app bundle)' "$WORK/shell.log"; then
        pass "…and the log says why"
    else
        fail "…and the log says why"
    fi
    stop_shell
fi

echo
[ "$FAILS" -eq 0 ] && echo "all checks passed" || echo "$FAILS check(s) failed"
exit "$FAILS"
