#!/bin/sh
exec "$(dirname "$0")/../build-sensor-rom.sh" solar-meter meter.zig "$@"
