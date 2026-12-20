Name: zaza
Version: %{zaza_version}
Release: 1
Summary: Game Boy Advance emulator
License: Apache-2.0
URL: https://github.com/braheezy/zaza

# These libraries are loaded at runtime, outside RPM's ELF dependency scan.
Requires: webkitgtk6.0, gtk4, vulkan-loader, libdecor, pulseaudio-libs
Requires: libX11, libXcursor, libXrandr, libwayland-client, libxkbcommon

%description
Browse and play Game Boy Advance games with Zaza or run them headlessly
with zaza-cli.

%install
cd %{_topdir}/zaza
mkdir -p %{buildroot}/usr/share/licenses
cp -a bin %{buildroot}/usr/
cp -a share/applications share/icons share/mime %{buildroot}/usr/share/
cp -a share/licenses %{buildroot}/usr/share/licenses/zaza

%files
/usr/bin/zaza
/usr/bin/zaza-cli
/usr/share/applications/zaza.desktop
/usr/share/icons/hicolor/scalable/apps/zaza.svg
/usr/share/mime/packages/zaza-replay.xml
%license /usr/share/licenses/zaza
