const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const macos = builtin.os.tag == .macos;

extern fn zaza_jit_alloc(usize) ?[*]u32;
extern fn zaza_jit_free([*]u32, usize) void;
extern fn zaza_jit_publish([*]u32, [*]const u32, usize, [*]u32, usize) bool;
extern fn __clear_cache(start: usize, end: usize) void;

pub fn alloc(size: usize) ?[*]u32 {
    if (macos) return zaza_jit_alloc(size);
    const memory = std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return null;
    return @ptrCast(memory.ptr);
}

pub fn free(base: [*]u32, size: usize) void {
    if (macos) return zaza_jit_free(base, size);
    const memory: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(base));
    std.posix.munmap(memory[0..size]);
}

pub fn publish(dst: [*]u32, words: []const u32, base: [*]u32, size: usize) bool {
    if (macos) return zaza_jit_publish(dst, words.ptr, words.len * 4, base, size);
    const memory: [*]u8 = @ptrCast(base);
    if (linux.mprotect(memory, size, .{ .READ = true, .WRITE = true }) != 0) return false;
    @memcpy(dst[0..words.len], words);
    if (builtin.cpu.arch == .aarch64) {
        __clear_cache(@intFromPtr(dst), @intFromPtr(dst + words.len));
    }
    return linux.mprotect(memory, size, .{ .READ = true, .EXEC = true }) == 0;
}
