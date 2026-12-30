#!/bin/bash
# Sideglide loopback benchmark. Measures real numbers on one machine:
# pairing and reconnect time, event latency from a synthetic uinput source
# through TLS to the peer's virtual device, throughput, bytes per event,
# idle daemon CPU and memory, and binary sizes.
#
# Needs the same permissions as scripts/test-input-loopback.sh (read
# /dev/input/event*, write /dev/uinput). B has cursor warping disabled.
# Usage: scripts/bench-loopback.sh [bin-dir]
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="${1:-$ROOT/build}"
DAEMON="$BIN/sideglide-daemon"
CTL="$BIN/sideglide-ctl"
WORK="${SIDEGLIDE_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/sideglide-bench.XXXXXX")}"
OUT="${SIDEGLIDE_BENCH_OUT:-$ROOT/docs/bench-results.json}"
PORT_A=47960
PORT_B=47970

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
    [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
    [ -n "$SRC_PID" ] && kill "$SRC_PID" 2>/dev/null
    [ -n "$BPID" ] && XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$CTL" quit >/dev/null 2>&1
    [ -n "$APID" ] && XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$CTL" quit >/dev/null 2>&1
    sleep 0.2
    [ -n "$BPID" ] && kill "$BPID" 2>/dev/null
    [ -n "$APID" ] && kill "$APID" 2>/dev/null
    wait 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

ctl_a() { XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$CTL" "$@"; }
ctl_b() { XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$CTL" "$@"; }
jget() { python3 -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1],{'d':d}))" "$1"; }

if ! clang -O2 -Wall -Wextra -o "$WORK/probe" "$ROOT/tests/sg_input_probe.c" 2>"$WORK/probe.err"; then
    cat "$WORK/probe.err"; exit 2
fi

mkfifo "$WORK/cmds"
"$WORK/probe" source < "$WORK/cmds" > "$WORK/source.log" 2> "$WORK/source.err" &
SRC_PID=$!
exec 9>"$WORK/cmds"
for _ in $(seq 1 40); do
    grep -q "^ready" "$WORK/source.log" 2>/dev/null && break
    sleep 0.1
done
sleep 0.8

XDG_CONFIG_HOME="$WORK/a/config" XDG_RUNTIME_DIR="$WORK/a/run" "$DAEMON" > "$WORK/a.log" 2>&1 &
APID=$!
SIDEGLIDE_IGNORE_INPUT="Sideglide Test Source" SIDEGLIDE_NO_WARP=1 XDG_CONFIG_HOME="$WORK/b/config" XDG_RUNTIME_DIR="$WORK/b/run" "$DAEMON" > "$WORK/b.log" 2>&1 &
BPID=$!
for _ in $(seq 1 40); do
    ctl_a ping >/dev/null 2>&1 && ctl_b ping >/dev/null 2>&1 && break
    sleep 0.1
done

CODE=$(ctl_a pair-start --json | jget "d['code']")
PAIR_T0=$(date +%s%N)
ctl_b pair-join 127.0.0.1 "$CODE" "$PORT_A" >/dev/null 2>&1 || { echo "pair-join failed" >&2; exit 1; }
PAIR_T1=$(date +%s%N)
PAIR_MS=$(( (PAIR_T1 - PAIR_T0) / 1000000 ))

# Measure a pinned-certificate reconnect after a clean disconnect.
ctl_b disconnect >/dev/null 2>&1
for _ in $(seq 1 40); do
    [ "$(ctl_a status --json | jget "d['status']['session_peer']")" = "" ] && break
    sleep 0.1
done
CONN_T0=$(date +%s%N)
ctl_b connect machine-a >/dev/null 2>&1 || { echo "connect failed" >&2; exit 1; }
CONN_T1=$(date +%s%N)
CONN_MS=$(( (CONN_T1 - CONN_T0) / 1000000 ))
for _ in $(seq 1 40); do
    [ "$(ctl_a status --json | jget "d['status']['session_peer']")" = "machine-b" ] && break
    sleep 0.1
done

# Wait for a ping round trip measurement.
for _ in $(seq 1 60); do
    [ "$(ctl_a status --json | jget "d['status']['rtt_ms']")" -gt 0 ] && break
    sleep 0.1
done
RTT_A=$(ctl_a status --json | jget "d['status']['rtt_ms']")
RTT_B=$(ctl_b status --json | jget "d['status']['rtt_ms']")

# Enter remote control on B.
printf 'move 2100 0\n' >&9
for _ in $(seq 1 40); do
    [ "$(ctl_b status --json | jget "d['status']['session_state']")" = "remote-control" ] && break
    sleep 0.1
done
if [ "$(ctl_b status --json | jget "d['status']['session_state']")" != "remote-control" ]; then
    echo "B did not enter remote-control state" >&2
    exit 1
fi

"$WORK/probe" watch 25 > "$WORK/watch.log" 2> "$WORK/watch.err" &
WATCH_PID=$!
sleep 0.5

DAEMON_SIZE=$(stat -c %s "$DAEMON")
CTL_SIZE=$(stat -c %s "$CTL")
UI_SIZE=0
[ -x "$BIN/sideglide" ] && UI_SIZE=$(stat -c %s "$BIN/sideglide")

SIDEGLIDE_BENCH_PAIR_MS="$PAIR_MS" \
SIDEGLIDE_BENCH_CONN_MS="$CONN_MS" \
SIDEGLIDE_BENCH_RTT_A="$RTT_A" \
SIDEGLIDE_BENCH_RTT_B="$RTT_B" \
SIDEGLIDE_BENCH_DAEMON_SIZE="$DAEMON_SIZE" \
SIDEGLIDE_BENCH_CTL_SIZE="$CTL_SIZE" \
SIDEGLIDE_BENCH_UI_SIZE="$UI_SIZE" \
SIDEGLIDE_BENCH_APID="$APID" \
SIDEGLIDE_BENCH_BPID="$BPID" \
SIDEGLIDE_BENCH_FIFO="$WORK/cmds" \
SIDEGLIDE_BENCH_PROBE="$WORK/probe" \
SIDEGLIDE_BENCH_CTL="$CTL" \
SIDEGLIDE_BENCH_WORK="$WORK" \
SIDEGLIDE_BENCH_OUT="$OUT" \
python3 - <<'PY'
import json, os, select, statistics, subprocess, sys, time

env = os.environ
work = env["SIDEGLIDE_BENCH_WORK"]
ctl = env["SIDEGLIDE_BENCH_CTL"]

def ctl_status(side):
    e = dict(os.environ)
    e["XDG_CONFIG_HOME"] = f"{work}/{side}/config"
    e["XDG_RUNTIME_DIR"] = f"{work}/{side}/run"
    out = subprocess.check_output([ctl, "status", "--json"], env=e)
    return json.loads(out)["status"]

def read_proc_cpu(pid):
    with open(f"/proc/{pid}/stat") as f:
        parts = f.read().split()
    return int(parts[13]) + int(parts[14])

def read_rss_kb(pid):
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0

fifo = os.open(env["SIDEGLIDE_BENCH_FIFO"], os.O_WRONLY | os.O_NONBLOCK)
watch = subprocess.Popen([env["SIDEGLIDE_BENCH_PROBE"], "watch", "35"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True, bufsize=1)
fd = watch.stdout.fileno()

def drain_watch(timeout=0.2):
    lines = []
    deadline = time.monotonic() + timeout
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            break
        r, _, _ = select.select([fd], [], [], left)
        if not r:
            break
        line = watch.stdout.readline()
        if not line:
            break
        lines.append(line.strip())
    return lines

# wait for watcher devices
t0 = time.monotonic()
while time.monotonic() - t0 < 2:
    lines = drain_watch(0.1)
    if any(l.startswith("WATCH ") for l in lines):
        break
time.sleep(0.3)
drain_watch(0.05)

# Warm up one event pair.
os.write(fifo, b"key 183 1\n")
t0 = time.monotonic()
got = False
while time.monotonic() - t0 < 1:
    for l in drain_watch(0.02):
        if l.startswith("EVENT 1 183 "):
            got = True
    if got:
        break
os.write(fifo, b"key 183 0\n")
time.sleep(0.1)
drain_watch(0.05)

# Latency: one key event at a time, measured write -> injected event seen.
samples = []
for i in range(60):
    val = 1 if i % 2 == 0 else 0
    t_start = time.perf_counter()
    os.write(fifo, f"key 183 {val}\n".encode())
    seen = False
    deadline = t_start + 1.0
    while time.perf_counter() < deadline:
        for l in drain_watch(0.005):
            if l.startswith("EVENT 1 183 "):
                seen = True
                break
        if seen:
            break
    if seen:
        samples.append((time.perf_counter() - t_start) * 1000.0)
    time.sleep(0.005)
time.sleep(0.1)
drain_watch(0.05)

# Throughput: paced key-event streams at several rates (like mouse report
# rates). Each rate sends 300 events; count what reaches the peer's virtual
# device. Events dropped before the daemon reads them are lost in the kernel
# evdev queue, so the sender paces to the requested rate.
rate_tests = []
bytes_per_event_samples = []
for hz in (100, 250, 500, 1000):
    N = 300
    received = 0
    drain_watch(0.05)
    before_b = ctl_status("b")
    before_a = ctl_status("a")
    t_start = time.perf_counter()
    interval = 1.0 / hz
    for i in range(N):
        os.write(fifo, f"key 183 {i % 2}\n".encode())
        for l in drain_watch(0.0005):
            if l.startswith("EVENT 1 183 "):
                received += 1
        # Pace from the actual write time, with no catch-up bursts.
        t_next = time.perf_counter() + interval
        while time.perf_counter() < t_next:
            time.sleep(min(0.0005, max(0.0, t_next - time.perf_counter())))
    t_sent = time.perf_counter()
    deadline = t_sent + 2.0
    while received < N and time.perf_counter() < deadline:
        for l in drain_watch(0.01):
            if l.startswith("EVENT 1 183 "):
                received += 1
    elapsed = time.perf_counter() - t_start
    after_b = ctl_status("b")
    after_a = ctl_status("a")
    a_sent = after_a["events_sent"] - before_a["events_sent"]
    b_recv = after_b["events_recv"] - before_b["events_recv"]
    b_bytes = after_b["bytes_recv"] - before_b["bytes_recv"]
    if b_recv > 0:
        bytes_per_event_samples.append(b_bytes / b_recv)
    rate_tests.append({
        "target_hz": hz,
        "attempted": N,
        "received": received,
        "lost": N - received,
        "seconds": round(elapsed, 4),
        "received_per_s": round(received / elapsed, 1) if elapsed > 0 else 0,
        "a_events_sent": a_sent,
        "b_events_recv": b_recv,
    })
    time.sleep(0.1)
    drain_watch(0.05)
bytes_per_event = statistics.mean(bytes_per_event_samples) if bytes_per_event_samples else 0.0
best = [t for t in rate_tests if t["lost"] == 0]
best_hz = max([t["target_hz"] for t in best]) if best else 0

# Idle daemons: sample CPU over 5 seconds and RSS.
a_pid = int(env["SIDEGLIDE_BENCH_APID"])
b_pid = int(env["SIDEGLIDE_BENCH_BPID"])
time.sleep(1.0)
cpu_a0 = read_proc_cpu(a_pid); cpu_b0 = read_proc_cpu(b_pid)
time.sleep(5.0)
cpu_a1 = read_proc_cpu(a_pid); cpu_b1 = read_proc_cpu(b_pid)
clk = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
idle_cpu_a = (cpu_a1 - cpu_a0) / clk / 5.0 * 100.0
idle_cpu_b = (cpu_b1 - cpu_b0) / clk / 5.0 * 100.0
rss_a = read_rss_kb(a_pid)
rss_b = read_rss_kb(b_pid)

watch.terminate()
try:
    watch.wait(timeout=1)
except Exception:
    watch.kill()
os.close(fifo)

lat_sorted = sorted(samples)
def pct(p):
    if not lat_sorted:
        return 0.0
    idx = min(len(lat_sorted) - 1, int(round((p / 100.0) * (len(lat_sorted) - 1))))
    return lat_sorted[idx]

res = {
    "date": time.strftime("%Y-%m-%d"),
    "machine": "one Linux machine, two daemon processes on 127.0.0.1 TLS loopback",
    "pair_ms": int(env["SIDEGLIDE_BENCH_PAIR_MS"]),
    "reconnect_ms": int(env["SIDEGLIDE_BENCH_CONN_MS"]),
    "ping_rtt_ms_a": int(env["SIDEGLIDE_BENCH_RTT_A"]),
    "ping_rtt_ms_b": int(env["SIDEGLIDE_BENCH_RTT_B"]),
    "latency_samples": len(samples),
    "latency_min_ms": round(min(samples), 3) if samples else 0,
    "latency_median_ms": round(statistics.median(samples), 3) if samples else 0,
    "latency_p95_ms": round(pct(95), 3),
    "latency_max_ms": round(max(samples), 3) if samples else 0,
    "latency_mean_ms": round(statistics.mean(samples), 3) if samples else 0,
    "rate_tests": rate_tests,
    "highest_lossless_rate_hz": best_hz,
    "bytes_per_event": round(bytes_per_event, 2),
    "idle_cpu_percent_a": round(idle_cpu_a, 2),
    "idle_cpu_percent_b": round(idle_cpu_b, 2),
    "rss_kb_a": rss_a,
    "rss_kb_b": rss_b,
    "binary_bytes_daemon": int(env["SIDEGLIDE_BENCH_DAEMON_SIZE"]),
    "binary_bytes_ctl": int(env["SIDEGLIDE_BENCH_CTL_SIZE"]),
    "binary_bytes_ui": int(env["SIDEGLIDE_BENCH_UI_SIZE"]),
}
with open(env["SIDEGLIDE_BENCH_OUT"], "w") as f:
    json.dump(res, f, indent=2)
    f.write("\n")
print(json.dumps(res, indent=2))
PY
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "benchmark failed" >&2
    exit "$rc"
fi
