//! One target decision for build dependencies and native code generation.
const std = @import("std");
pub const Backend = enum { interpreter, aarch64, x86_64 };

pub fn select(target: std.Target) Backend {
    // The native arena uses pthreads and mmap through libc, which requires the Android NDK.
    if (target.cpu.arch == .aarch64 and target.abi.isAndroid()) return .interpreter;
    return switch (target.cpu.arch) {
        .aarch64 => if (target.os.tag == .macos or target.os.tag == .linux) .aarch64 else .interpreter,
        .x86_64 => if (target.os.tag == .linux) .x86_64 else .interpreter,
        else => .interpreter,
    };
}

pub fn supports(target: std.Target) bool {
    return select(target) != .interpreter;
}
pub const backend = select(@import("builtin").target);
pub const supported = backend != .interpreter;

// The trace builders use the A64 integer subset as their fixed-width instruction
// format. Resolve branches before converting to variable-length host code.
pub const Code = switch (backend) {
    .x86_64 => @import("x86_64.zig").Code,
    else => struct {
        pub fn lower(_: *@This(), words: []const u32) ?[]const u32 {
            return words;
        }
    },
};
