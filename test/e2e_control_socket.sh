#!/bin/sh
# End-to-end test for the control socket, file-watcher buffer reload,
# undoable external edits, and project switching.
#
# Requires: zig-out/bin/flow (zig build), nc with unix socket support, python3.
set -eu

FLOW="${FLOW:-$PWD/zig-out/bin/flow}"
WORK=$(cd "$(mktemp -d)" && pwd -P) # resolve symlinks: /var -> /private/var on macOS
SOCK="$WORK/flow.sock"
TYPESCRIPT="$WORK/typescript"

# Isolate flow state/config from the user's real environment.
export HOME="$WORK/home"
export XDG_CONFIG_HOME="$WORK/home/.config"
export XDG_STATE_HOME="$WORK/home/.local/state"
export XDG_CACHE_HOME="$WORK/home/.cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

mkdir -p "$WORK/A" "$WORK/B"
printf 'alpha\n' > "$WORK/A/a.txt"
printf 'bravo\n' > "$WORK/B/b.txt"

FLOW_PID=""
cleanup() {
    [ -n "$FLOW_PID" ] && kill "$FLOW_PID" 2>/dev/null || true
    pkill -f "$SOCK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

fail() {
    echo "FAIL: $1" >&2
    echo "--- typescript tail ---" >&2
    tail -5 "$TYPESCRIPT" 2>/dev/null >&2 || true
    exit 1
}

send() {
    printf '%s\n' "$1" | nc -U "$SOCK"
}

# info <json-field> -> prints field value from session_info
info() {
    send '{"cmd":"session_info"}' | python3 -c "import sys,json; print(json.load(sys.stdin)[\"$1\"])"
}

poll() { # poll "<description>" <command returning 0 on success>
    _desc=$1; shift
    _i=0
    while ! "$@" 2>/dev/null; do
        _i=$((_i + 1))
        [ "$_i" -gt 100 ] && {
            echo "raw session_info reply: [$(send '{"cmd":"session_info"}')]" >&2
            fail "timeout waiting for: $_desc"
        }
        sleep 0.1
    done
}

check_info() { [ "$(info "$1")" = "$2" ]; }
ok() {
    _reply=$(send "$1")
    printf '%s' "$_reply" | grep -q '"ok":true' || fail "command failed: $1 -> $_reply"
}

echo "starting flow"
python3 "$(dirname "$0")/pty_run.py" "$TYPESCRIPT" \
    "$FLOW" --project "$WORK/A" --listen "$SOCK" "$WORK/A/a.txt" &
FLOW_PID=$!

poll "control socket" test -S "$SOCK"
poll "buffer open" check_info file a.txt

# 1. socket dispatch + navigate
ok '{"cmd":"navigate","args":{"file":"a.txt","line":1}}'
check_info line 1 || fail "expected cursor on line 1, got $(info line)"
BASE_LINES=$(info line_count)
echo "ok: socket dispatch + navigate"

# 2. simulated agent write -> watcher -> auto-reload
echo agent-line >> "$WORK/A/a.txt"
poll "buffer reload after external write" check_info line_count $((BASE_LINES + 1))
check_info dirty False || fail "buffer dirty after reload"
echo "ok: file watcher auto-reload"

# 3. the reload is undoable history
ok '{"cmd":"undo"}'
check_info line_count "$BASE_LINES" || fail "undo did not restore pre-agent content"
ok '{"cmd":"save_file"}'
[ "$(cat "$WORK/A/a.txt")" = "alpha" ] || fail "agent edit not rolled back on disk"
echo "ok: external edit is undoable"

# 4. dirty-buffer guard surfaces as a socket error
ok '{"cmd":"insert_chars","args":["x"]}'
reply=$(send "{\"cmd\":\"change_project\",\"args\":[\"$WORK/B\"]}")
printf '%s' "$reply" | grep -q '"ok":false' || fail "dirty switch not refused: $reply"
printf '%s' "$reply" | grep -q 'unsaved changes' || fail "unexpected refusal reason: $reply"
ok '{"cmd":"undo"}'
echo "ok: dirty-buffer guard error over socket"

# 5. warm project switch + per-project view state
ok "{\"cmd\":\"change_project\",\"args\":[\"$WORK/B\"]}"
poll "project switch to B" check_info project "$WORK/B"
ok '{"cmd":"navigate","args":{"file":"b.txt"}}'
poll "b.txt open" check_info file b.txt
ok "{\"cmd\":\"change_project\",\"args\":[\"$WORK/A\"]}"
poll "project switch back to A" check_info project "$WORK/A"
poll "view state restored" check_info file a.txt
echo "ok: project switching with view-state restore"

send '{"cmd":"quit_without_saving"}' >/dev/null 2>&1 || true
FLOW_PID=""
echo "PASS"
