#!/bin/bash
# Sideglide real input-forwarding loopback test.
#
# Requires read access to /dev/input/event* (install udev/70-sideglide.rules and
# log in again) and write access to /dev/uinput. Uses two daemon instances on
# loopback ports 47940/47950. A synthetic uinput device named
# "Sideglide Test Source" feeds events to daemon A. Daemon B ignores that device
# and injects the forwarded events into its own virtual device. A watcher reads
# the virtual devices and checks that the events arrived.
#
# This briefly moves the real desktop pointer a few pixels and presses an unused
# key (F13) and an extra mouse button (BTN_SIDE), then releases them. Cursor
# warping is disabled (SIDEGLIDE_NO_WARP=1) for daemon B so the pointer is not
# moved to the screen corner.
#
# Usage: scripts/test-input-loopback.sh [bin-dir]
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="${1:-$ROOT/build}"
DAEMON="$BIN/sideglide-daemon"
CTL="$BIN/sideglide-ctl"
WORK="${SIDEGLIDE_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/sideglide-input.XXXXXX")}"
KEEP="${SIDEGLIDE_KEEP_WORK:-0}"
PORT_A=47940
PORT_B=47950
PASS=0
FAIL=0

for f in "$DAEMON" "$CTL"; do
    if [ ! -x "$f" ]; then
        echo "missing binary: $f (build it first)" >&2
        exit 2
    fi
done
if ! test -r /dev/input/event0; then
    echo "SKIP: no read access to /dev/input/event*. Install udev/70-sideglide.rules and log in again." >&2
    exit 3
fi
if ! test -w /dev/uinput; then
    echo "SKIP: no write access to /dev/uinput. Install udev/70-sideglide.rules." >&2
    exit 3
fi

mkdir -p "$WORK/a/config/sideglide" "$WORK/a/run" "$WORK/b/config/sideglide" "$WORK/b/run"
cat > "$WORK/a/config/sideglide/config.json" <<EOF
{"device_id":"machine-a","device_name":"Desk A","port":$PORT_A,"bind_address":"127.0.0.1","width":1920,"height":1080,"discovery":false,"auto_connect":true,"keyboard":true,"scroll":true}
EOF
cat > "$WORK/b/config/sideglide/config.json" <<EOF
{"device_id":"machine-b","device_name":"Laptop B","port":$PORT_B,"bind_address":"127.0.0.1","width":2560,"height":1440,"discovery":false,"auto_connect":true,"keyboard":true,"scroll":true}
EOF

APID=""
BPID=""
SRC_PID=""
WATCH_PID=""

