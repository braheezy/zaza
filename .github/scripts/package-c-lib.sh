#!/usr/bin/env bash
# Package a native c-lib build and exercise both libraries from the archive.
set -euo pipefail

prefix=$1
tag=$2
out=$3
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ ]]
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) platform=macos-aarch64; ext=dylib ;;
  Linux-x86_64|Linux-aarch64) platform=linux-$(uname -m); ext=so ;;
  *) echo "Unsupported C library platform" >&2; exit 1 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
name="libzaza-$tag-$platform"
stage="$work/$name"
mkdir -p "$stage"/{include,lib,examples} "$work/check" "$out"
cp "$prefix/include/zaza.h" "$stage/include/"
cp "$prefix/lib/libzaza.a" "$prefix/lib/libzaza.$ext" "$stage/lib/"
cp -R "$prefix/share/licenses" "$stage/licenses"
cp examples/embed.py test/c_api.c "$stage/examples/"
archive="$out/$name.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$work" "$name"

tar -xzf "$archive" -C "$work/check"
sdk="$work/check/$name"
flags=(-std=c11 -Wall -Wextra -Werror -I"$sdk/include" "$sdk/examples/c_api.c")
cc "${flags[@]}" "$sdk/lib/libzaza.a" -o "$work/c-static"
"$work/c-static"
shared="$sdk/lib/libzaza.$ext"
cc "${flags[@]}" "$shared" -Wl,-rpath,"$sdk/lib" -o "$work/c-shared"
"$work/c-shared"

# ARM branch to self, padded to a 1 KiB cartridge.
printf '\xfe\xff\xff\xea' > "$work/loop.gba"
dd if=/dev/zero bs=1020 count=1 >> "$work/loop.gba"
python3 "$sdk/examples/embed.py" "$shared" "$work/loop.gba" "$work/frame.ppm"
test "$(wc -c < "$work/frame.ppm")" -eq $((15 + 240 * 160 * 3))
