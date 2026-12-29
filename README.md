# Sideglide

Share one keyboard and mouse across your Linux computers. Move the pointer to the
edge of your screen and it glides onto the computer beside it.

Sideglide is a native Linux alternative to Microsoft Mouse Without Borders.
It is written in [Blood](https://github.com/anomalyco/blood), with a small C
layer for OpenSSL TLS, sockets, evdev capture and uinput injection.

![Sideglide logo](assets/sideglide.png)

## Features

- 2 or more computers on one LAN, TCP port `47820` with TLS 1.2+ (OpenSSL)
- Each computer has its own self-signed certificate (ECDSA P-256). After pairing,
  both sides pin the peer certificate SHA-256 fingerprint. IP addresses are never
  used as identity.
- One-time pairing code: 80 bits from the OS random generator, 16 characters in
  four groups, 120 second expiry, single use, 5 bad tries maximum. The code is
  never sent over the network; both sides prove it with HMAC-SHA-256 bound to both
  certificate fingerprints.
- LAN discovery (UDP broadcast) for presence, plus manual IP entry.
- Mouse motion, left/right/middle and extra buttons, wheel, keyboard keys and
  modifiers. Resolutions may differ.
- Visual layout editor: drag each computer's screen to place it. Touching screens
  share that edge. Entry position scales with the neighbor's resolution.
- Release-all on disconnect or failure, so no key or button stays stuck.
- Background daemon, systemd user service, autostart toggle, native desktop app
  with dark and light themes.
- Overview, Layout, Devices and Settings sections. All settings are stored in
  `$XDG_CONFIG_HOME/sideglide/config.json`.

## Install

Download the release and run the installer:

```sh
curl -fsSL https://raw.githubusercontent.com/Johnnycarriere215/sideglide/main/scripts/install.sh | sh
```

The installer puts everything in `~/.local` (no sudo):

- `~/.local/bin/sideglide`, `sideglide-daemon`, `sideglide-ctl`
- `~/.local/lib/sideglide/` (binaries and `libwgpu_native.so`)
- desktop entry and icon
- `~/.config/systemd/user/sideglide.service` (enabled and started)

For input forwarding, install the udev rule once (it gives only the seat user
access to `/dev/uinput` and `/dev/input/event*`):

```sh
sudo install -m 644 /dev/null /etc/udev/rules.d/70-sideglide.rules   # or copy the file from the release
```

Then copy `70-sideglide.rules` from the release or repository into
`/etc/udev/rules.d/`, run `sudo udevadm control --reload && sudo udevadm trigger`,
and log out and back in. Without the rule the app still pairs and manages devices,
but it cannot capture or inject input. See [docs/PERMISSIONS.md](docs/PERMISSIONS.md).

Arch users can also build from [PKGBUILD](PKGBUILD).

## Pairing

1. On computer A, open Sideglide and click **Create pairing code** (Overview tab).
   A code like `DQFJ-H3G7-CJPD-BXMX` appears for 120 seconds.
2. On computer B, open the **Devices** tab. Enter A's IP address and the code,
   then click **Pair**.
3. Both computers save each other. The connection stays open and is used for
   input forwarding. Later connections are automatic when the pointer crosses
   to a paired screen (if **Connect automatically** is on).

Check status from a terminal with `sideglide-ctl status`.

## How input works

The daemon reads `/dev/input/event*` (evdev) and writes a virtual mouse/keyboard
through `/dev/uinput`. It does not need a compositor plugin. On Hyprland, Sway and
X11 it can also place the remote pointer exactly at the entry point with the
compositor's own tool (`hyprctl`, `swaymsg`, `xdotool`); otherwise relative motion
still works but the entry point is wherever the remote cursor was.

Clipboard sync is listed in Settings as a future item. It is stored but not active.

## Limitations (honest list)

- Tested on two daemon instances on one CachyOS/Arch machine (loopback TLS):
  pairing, bad-code rejection, fingerprint pinning, reconnect, config save,
  handshake state. Real two-machine input forwarding and discovery broadcast were
  not tested on separate physical computers in this environment.
- evdev capture could not be tested here because the build user was not in the
  `input` group and had no udev rule. `/dev/uinput` injection opened successfully.
- No tray icon yet. The daemon runs as a user service; the app is a normal window.
- Clipboard sync, file sync and remote desktop are out of scope.
- Wayland compositors without a cursor-warp tool get relative motion only.

## Development

Build prerequisites (Arch): `clang`, `openssl`, `dbus`, `wayland`, `xkbcommon`,
`freetype2`, `harfbuzz`, `fontconfig`, `vulkan`, and Blood 0.0.26 at `~/.local/blood`.

```sh
export PATH="$HOME/.local/blood:$PATH"
blood check
blood test
BLOOD_CC=/path/to/wgpu-clang blood build sideglide.ui.main -o build/sideglide
blood build sideglide.daemon.main -o build/sideglide-daemon
blood build sideglide.ctl.main -o build/sideglide-ctl
```

`vendor/` holds the Blood `ui` toolkit and its local packages, with wgpu-native
headers and library, because Blood refuses headers outside an external package root.

Layout of the code:

| Path | Role |
|---|---|
| `core.blood` + `core_tests.blood` | config model, layout math, pairing rules, framing, input state |
| `native/sg_native.c`, `native/sg_input.c` | OpenSSL TLS/certs/random, sockets, evdev/uinput |
| `native.blood` | typed FFI bindings |
| `daemon.blood` | discovery, pairing, sessions, forwarding, control socket |
| `control.blood`, `ctl.blood` | control protocol client and CLI |
| `ui.blood` | Blood native UI |
| `assets/`, `udev/`, `systemd/`, `PKGBUILD`, `scripts/install.sh` | packaging |

See [docs/TESTING.md](docs/TESTING.md) for what was tested and how.

## License

MIT. See [LICENSE](LICENSE).
