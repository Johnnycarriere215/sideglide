# Maintainer: Johnnycarriere215
pkgname=sideglide
pkgver=0.1.0
pkgrel=1
pkgdesc="Share one keyboard and mouse across Linux computers (native Wayland/X11)"
arch=('x86_64')
url="https://github.com/Johnnycarriere215/sideglide"
license=('MIT')
depends=('openssl' 'dbus' 'wayland' 'xkbcommon' 'freetype2' 'harfbuzz' 'fontconfig' 'vulkan-icd-loader')
optdepends=('hyprland: cursor warp on Hyprland' 'sway: cursor warp on Sway' 'xdotool: cursor warp on X11')
source=("https://github.com/Johnnycarriere215/sideglide/releases/download/v$pkgver/sideglide-v$pkgver-linux-x86_64.tar.gz" "sideglide.desktop" "sideglide.service" "70-sideglide.rules")
noextract=()
sha256sums=('b7dd45b34c1b696b5c21e034fbca10047afef46241168d77d0fd449931e4ab4f' 'SKIP' 'SKIP' 'SKIP')

package() {
    local src="$srcdir/sideglide-v$pkgver"
    install -d "$pkgdir/opt/sideglide" "$pkgdir/usr/bin" \
        "$pkgdir/usr/share/applications" \
        "$pkgdir/usr/share/icons/hicolor/256x256/apps" \
        "$pkgdir/usr/lib/systemd/user" \
        "$pkgdir/usr/lib/udev/rules.d"
    install -m 755 "$src/sideglide" "$src/sideglide-daemon" "$src/sideglide-ctl" "$pkgdir/opt/sideglide/"
    install -m 755 "$src/libwgpu_native.so" "$pkgdir/opt/sideglide/"
    for name in sideglide sideglide-daemon sideglide-ctl; do
        printf '#!/bin/sh\nLD_LIBRARY_PATH="/opt/sideglide${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" exec "/opt/sideglide/%s" "$@"\n' "$name" > "$pkgdir/usr/bin/$name"
        chmod 755 "$pkgdir/usr/bin/$name"
    done
    install -m 644 "$src/sideglide.desktop" "$pkgdir/usr/share/applications/sideglide.desktop"
    install -m 644 "$src/sideglide.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/sideglide.png"
    install -m 644 "$src/sideglide.service" "$pkgdir/usr/lib/systemd/user/sideglide.service"
    sed -i 's|%h/.local/lib/sideglide/sideglide-daemon|/opt/sideglide/sideglide-daemon|' "$pkgdir/usr/lib/systemd/user/sideglide.service"
    install -m 644 "$src/70-sideglide.rules" "$pkgdir/usr/lib/udev/rules.d/70-sideglide.rules"
}
