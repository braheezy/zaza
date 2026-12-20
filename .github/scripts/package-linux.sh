#!/usr/bin/env bash
# Package a fresh "zig build desktop cli libretro" prefix on a Linux runner.
set -euo pipefail

prefix=$(realpath "$1")
tag=$2
mkdir -p "$3"
out=$(realpath "$3")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

arch=$(uname -m)
case "$arch" in
  x86_64) deb_arch=amd64 ;;
  aarch64) deb_arch=arm64 ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac

# Both package managers order a tilde prerelease before the final version.
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ ]]
version=${tag#v}
version=${version/-/\~}
version=${version//-/.}

mkdir "$work/zaza" "$work/zaza-libretro"
cp -a "$prefix/bin" "$prefix/share" "$work/zaza/"
cp -a "$prefix/lib/libzaza_libretro.so" "$prefix/share/licenses" "$work/zaza-libretro/"
strip --strip-debug "$work/zaza/bin/"{zaza,zaza-cli} "$work/zaza-libretro/libzaza_libretro.so"
tar -czf "$out/zaza-$tag-linux-$arch.tar.gz" -C "$work" zaza
tar -czf "$out/zaza-libretro-$tag-linux-$arch.tar.gz" -C "$work" zaza-libretro

deb="$out/zaza_${version}-1_${deb_arch}.deb"
mkdir -p "$work/deb/DEBIAN" "$work/deb/usr/share/doc"
cp -a "$work/zaza/." "$work/deb/usr/"
mv "$work/deb/usr/share/licenses" "$work/deb/usr/share/doc/zaza"
mv "$work/deb/usr/share/doc/zaza/LICENSE" "$work/deb/usr/share/doc/zaza/copyright"
cat > "$work/deb/DEBIAN/control" <<CONTROL
Package: zaza
Version: $version-1
Architecture: $deb_arch
Section: games
Priority: optional
Maintainer: braheezy <braheezy@users.noreply.github.com>
Homepage: https://github.com/braheezy/zaza
Depends: libc6 (>= 2.31), libwebkitgtk-6.0-4, libgtk-4-1, libvulkan1, libdecor-0-plugin-1-cairo, libpulse0, libx11-6, libxcursor1, libxrandr2, libwayland-client0, libxkbcommon0
Description: Game Boy Advance emulator
 Browse and play Game Boy Advance games with Zaza or run them headlessly
 with zaza-cli.
CONTROL
dpkg-deb --root-owner-group --build "$work/deb" "$deb"

rpmbuild -bb --define "_topdir $work" --define "zaza_version $version" \
  "$(dirname "$0")/../linux/zaza.spec"
rpm="$out/zaza-$version-1.$arch.rpm"
mv "$work/RPMS/$arch/zaza-$version-1.$arch.rpm" "$rpm"

# Check the actual payloads rather than the staging directory.
[[ $(dpkg-deb -f "$deb" Architecture) == "$deb_arch" ]]
[[ $(rpm -qp --queryformat '%{ARCH}' "$rpm") == "$arch" ]]
dpkg-deb -x "$deb" "$work/check-deb"
mkdir "$work/check-rpm"
(cd "$work/check-rpm" && rpm2cpio "$rpm" | cpio -idm --quiet)
for root in "$work/check-deb/usr" "$work/check-rpm/usr"; do
  test -x "$root/bin/zaza"
  "$root/bin/zaza-cli" --help >/dev/null
  desktop-file-validate "$root/share/applications/zaza.desktop"
  test -s "$root/share/icons/hicolor/scalable/apps/zaza.svg"
  test -s "$root/share/mime/packages/zaza-replay.xml"
  test -z "$(find "$root" -name '*libretro*' -print -quit)"
done
