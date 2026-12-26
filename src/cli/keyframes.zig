//! Bounded visual history of one headless advance.
const std = @import("std");
const gba = @import("libzaza");
const Frame = gba.video.Frame;
const History = @This();

pub const maximum = 16;
pub const Sample = struct {
    pixels: *Frame,
    elapsed: u32,
    changed: usize,
};

storage: []Frame = &.{},
samples: [maximum + 1]Sample = undefined,
len: usize = 0,

pub fn clear(self: *History, allocator: std.mem.Allocator) void {
    allocator.free(self.storage);
    self.* = .{};
}

pub fn start(self: *History, allocator: std.mem.Allocator, machine: *const gba.Emulator, limit: usize) !void {
    const storage = try allocator.alloc(Frame, limit + 1);
    errdefer allocator.free(storage);
    try machine.snapshotFrame(&storage[0]);
    self.clear(allocator);
    self.storage = storage;
    for (storage, 0..) |*pixels, i| self.samples[i] = .{ .pixels = pixels, .elapsed = 0, .changed = 0 };
    self.len = 1;
}

pub fn observe(self: *History, machine: *const gba.Emulator, elapsed: u32) void {
    const next = &self.samples[self.len];
    machine.snapshotFrame(next.pixels) catch return;
    const last = &self.samples[self.len - 1];
    var changed: usize = 0;
    for (last.pixels, next.pixels) |*a, *b| {
        for (a, b) |before, after| changed += @intFromBool(!std.meta.eql(before, after));
    }
    if (changed == 0) {
        // Keep the start at offset zero, and the end of each still interval.
        if (self.len > 1) last.elapsed = elapsed;
        return;
    }
    next.elapsed = elapsed;
    next.changed = changed;
    self.len += 1;
    if (self.len < self.storage.len) return;

    // Pin both endpoints. Evict the smallest incoming transition, preferring
    // closely spaced samples on ties. Move references, never whole images.
    var drop: usize = 1;
    for (2..self.len - 1) |i| {
        const current = self.samples[i];
        const best = self.samples[drop];
        if (current.changed < best.changed or
            (current.changed == best.changed and self.samples[i + 1].elapsed - self.samples[i - 1].elapsed <
                self.samples[drop + 1].elapsed - self.samples[drop - 1].elapsed)) drop = i;
    }
    const spare = self.samples[drop];
    self.len -= 1;
    std.mem.copyForwards(Sample, self.samples[drop..self.len], self.samples[drop + 1 .. self.len + 1]);
    self.samples[self.len] = spare;
}
