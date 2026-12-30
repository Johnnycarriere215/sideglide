#!/bin/sh
# Sideglide installer for Omarchy (Arch-based, Hyprland) and other Arch desktops.
# Removes old Sideglide files first, installs runtime packages, installs the
# release, installs the udev rule, then starts the daemon and opens the app.
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/Johnnycarriere215/sideglide/main/scripts/install-omarchy.sh | sh
# Options:
#   SIDEGLIDE_VERSION=v0.1.0   release tag to install (default: v0.1.0)
#   SIDEGLIDE_NO_LAUNCH=1      do not open the app at the end
#   SIDEGLIDE_NO_UDEV=1        do not touch the udev rule
set -eu

OWNER="Johnnycarriere215"
REPO="sideglide"
VERSION="${SIDEGLIDE_VERSION:-v0.1.0}"
PREFIX="${SIDEGLIDE_PREFIX:-$HOME/.local}"
BIN="$PREFIX/bin"
LIB="$PREFIX/lib/sideglide"
APPS="$PREFIX/share/applications"
ICONBASE="$PREFIX/share/icons/hicolor"
UNITS="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
BASE="https://github.com/$OWNER/$REPO/releases/download/$VERSION"
ARCHIVE="sideglide-$VERSION-linux-x86_64.tar.gz"
UDEV_DST="/etc/udev/rules.d/70-sideglide.rules"
PKGS="openssl wayland libxkbcommon libxcb freetype2 harfbuzz fontconfig vulkan-icd-loader vulkan-intel vulkan-swrast dbus"

if [ "$(id -u)" = "0" ]; then
    echo "Do not run this as root. Sideglide installs for your user only." >&2
    exit 1
fi

for tool in curl tar sha256sum; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing required tool: $tool" >&2
        exit 1
    fi
done

uname_s=$(uname -sm)
if [ "$uname_s" != "Linux x86_64" ]; then
    echo "This installer supports Linux x86_64 only (found: $uname_s)." >&2
    exit 1
fi

