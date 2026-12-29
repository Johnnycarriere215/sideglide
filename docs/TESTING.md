# Testing

Tests are split by what really ran. This file records the state at v0.1.0.

## Automated tests (real, pass)

`blood test` runs 10 tests in `core_tests.blood`:

- pairing code encoding, normalization and constant-time compare
- pairing expiry, single use and five-attempt limit
- frame header round trip and rejection of bad magic/oversized payloads
- event encoding/decoding and batch round trip
- held-button/key state and release-all
- layout edge math: right/left/top/bottom, resolution scaling, partial overlap,
  corner inclusion, no neighbor cases
- config helpers and JSON round trip

Run: `blood check && blood test` in the repository root.

## Simulated two-computer tests on one machine (real processes, loopback)

Two daemon instances ran with separate `XDG_CONFIG_HOME`, `XDG_RUNTIME_DIR` and
ports (`127.0.0.1:47920` and `127.0.0.1:47930`), discovery off:

1. Both daemons started and opened a self-signed identity.
2. `sideglide-ctl pair-start` on A returned a code.
3. `pair-join` from B with a wrong code failed: "Wrong or expired pairing code."
4. `pair-join` from B with the real code succeeded. Both sides saved the peer with
   its certificate fingerprint, placed it at `(width, 0)`, and showed
   `Session: connected`.
5. `pair-start` again issues a new single-use code; pair-cancel clears it.

These tests used real TLS handshakes, real OpenSSL, real config files and the real
control socket.

## Not tested on this machine

- Two physical computers on a LAN and UDP discovery broadcast between them.
- evdev capture and forwarding of real mouse/keyboard events. The build user could
  not read `/dev/input/event*` (no `input` group, no udev rule). Virtual uinput
  device creation/write opened successfully (`Virtual input: true`).
- Cursor warp commands under Hyprland/Sway/X11 during a live transfer.
- Reconnect after the peer restarts was not re-run on the final build.
- Tray icon: not implemented.
- Visual checks: the app window opened on Hyprland and the Overview tab was
  reviewed by screenshot. Layout, Devices and Settings tabs were not clicked
  through in this environment.
