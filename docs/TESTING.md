# Testing

Tests are split by what really ran. This file records the state after the
v0.1.0 test round (2026-12-29) on one CachyOS/Arch Linux x86_64 machine.

## Automated tests (real, pass)

`blood test sideglide.core` runs 10 tests in `core_tests.blood`:

- pairing code encoding, normalization and constant-time compare
- pairing expiry, single use and five-attempt limit
- frame header round trip and rejection of bad magic/oversized payloads
- event encoding/decoding and batch round trip
- held-button/key state and release-all
- layout edge math: right/left/top/bottom, resolution scaling, partial overlap,
  corner inclusion, no neighbor cases
- config helpers and JSON round trip

Run: `blood check && blood test sideglide.core` in the repository root. Do not
run bare `blood test` here; it also picks up the vendored UI test suite and
times out.

## Two-daemon loopback test (`scripts/test-loopback.sh`)

Two real daemon processes with separate `XDG_CONFIG_HOME`, `XDG_RUNTIME_DIR` and
ports (`127.0.0.1:47920` and `127.0.0.1:47930`), discovery off. Result: 26 / 26
passed.

1. Both daemons start and create a self-signed identity with a 64-hex SHA-256
   fingerprint. A and B have different fingerprints.
2. `pair-start` on A returns a 19-character code.
3. `pair-join` from B with a wrong code fails, and B still has no peers.
4. `pair-join` from B with the real code succeeds. Both sides save the peer with
   its certificate fingerprint, place it at `(width, 0)`, and show the session
   connected. B's `discovery=false` is not overwritten.
5. B quits. A drops the session. B restarts with no session. `connect` from B
   reconnects with the pinned certificate; both sides show the session; B counts
   the reconnect.
6. `disconnect` from B clears both sessions. `forget` removes A from B, while A
   still lists B as paired.

These tests use real TLS handshakes, real OpenSSL, real config files and the
real control socket.

## Real input forwarding test (`scripts/test-input-loopback.sh`)

Requires the udev rule (read `/dev/input/event*`, write `/dev/uinput`). Runs two
daemons on loopback ports 47940 and 47950. Result: 22 / 22 passed.

- `tests/sg_input_probe.c` creates a synthetic uinput device named
  `Sideglide Test Source` (mode `source`) and opens virtual devices named
  `Sideglide Virtual Input` to print received events (mode `watch`).
- Daemon A captures the test source. Daemon B ignores that device
  (`SIDEGLIDE_IGNORE_INPUT="Sideglide Test Source"`) and has cursor warping
  disabled (`SIDEGLIDE_NO_WARP=1`).
- Both daemons report `input_capture=true` and `input_virtual=true`.
- After pairing, the test sends motion across A's right edge. A enters sending
  state, B enters `remote-control` state and receives the warp events.
- Forwarded events arrive on B's virtual device: relative motion `5`,
  key `F13` press and release (`code 183`), extra button press (`BTN_SIDE`,
  `code 275`).
- On `ctl_a disconnect`, B injects the held button release before the session
  closes; A's session closes, A releases its device grab, and B returns to idle
  and keeps answering control requests.
- Final stats in the last run: A sent 7 events / 613 bytes and received 469
  bytes; B received 7 events / 613 bytes.

The test briefly grabs the real input devices for about 1–2 seconds and injects
only unused keys/buttons.

## Benchmark (`scripts/bench-loopback.sh`)

Real measurements from the same environment; raw data in
[bench-results.json](bench-results.json). See the README for charts.

| Measurement | Result |
|---|---|
| Pairing | 12 ms |
| Reconnect with pinned certificate | 11 ms |
| Ping RTT | 2 ms |
| Key event latency (60 samples) | min 5.1, median 5.5, p95 6.4, max 8.0 ms |
| Bytes per key event on the wire | 15.75 |
| Event delivery, 100 Hz | 299 / 300 |
| Event delivery, 250 Hz | 300 / 300 |
| Event delivery, 500 Hz | 300 / 300 |
| Event delivery, 1000 Hz | 300 / 300 |
| Idle CPU per daemon | 1.4 % |
| RSS | 12.3 MiB (A), 13.6 MiB (B) |
| Binary sizes | daemon 487 KiB, ctl 331 KiB, UI 1.77 MiB |

At 100 Hz one event of 300 did not reach daemon A's event counter in each run;
the cause was not identified. These are loopback numbers on one machine. They do
not include physical network latency or a second machine's hardware.

## Bugs found and fixed in this test round

- `sg_tls_close` could block on `SSL_shutdown`; it now sets 100 ms socket
  timeouts first.
- Session timeout used unsigned subtraction and trapped on underflow; it now
  compares `now_ms() > last_seen_ms + 10000`.
- `input_poll` FFI arguments were declared in the wrong order; capture read
  nothing.
- Daemon B died silently after a peer disconnect: writing the goodbye frame to a
  socket the peer had just closed raised `SIGPIPE`. The native shim now ignores
  `SIGPIPE`.
- The daemon polled a session for up to 5 ms before reading local input, which
  lost events from a fast input stream. It now polls input first and uses
  shorter idle waits; latency dropped from about 10 ms to about 5.5 ms in the
  loopback benchmark.

## Not tested on this machine

- Two physical computers on a LAN and UDP discovery broadcast between them.
- Real physical mouse/keyboard input forwarding; the source was a synthetic
  uinput device. Real `/dev/input/event*` capture opened and the daemons
  reported `capture=true virtual=true`.
- Cursor warp commands under Hyprland/Sway/X11 during a live transfer; the
  receiver ran with `SIDEGLIDE_NO_WARP=1`.
- Tray icon: not implemented.
- Visual checks: the app window opened on Hyprland and the Overview tab was
  reviewed by screenshot. Layout, Devices and Settings tabs were not clicked
  through.
- `makepkg` build from `PKGBUILD`.