cleanup() {
    exec 9>&- 2>/dev/null
    [ -n "$BPID" ] && XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$CTL" quit >/dev/null 2>&1
    [ -n "$APID" ] && XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$CTL" quit >/dev/null 2>&1
    sleep 0.2
    for p in "$BPID" "$APID" "$WATCH_PID" "$SRC_PID"; do
        [ -n "$p" ] && kill "$p" 2>/dev/null
    done
    wait 2>/dev/null
    if [ "$KEEP" = "1" ]; then
        echo "kept work dir: $WORK"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

check() {
    local name="$1" ok="$2" detail="${3:-}"
    if [ "$ok" = "1" ]; then
        PASS=$((PASS + 1)); echo "PASS  $name"
    else
        FAIL=$((FAIL + 1)); echo "FAIL  $name ${detail:+($detail)}"
    fi
}
ctl_a() { XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$CTL" "$@"; }
ctl_b() { XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$CTL" "$@"; }
status_a() { ctl_a status --json; }
status_b() { ctl_b status --json; }
jget() { python3 -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1],{'d':d}))" "$1"; }
grep_q() { grep -q -- "$1" "$2" 2>/dev/null && echo 1 || echo 0; }

echo "work dir: $WORK"
echo "== build test probe"
if ! clang -O2 -Wall -Wextra -o "$WORK/probe" "$ROOT/tests/sg_input_probe.c" 2>"$WORK/probe.err"; then
    echo "probe build failed:"; cat "$WORK/probe.err"; exit 2
fi
echo "ok"

echo "== create synthetic test source"
mkfifo "$WORK/cmds"
"$WORK/probe" source < "$WORK/cmds" > "$WORK/source.log" 2> "$WORK/source.err" &
SRC_PID=$!
exec 9>"$WORK/cmds"
for _ in $(seq 1 40); do
    grep -q "^ready" "$WORK/source.log" 2>/dev/null && break
    sleep 0.1
done
check "test source device created" "$(grep_q '^ready' "$WORK/source.log")"
sleep 0.8

start_daemon() {
    local side="$1"
    XDG_CONFIG_HOME="$WORK/$side/config" XDG_RUNTIME_DIR="$WORK/$side/run" "$DAEMON" > "$WORK/$side.log" 2>&1 &
    local pid=$!
    echo "$pid"
}
# Start B first so it does not capture the test source, then A which does.
XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$DAEMON" > "$WORK/a.log" 2>&1 &
APID=$!
SIDEGLIDE_IGNORE_INPUT="Sideglide Test Source" SIDEGLIDE_NO_WARP=1 XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$DAEMON" > "$WORK/b.log" 2>&1 &
BPID=$!
READY_A=0; READY_B=0
for _ in $(seq 1 40); do
    ctl_a ping >/dev/null 2>&1 && READY_A=1
    ctl_b ping >/dev/null 2>&1 && READY_B=1
    [ "$READY_A" = "1" ] && [ "$READY_B" = "1" ] && break
    sleep 0.1
done
check "daemon A starts" "$READY_A"
check "daemon B starts" "$READY_B"
check "A captures real input devices" "$(status_a | jget "1 if d['status']['input_capture'] else 0")"
check "B captures real input devices" "$(status_b | jget "1 if d['status']['input_capture'] else 0")"

echo "== pair A and B"
CODE=$(ctl_a pair-start --json | jget "d['code']")
ctl_b pair-join 127.0.0.1 "$CODE" "$PORT_A" >/dev/null 2>&1
check "pair-join succeeds" "$([ $? -eq 0 ] && echo 1 || echo 0)"
check "B session connected to A" "$(status_b | jget "1 if d['status']['session_peer']=='machine-a' else 0")"

echo "== watch virtual output devices"
"$WORK/probe" watch 8 > "$WORK/watch.log" 2> "$WORK/watch.err" &
WATCH_PID=$!
sleep 0.5
check "watcher opened a virtual input device" "$(grep_q '^WATCH ' "$WORK/watch.log")"

echo "== forward motion across the right edge and into B"
printf 'move 2100 0\n' >&9
sleep 0.7
check "A is now sending to B" "$(status_a | jget "1 if d['status']['cursor_remote']=='machine-b' else 0")"
check "B is now receiving remote control" "$(status_b | jget "1 if d['status']['session_state']=='remote-control' else 0")"
RECV_AFTER_WARP=$(status_b | jget "d['status']['events_recv']")
check "B received the warp events" "$([ "$RECV_AFTER_WARP" -ge 2 ] && echo 1 || echo 0)" "events_recv=$RECV_AFTER_WARP"

printf 'move 5 0\n' >&9
sleep 0.15
printf 'key 183 1\n' >&9
sleep 0.15
printf 'key 183 0\n' >&9
sleep 0.15
printf 'button 275 1\n' >&9
sleep 0.4
RECV_AFTER_INPUT=$(status_b | jget "d['status']['events_recv']")
check "B event counter grew" "$([ "$RECV_AFTER_INPUT" -gt "$RECV_AFTER_WARP" ] && echo 1 || echo 0)" "before=$RECV_AFTER_WARP after=$RECV_AFTER_INPUT"
check "B injected relative motion 5" "$(grep_q '^EVENT 2 0 5$' "$WORK/watch.log")"
check "B injected key F13 press" "$(grep_q '^EVENT 1 183 1$' "$WORK/watch.log")"
check "B injected key F13 release" "$(grep_q '^EVENT 1 183 0$' "$WORK/watch.log")"
check "B injected extra button press" "$(grep_q '^EVENT 1 275 1$' "$WORK/watch.log")"

echo "== release held input on disconnect"
check "A sent data bytes" "$(status_a | jget "1 if d['status']['bytes_sent']>0 else 0")"
check "A counted sent events" "$(status_a | jget "1 if d['status']['events_sent']>0 else 0")"
ctl_a disconnect >/dev/null 2>&1
sleep 0.5
B_IDLE=0
for _ in $(seq 1 40); do
    [ "$(status_b 2>/dev/null | jget "1 if d['status']['session_state']=='idle' else 0" 2>/dev/null)" = "1" ] && B_IDLE=1 && break
    sleep 0.1
done
check "B received button release on disconnect" "$(grep_q '^EVENT 1 275 0$' "$WORK/watch.log")"
check "A session closed" "$(status_a | jget "1 if d['status']['session_peer']=='' else 0")"
check "B no longer receiving" "$B_IDLE"
check "A released its device grab" "$(status_a | jget "1 if d['status']['cursor_remote']=='' else 0")"

echo "== stats snapshot"
status_a | jget "'A: sent=%d events, %d bytes; recv=%d events, %d bytes' % (d['status']['events_sent'], d['status']['bytes_sent'], d['status']['events_recv'], d['status']['bytes_recv'])"
status_b | jget "'B: sent=%d events, %d bytes; recv=%d events, %d bytes' % (d['status']['events_sent'], d['status']['bytes_sent'], d['status']['events_recv'], d['status']['bytes_recv'])"

echo ""
echo "result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
