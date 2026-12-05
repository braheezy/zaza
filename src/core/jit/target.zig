//! Native backends available to both the build and the CPU runner.
const std = @import("std");
pub fn supports(target: std.Target) bool {
    return target.cpu.arch == .aarch64 and (target.os.tag == .macos or target.os.tag == .linux);
}
pub const supported = supports(@import("builtin").target);
