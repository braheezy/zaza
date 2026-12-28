const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const macos = builtin.os.tag == .macos;

extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn sys_icache_invalidate(start: *const anyopaque, size: usize) void;
extern fn __clear_cache(start: usize, end: usize) void;

pub fn alloc(size: usize) ?[*]u32 {
    if (macos) {
        const memory = std.posix.mmap(null, size, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true }, -1, 0) catch return null;
        return @ptrCast(memory.ptr);
    }
    const memory = std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return null;
    return @ptrCast(memory.ptr);
}

pub fn free(base: [*]u32, size: usize) void {
    const memory: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(base));
    std.posix.munmap(memory[0..size]);
}

pub fn publish(dst: [*]u32, words: []const u32, base: [*]u32, size: usize) bool {
    if (macos) {
        pthread_jit_write_protect_np(0);
        @memcpy(dst[0..words.len], words);
        pthread_jit_write_protect_np(1);
        sys_icache_invalidate(dst, words.len * @sizeOf(u32));
        return true;
    }
    const memory: [*]u8 = @ptrCast(base);
    if (linux.mprotect(memory, size, .{ .READ = true, .WRITE = true }) != 0) return false;
    @memcpy(dst[0..words.len], words);
    if (builtin.cpu.arch == .aarch64) {
        __clear_cache(@intFromPtr(dst), @intFromPtr(dst + words.len));
    }
    return linux.mprotect(memory, size, .{ .READ = true, .EXEC = true }) == 0;
}