# 1. Remove old Sideglide files from earlier installs.
echo "Removing old Sideglide files ..."
if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now sideglide.service 2>/dev/null || true
fi
pkill -x sideglide 2>/dev/null || true
pkill -x sideglide-daemon 2>/dev/null || true
rm -f "$BIN/sideglide" "$BIN/sideglide-daemon" "$BIN/sideglide-ctl" "$BIN/sideglide-tray"
rm -rf "$LIB" "$PREFIX/share/sideglide" "$HOME/.local/share/sideglide" "$HOME/.cache/sideglide"
rm -f "$APPS/sideglide.desktop" "$UNITS/sideglide.service"
rm -f "$ICONBASE"/*/apps/sideglide.png
# Old desktop entries or wrappers that pointed to removed binaries.
rm -f "$HOME/.local/share/applications/sideglide-tray.desktop"
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APPS" 2>/dev/null || true
fi

# 2. Install runtime packages with pacman (Omarchy ships omarchy-pkg-install).
missing=""
for p in $PKGS; do
    if ! pacman -Qq "$p" >/dev/null 2>&1; then
        missing="$missing $p"
    fi
done
if [ -n "$missing" ]; then
    # shellcheck disable=SC2086
    if command -v omarchy-pkg-install >/dev/null 2>&1; then
        echo "Installing packages:$missing"
        omarchy-pkg-install $missing || true
    elif command -v sudo >/dev/null 2>&1; then
        echo "Installing packages:$missing"
        # shellcheck disable=SC2086
        sudo pacman -S --needed --noconfirm $missing || true
    else
        echo "Missing packages:$missing"
        echo "Run this first: sudo pacman -S --needed$missing"
        exit 1
    fi
    for p in $missing; do
        if ! pacman -Qq "$p" >/dev/null 2>&1; then
            echo "Package still missing: $p" >&2
            exit 1
        fi
    done
fi

# 3. Download and verify the release.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/sideglide.XXXXXX")
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

echo "Downloading Sideglide $VERSION ..."
curl -fsSL "$BASE/$ARCHIVE" -o "$tmp/$ARCHIVE" || {
    echo "Download failed: $BASE/$ARCHIVE" >&2
    exit 1
}
curl -fsSL "$BASE/SHA256SUMS.txt" -o "$tmp/SHA256SUMS.txt" || {
    echo "Download failed: SHA256SUMS.txt" >&2
    exit 1
}
(
    cd "$tmp"
    line=$(grep "  $ARCHIVE\$" SHA256SUMS.txt || true)
    if [ -z "$line" ]; then
        echo "Checksum for $ARCHIVE is missing." >&2
        exit 1
    fi
    printf '%s\n' "$line" | sha256sum -c - >/dev/null
)
echo "Checksum OK."
tar -xzf "$tmp/$ARCHIVE" -C "$tmp"
SRC="$tmp/sideglide-$VERSION"
if [ ! -x "$SRC/sideglide-daemon" ] || [ ! -x "$SRC/sideglide" ]; then
    echo "Archive layout is not what the installer expects." >&2
    exit 1
fi

# 4. Install files into ~/.local.
mkdir -p "$BIN" "$LIB" "$APPS" "$ICONBASE/256x256/apps" "$UNITS"
cp "$SRC/sideglide" "$SRC/sideglide-daemon" "$SRC/sideglide-ctl" "$LIB/"
cp "$SRC/libwgpu_native.so" "$LIB/"
chmod 755 "$LIB/sideglide" "$LIB/sideglide-daemon" "$LIB/sideglide-ctl"

for name in sideglide sideglide-daemon sideglide-ctl; do
    cat > "$BIN/$name" <<EOF
#!/bin/sh
LD_LIBRARY_PATH="$LIB\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}" exec "$LIB/$name" "\$@"
EOF
    chmod 755 "$BIN/$name"
done

cp "$SRC/sideglide.png" "$ICONBASE/256x256/apps/sideglide.png"
cat > "$APPS/sideglide.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Sideglide
GenericName=Keyboard and Mouse Sharing
Comment=Share one keyboard and mouse across your computers
Exec=$BIN/sideglide
Icon=sideglide
Terminal=false
Categories=Utility;Network;
StartupNotify=false
StartupWMClass=sideglide
EOF
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APPS" 2>/dev/null || true
fi

cat > "$UNITS/sideglide.service" <<EOF
[Unit]
Description=Sideglide keyboard and mouse sharing daemon
PartOf=graphical-session.target
After=graphical-session.target

[Service]
Type=simple
ExecStart=$LIB/sideglide-daemon
Restart=on-failure
RestartSec=2
Environment=XDG_RUNTIME_DIR=%t

[Install]
WantedBy=graphical-session.target
EOF

# 5. Check that every shared library can be found before starting.
if command -v ldd >/dev/null 2>&1; then
    misslib=$(LD_LIBRARY_PATH="$LIB" ldd "$LIB/sideglide" 2>/dev/null | awk '/not found/ {print $1}' | sort -u | tr '\n' ' ')
    if [ -n "$misslib" ]; then
        echo "Cannot start Sideglide. Missing libraries: $misslib" >&2
        echo "Update your system first: sudo pacman -Syu" >&2
        exit 1
    fi
fi

# 6. Install the udev rule (needs sudo). Skip when it is already up to date.
if [ "${SIDEGLIDE_NO_UDEV:-0}" != "1" ]; then
    rule_same=0
    if [ -f "$UDEV_DST" ] && cmp -s "$SRC/70-sideglide.rules" "$UDEV_DST"; then
        rule_same=1
    fi
    if [ "$rule_same" = "0" ]; then
        if command -v sudo >/dev/null 2>&1 && [ -e /dev/tty ]; then
            echo "Installing udev rule (sudo may ask for your password) ..."
            if sudo install -m 644 "$SRC/70-sideglide.rules" "$UDEV_DST" && \
               sudo udevadm control --reload && sudo udevadm trigger; then
                echo "udev rule installed. Log out and back in before input forwarding works."
            else
                echo ""
                echo "The udev rule was not installed. Run this once (needs sudo):"
                echo "  sudo install -m 644 \"$SRC/70-sideglide.rules\" $UDEV_DST"
                echo "  sudo udevadm control --reload && sudo udevadm trigger"
                echo "  See docs/PERMISSIONS.md."
            fi
        else
            echo ""
            echo "Input forwarding needs a udev rule (one time, needs sudo):"
            echo "  sudo install -m 644 \"$SRC/70-sideglide.rules\" $UDEV_DST"
            echo "  sudo udevadm control --reload && sudo udevadm trigger"
            echo "  Then log out and back in. See docs/PERMISSIONS.md."
        fi
    fi
fi

# 7. Start the daemon.
if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload 2>/dev/null || true
    systemctl --user enable --now sideglide.service 2>/dev/null || true
    systemctl --user restart sideglide.service 2>/dev/null || true
fi

echo ""
echo "Sideglide $VERSION installed to $PREFIX"
echo "  App:    $BIN/sideglide"
echo "  Daemon: $BIN/sideglide-daemon (systemd user service: sideglide.service)"
echo "  CLI:    $BIN/sideglide-ctl status"

# 8. Open the app and check that it stays running.
if [ "${SIDEGLIDE_NO_LAUNCH:-0}" != "1" ]; then
    # When run from a shell with no display set (for example over ssh), copy the
    # session display variables from the systemd user manager.
    if [ -z "${WAYLAND_DISPLAY:-}" ] && [ -z "${DISPLAY:-}" ] && command -v systemctl >/dev/null 2>&1; then
        while IFS='=' read -r k v; do
            case "$k" in
                WAYLAND_DISPLAY|DISPLAY|XDG_RUNTIME_DIR|HYPRLAND_INSTANCE_SIGNATURE|SWAYSOCK) export "$k=$v" ;;
            esac
        done <<EOF
$(systemctl --user show-environment 2>/dev/null | grep -E '^(WAYLAND_DISPLAY|DISPLAY|XDG_RUNTIME_DIR|HYPRLAND_INSTANCE_SIGNATURE|SWAYSOCK)=' || true)
EOF
    fi
    log="${TMPDIR:-/tmp}/sideglide-ui.log"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$BIN/sideglide" >"$log" 2>&1 &
    else
        "$BIN/sideglide" >"$log" 2>&1 &
    fi
    ui_pid=$!
    sleep 3
    if kill -0 "$ui_pid" 2>/dev/null; then
        echo "App is running (pid $ui_pid)."
    else
        echo "App did not stay open. Output:" >&2
        cat "$log" >&2 2>/dev/null || true
        echo "" >&2
        if grep -q "no Vulkan graphics adapter" "$log" 2>/dev/null; then
            echo "No Vulkan adapter was found. Install a software Vulkan driver with:" >&2
            echo "  sudo pacman -S vulkan-swrast" >&2
            echo "" >&2
        fi
        if grep -q "no Wayland" "$log" 2>/dev/null; then
            echo "No display was found. Open Sideglide from the desktop app menu, or run it" >&2
            echo "in a terminal inside your desktop session." >&2
            echo "" >&2
        fi
        echo "Daemon log:" >&2
        journalctl --user -u sideglide.service -n 15 --no-pager >&2 2>/dev/null || true
        exit 1
    fi
fi
echo "If $BIN is not in PATH, add it or log in again."
