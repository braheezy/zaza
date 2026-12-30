#!/usr/bin/env bash
# Run the same native integration and packaging checks locally and in CI.
set -euo pipefail

mode=${1:-all}
if [[ $# -ge 2 ]]; then
    work=$2
else
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
fi
prefix=${3:-zig-out}

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) platform=macos-aarch64 ;;
    Linux-x86_64|Linux-aarch64) platform=linux-$(uname -m) ;;
    *) echo "Unsupported native check platform" >&2; exit 1 ;;
esac

check_integrations() {
    for test in gbi_cli bk2_cli session_cli spectator_cli link_checkpoint spectator_relay; do
        echo "Checking $test"
        python3 "test/$test.py" "$prefix/bin/zaza-cli"
    done
}

check_c_lib() {
    zig build c-lib -Doptimize=ReleaseFast -Dcpu=baseline --prefix "$work/c-lib"
    bash .github/scripts/package-c-lib.sh "$work/c-lib" v0.0.0-ci "$work/dist"
}

check_downloads() {
    python3 .github/scripts/package-web.py "$prefix" "$work/downloads" "$platform"
    python3 test/web_cli.py "$work/downloads" "$platform"
}

case "$mode" in
    integrations) check_integrations ;;
    c-lib) check_c_lib ;;
    downloads) check_downloads ;;
    all)
        prefix="$work/native"
        zig build desktop cli libretro web --prefix "$prefix"
        zig build test --summary all
        check_integrations
        check_c_lib
        check_downloads
        if [[ $platform == linux-* ]]; then
            bash .github/scripts/package-linux.sh "$prefix" v0.0.0-ci "$work/dist"
        fi
        ;;
    *) echo "Unknown native check: $mode" >&2; exit 1 ;;
esac
