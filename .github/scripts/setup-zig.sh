#!/usr/bin/env bash
set -euo pipefail

case "$(uname -s):$(uname -m)" in
  Darwin:arm64)
    platform=aarch64-macos
    livesplit=livesplit_macos_arm64
    digest=0ab967ed551814e7450ce9b6dc11853c96697e9307b8f9bb4283669d3a9860a8
    ;;
  Linux:x86_64)
    platform=x86_64-linux
    livesplit=livesplit_linux_x64
    digest=ab4e7bf6358a63e50aeec2243547b63791c75523685ad458d0c339448d723a88
    ;;
  Linux:aarch64)
    platform=aarch64-linux
    livesplit=livesplit_linux_arm64
    digest=4801ddd0fe720e5b0c177230caa2301ed3ce2e3701beec6c18888b49244c1a5a
    ;;
  *)
    echo "Unsupported runner architecture" >&2
    exit 1
    ;;
esac

version=$(sed -n 's/.*\.minimum_zig_version = "\([^"]*\)".*/\1/p' build.zig.zon)
archive="$RUNNER_TEMP/zig.tar.xz"
curl -fsSL --retry 3 "https://pkg.hexops.org/zig/zig-$platform-$version.tar.xz" -o "$archive"
if [[ $platform == *-linux ]]; then
  echo "$digest  $archive" | sha256sum -c -
else
  echo "$digest  $archive" | shasum -a 256 -c -
fi
mkdir "$RUNNER_TEMP/zig"
tar -xf "$archive" -C "$RUNNER_TEMP/zig" --strip-components=1
echo "$RUNNER_TEMP/zig" >> "$GITHUB_PATH"

# Bypass the GitHub archive redirect in Mach's build.zig.zon.
archive="$RUNNER_TEMP/zigimg.tar.gz"
curl -fsSL --retry 3 --retry-all-errors "https://codeload.github.com/emidoots/zigimg/tar.gz/204076da6e0cce50ca19c46570793deda6c2b8cb" -o "$archive"
"$RUNNER_TEMP/zig/zig" fetch "$archive"

# GitHub release asset downloads can close the connection during Zig's fetch.
dependency=$(sed -n "/^[[:space:]]*\.$livesplit = \./,/^[[:space:]]*},/p" build.zig.zon)
url=$(sed -n 's/.*\.url = "\([^"]*\)".*/\1/p' <<< "$dependency")
hash=$(sed -n 's/.*\.hash = "\([^"]*\)".*/\1/p' <<< "$dependency")
if [[ ! -f "$HOME/.cache/zig/p/$hash.tar.gz" ]]; then
  archive="$RUNNER_TEMP/livesplit.tar.gz"
  curl -fsSL --retry 3 --retry-all-errors "$url" -o "$archive"
  test "$("$RUNNER_TEMP/zig/zig" fetch "$archive")" = "$hash"
fi
