//! One producer (the emulation thread), one ordered scanline consumer.
//! The frame runner drains every submitted row before exposing machine state.
const std = @import("std");
const builtin = @import("builtin");
const Worker = @This();
const video = @import("video.zig");
const Cache = @import("scanline_cache.zig");
const Display = @import("compositor.zig").Display;
const Registers = @import("registers.zig");

// Start drawing early, then amortize the cost of signaling over longer runs.
const first_batch = 4;
const batch_size = 16;
const Batch = struct {
    ready: std.Io.Event align(std.atomic.cache_line) = .unset,
    end: usize = 0,
    last: bool = false,
};
const Row = struct {
    line: usize,
    display: Display,
    revisions: Cache.Revisions,
    registers: Registers,
};

io: std.Io,
allocator: std.mem.Allocator,
thread: std.Thread = undefined,
done: std.Io.Event = .unset,
closing: bool = false,
// One event per published range, including the final (possibly empty) range.
batches: [1 + @divExact(video.height, batch_size)]Batch = @splat(.{}),
output: Cache.Output = undefined,
rows: [video.height]Row = undefined,
masks: [video.height][video.width]u8 = undefined,
palettes: [video.height][1024]u8 = undefined,
objects: [video.height][1024]u8 = undefined,
vram: [3][96 * 1024]u8 = undefined,

// Producer only. Published storage is immutable until done.
count: usize = 0,
published: usize = 0,
submitted_rows: u64 = 0,
images: usize = 0,
oam_dirty: bool = true,

threadlocal var bound: ?*Worker = null;

pub fn start(io: std.Io, allocator: std.mem.Allocator) !*Worker {
    const self = try allocator.create(Worker);
    errdefer allocator.destroy(self);
    self.* = .{ .io = io, .allocator = allocator };
    self.thread = try std.Thread.spawn(.{}, run, .{self});
    return self;
}

pub fn stop(self: *Worker) void {
    std.debug.assert(self.count == 0 and bound != self);
    self.closing = true;
    self.batches[0].ready.set(self.io);
    self.thread.join();
    self.allocator.destroy(self);
}

/// Enable drawing for ordinary frame calls on this host thread only.
/// Bind a worker on just one thread at a time, outside emulator calls.
pub fn bind(self: *Worker) void {
    std.debug.assert(bound == null);
    bound = self;
}

pub fn unbind(self: *Worker) void {
    std.debug.assert(bound == self and self.count == 0);
    bound = null;
}

pub fn current() ?*Worker {
    return if (builtin.single_threaded) null else bound;
}

pub fn latchOam(self: *Worker) void {
    self.oam_dirty = true;
}

pub fn submit(self: *Worker, line: usize, display: Display, revisions: Cache.Revisions, output: Cache.Output) bool {
    const i = self.count;
    const prev = if (i == 0) null else &self.rows[i - 1];
    if (prev == null or !std.meta.eql(prev.?.revisions, revisions)) {
        if (self.images == self.vram.len) return false;
        self.vram[self.images] = display.vram.*;
        self.images += 1;
    }
    if (i == 0) self.output = output;
    const row = &self.rows[i];
    row.line = line;
    row.revisions = revisions;
    row.registers = display.registers.*;
    row.display = display;
    row.display.registers = &row.registers;
    row.display.vram = &self.vram[self.images - 1];
    if (display.bg_pixel_mask) |mask| {
        self.masks[i] = mask.*;
        row.display.bg_pixel_mask = &self.masks[i];
    }
    if (self.oam_dirty) {
        self.objects[i] = display.oam.*;
        row.display.oam = &self.objects[i];
        self.oam_dirty = false;
    } else row.display.oam = prev.?.display.oam;
    if (prev != null and std.mem.eql(u8, prev.?.display.palette, display.palette)) {
        row.display.palette = prev.?.display.palette;
    } else {
        self.palettes[i] = display.palette.*;
        row.display.palette = &self.palettes[i];
    }
    self.count += 1;
    if (self.count % batch_size == first_batch) self.publish(false);
    return true;
}

fn publish(self: *Worker, last: bool) void {
    const batch = &self.batches[self.published];
    self.published += 1;
    batch.end = self.count;
    batch.last = last;
    batch.ready.set(self.io);
}

pub fn finish(self: *Worker) void {
    if (self.count == 0) return;
    self.publish(true);
    self.waitActive(&self.done);
    self.done.reset();
    self.submitted_rows +%= self.count;
    self.count = 0;
    self.published = 0;
    self.images = 0;
    self.oam_dirty = true;
}

// Most consecutive batches arrive a few microseconds apart. Limit polling
// to active scanout and park immediately between frames (including pause).
fn waitActive(self: *Worker, event: *std.Io.Event) void {
    for (0..2048) |_| {
        if (event.isSet()) return;
        std.atomic.spinLoopHint();
    }
    event.waitUncancelable(self.io);
}

fn run(self: *Worker) void {
    while (true) {
        var palette_dirty = true;
        var previous_palette: ?*const [1024]u8 = null;
        var previous_oam: ?*const [1024]u8 = null;
        var start_row: usize = 0;
        for (&self.batches, 0..) |*batch, index| {
            if (index == 0) batch.ready.waitUncancelable(self.io) else self.waitActive(&batch.ready);
            batch.ready.reset();
            if (self.closing) return;
            for (self.rows[start_row..batch.end]) |*row| {
                if (previous_oam != row.display.oam) self.output.cache.tiled.objects.onLatch();
                previous_oam = row.display.oam;
                if (previous_palette != row.display.palette) palette_dirty = true;
                previous_palette = row.display.palette;
                self.output.draw(row.line, row.display, row.revisions, &palette_dirty);
            }
            if (batch.last) break;
            start_row = batch.end;
        }
        self.done.set(self.io);
    }
}
