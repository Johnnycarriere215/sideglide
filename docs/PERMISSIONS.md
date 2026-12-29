# Permissions

Sideglide never runs as root. It needs two device permissions for input forwarding.

## 1. `/dev/uinput` (virtual mouse and keyboard)

Check current access:

```sh
test -w /dev/uinput && echo writable || echo "not writable"
```

On many Arch systems the seat user already gets an ACL (`getfacl /dev/uinput`).
If not, install the udev rule from `udev/70-sideglide.rules`:

```sh
sudo cp udev/70-sideglide.rules /etc/udev/rules.d/70-sideglide.rules
sudo udevadm control --reload
sudo udevadm trigger
```

The rule tags `uinput` with `uaccess`, which grants only the active local seat
session, not every user on the system.

## 2. `/dev/input/event*` (read local input)

Check current access:

```sh
test -r /dev/input/event0 && echo readable || echo "not readable"
```

The same udev rule tags `input/event*` with `uaccess`. After installing it, log out
and back in so the new rule applies to your session.

Alternative without udev: add your user to the `input` group
(`sudo usermod -aG input $USER`, then log out and back in). That group can read all
input devices, so the udev rule is narrower and recommended.

## What happens without permissions

The daemon starts normally. Status shows `Input capture: false` or
`Virtual input: false` with the reason. Pairing, device management, layout editing,
TLS sessions and status all still work. Input forwarding is disabled until the
permissions are present and the daemon is restarted.

## Removing

- Delete `/etc/udev/rules.d/70-sideglide.rules` and run `sudo udevadm control --reload`.
- `scripts/install.sh --uninstall` removes the user files, service, desktop entry and icon.
