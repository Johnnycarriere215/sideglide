#!/bin/bash
# Sideglide loopback test: runs two real daemon processes on one machine with
# separate config/runtime dirs and checks pairing, bad-code rejection, reconnect
# after a peer restart, disconnect and forget.
#
# Usage: scripts/test-loopback.sh [bin-dir]
#   bin-dir defaults to ./build (must contain sideglide-daemon and sideglide-ctl)
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="${1:-$ROOT/build}"
DAEMON="$BIN/sideglide-daemon"
CTL="$BIN/sideglide-ctl"
WORK="${SIDEGLIDE_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/sideglide-loop.XXXXXX")}"
PORT_A=47920
PORT_B=47930
PASS=0
FAIL=0

for f in "$DAEMON" "$CTL"; do
    if [ ! -x "$f" ]; then
        echo "missing binary: $f (build it first)" >&2
        exit 2
    fi
done

mkdir -p "$WORK/a/config/sideglide" "$WORK/a/run" "$WORK/b/config/sideglide" "$WORK/b/run"
cat > "$WORK/a/config/sideglide/config.json" <<EOF
{"device_id":"machine-a","device_name":"Desk A","port":$PORT_A,"bind_address":"127.0.0.1","width":1920,"height":1080,"discovery":false,"auto_connect":true,"keyboard":true,"scroll":true}
EOF
cat > "$WORK/b/config/sideglide/config.json" <<EOF
{"device_id":"machine-b","device_name":"Laptop B","port":$PORT_B,"bind_address":"127.0.0.1","width":2560,"height":1440,"discovery":false,"auto_connect":true,"keyboard":true,"scroll":true}
EOF

