#!/bin/sh
# Sideglide installer for Linux x86_64 (Arch and other desktops).
# Installs into ~/.local by default. Never runs the app as root.
set -eu

OWNER="Johnnycarriere215"
REPO="sideglide"
VERSION="${SIDEGLIDE_VERSION:-v0.1.0}"
PREFIX="${SIDEGLIDE_PREFIX:-$HOME/.local}"
BIN="$PREFIX/bin"
LIB="$PREFIX/lib/sideglide"
APPS="$PREFIX/share/applications"
ICONS="$PREFIX/share/icons/hicolor/256x256/apps"
UNITS="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
BASE="https://github.com/$OWNER/$REPO/releases/download/$VERSION"
ARCHIVE="sideglide-$VERSION-linux-x86_64.tar.gz"

if [ "$(id -u)" = "0" ]; then
    echo "Do not run this as root. Sideglide installs for your user only." >&2
    exit 1
fi

if [ "${1:-}" = "--uninstall" ]; then
    systemctl --user disable --now sideglide.service 2>/dev/null || true
    rm -f "$BIN/sideglide" "$BIN/sideglide-daemon" "$BIN/sideglide-ctl"
    rm -rf "$LIB"
    rm -f "$APPS/sideglide.desktop" "$ICONS/sideglide.png" "$UNITS/sideglide.service"
    systemctl --user daemon-reload 2>/dev/null || true
    echo "Sideglide user files removed. The udev rule (if installed) stays in /etc/udev/rules.d/."
    exit 0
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

mkdir -p "$BIN" "$LIB" "$APPS" "$ICONS" "$UNITS"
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

cp "$SRC/sideglide.png" "$ICONS/sideglide.png"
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

[Install]
WantedBy=graphical-session.target
EOF

if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload 2>/dev/null || true
    systemctl --user enable --now sideglide.service 2>/dev/null || true
fi

echo ""
echo "Sideglide installed to $PREFIX"
echo "  App:    $BIN/sideglide"
echo "  Daemon: $BIN/sideglide-daemon (systemd user service: sideglide.service)"
echo "  CLI:    $BIN/sideglide-ctl status"
if [ "${1:-}" != "--skip-udev" ]; then
    echo ""
    echo "Input forwarding needs a udev rule (one time, needs sudo):"
    echo "  sudo install -m 644 \"$SRC/70-sideglide.rules\" /etc/udev/rules.d/70-sideglide.rules"
    echo "  sudo udevadm control --reload && sudo udevadm trigger"
    echo "  Then log out and back in. See docs/PERMISSIONS.md."
fi
echo ""
echo "If ~/.local/bin is not in PATH, add it or log in again."
