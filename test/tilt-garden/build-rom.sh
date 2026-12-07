#!/bin/sh
exec "$(dirname "$0")/../build-sensor-rom.sh" tilt-garden garden.zig "$@"