APID=""
BPID=""
cleanup() {
    [ -n "$APID" ] && kill "$APID" 2>/dev/null
    [ -n "$BPID" ] && kill "$BPID" 2>/dev/null
    wait 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

start_a() {
    XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$DAEMON" >"$WORK/a.log" 2>&1 &
    APID=$!
    for _ in $(seq 1 40); do
        XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$CTL" ping >/dev/null 2>&1 && return 0
        sleep 0.1
    done
    return 1
}
start_b() {
    XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$DAEMON" >"$WORK/b.log" 2>&1 &
    BPID=$!
    for _ in $(seq 1 40); do
        XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$CTL" ping >/dev/null 2>&1 && return 0
        sleep 0.1
    done
    return 1
}
ctl_a() { XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$CTL" "$@"; }
ctl_b() { XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$CTL" "$@"; }
status_a() { ctl_a status --json; }
status_b() { ctl_b status --json; }
jget() { python3 -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1],{'d':d}))" "$1"; }

check() {
    local name="$1" ok="$2" detail="${3:-}"
    if [ "$ok" = "1" ]; then
        PASS=$((PASS + 1))
        echo "PASS  $name"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL  $name ${detail:+($detail)}"
    fi
}

wait_for() {
    # wait_for <seconds> <command...>
    local secs="$1"; shift
    local i=0
    while [ "$i" -lt $((secs * 10)) ]; do
        "$@" >/dev/null 2>&1 && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

echo "work dir: $WORK"
echo "== start A and B"
start_a; RC_A=$?
start_b; RC_B=$?
check "daemon A starts" "$([ "$RC_A" -eq 0 ] && echo 1 || echo 0)"
check "daemon B starts" "$([ "$RC_B" -eq 0 ] && echo 1 || echo 0)"
FP_A=$(status_a | jget "d['status']['cert_fp']")
FP_B=$(status_b | jget "d['status']['cert_fp']")
check "A has a 64-hex certificate fingerprint" "$([ ${#FP_A} -eq 64 ] && echo 1 || echo 0)" "$FP_A"
check "B has a 64-hex certificate fingerprint" "$([ ${#FP_B} -eq 64 ] && echo 1 || echo 0)" "$FP_B"
check "A and B have different identities" "$([ "$FP_A" != "$FP_B" ] && echo 1 || echo 0)"

echo "== pairing code and bad code"
CODE=$(ctl_a pair-start --json | jget "d['code']")
check "pair-start returns a 19-char code" "$([ ${#CODE} -eq 19 ] && echo 1 || echo 0)" "$CODE"
ctl_b pair-join 127.0.0.1 0000-0000-0000-0000 "$PORT_A" >/dev/null 2>&1
BAD_RC=$?
check "wrong code is rejected" "$([ "$BAD_RC" -ne 0 ] && echo 1 || echo 0)"
check "B still has no peers after bad code" "$(status_b | jget "1 if len(d['status']['peers'])==0 else 0")"

echo "== good code"
ctl_b pair-join 127.0.0.1 "$CODE" "$PORT_A" >/dev/null 2>&1
check "pair-join succeeds" "$([ $? -eq 0 ] && echo 1 || echo 0)"
check "A saved B with B's fingerprint" "$(status_a | jget "1 if any(p['id']=='machine-b' and p['fp']=='$FP_B' and p['connected'] for p in d['status']['peers']) else 0")"
check "B saved A with A's fingerprint" "$(status_b | jget "1 if any(p['id']=='machine-a' and p['fp']=='$FP_A' and p['connected'] for p in d['status']['peers']) else 0")"
check "A shows session connected to B" "$(status_a | jget "1 if d['status']['session_peer']=='machine-b' else 0")"
check "B placed A to the right of its screen" "$(status_b | jget "1 if [p for p in d['status']['peers'] if p['id']=='machine-a'][0]['x']==2560 else 0")"
check "B disabled discovery was not overwritten" "$(status_b | jget "1 if d['status']['discovery']==False else 0")"

echo "== peer restart and reconnect"
ctl_b quit >/dev/null 2>&1
for _ in $(seq 1 80); do
    kill -0 "$BPID" 2>/dev/null || break
    sleep 0.1
done
wait "$BPID" 2>/dev/null
BPID=""
check "A drops the session after B quits" "$(wait_for 5 sh -c "XDG_CONFIG_HOME='$WORK/a/config' XDG_RUNTIME_DIR='$WORK/a/run' '$CTL' status --json | python3 -c \"import sys,json; d=json.load(sys.stdin); sys.exit(0 if d['status']['session_peer']=='' else 1)\"" && echo 1 || echo 0)"
start_b; RC_RESTART=$?
check "B restarts" "$([ "$RC_RESTART" -eq 0 ] && echo 1 || echo 0)"
check "restarted B has no session yet" "$(status_b | jget "1 if d['status']['session_peer']=='' else 0")"
ctl_b connect machine-a >/dev/null 2>&1
CONN_RC=$?
check "B reconnects to A with pinned certificate" "$([ "$CONN_RC" -eq 0 ] && echo 1 || echo 0)"
check "B session peer is A after reconnect" "$(status_b | jget "1 if d['status']['session_peer']=='machine-a' else 0")"
check "A session peer is B after reconnect" "$(wait_for 3 sh -c "XDG_CONFIG_HOME='$WORK/a/config' XDG_RUNTIME_DIR='$WORK/a/run' '$CTL' status --json | python3 -c \"import sys,json; d=json.load(sys.stdin); sys.exit(0 if d['status']['session_peer']=='machine-b' else 1)\"" && echo 1 || echo 0)"
check "reconnect counted on B" "$(status_b | jget "1 if d['status']['reconnects']>=1 else 0")"

echo "== disconnect and forget"
ctl_b disconnect >/dev/null 2>&1
check "disconnect clears B session" "$(status_b | jget "1 if d['status']['session_peer']=='' else 0")"
check "disconnect clears A session" "$(wait_for 3 sh -c "XDG_CONFIG_HOME='$WORK/a/config' XDG_RUNTIME_DIR='$WORK/a/run' '$CTL' status --json | python3 -c \"import sys,json; d=json.load(sys.stdin); sys.exit(0 if d['status']['session_peer']=='' else 1)\"" && echo 1 || echo 0)"
ctl_b forget machine-a >/dev/null 2>&1
check "forget removes A from B" "$(status_b | jget "1 if len(d['status']['peers'])==0 else 0")"
check "B still has A's old session closed" "$(status_b | jget "1 if d['status']['session_peer']=='' else 0")"
check "A still lists B as paired" "$(status_a | jget "1 if len(d['status']['peers'])==1 else 0")"

ctl_a quit >/dev/null 2>&1
ctl_b quit >/dev/null 2>&1
APID=""
BPID=""
echo ""
echo "result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
