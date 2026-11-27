//! Fixed-interval desktop checkpoints. The last slot also holds the live position while browsing.
const std = @import("std");
const Emulator = @import("libzaza").Emulator;
const History = @This();

pub const interval_frames = 30;
slots: []Emulator.Checkpoint,
oldest: usize = 0,
count: usize = 0,
frames_until_capture: usize = 0,
// Positions run from zero (oldest) through count (where browsing began).
cursor: ?usize = null,

pub fn init(arena: std.mem.Allocator, seconds: u8) !History {
    const capacity = @as(usize, seconds) * 2;
    return .{ .slots = if (capacity == 0) &.{} else try arena.alloc(Emulator.Checkpoint, capacity + 1) };
}

pub fn clear(self: *History) void {
    self.* = .{ .slots = self.slots };
}

fn slot(self: *History, position: usize) *Emulator.Checkpoint {
    return &self.slots[(self.oldest + position) % self.slots.len];
}

pub fn beforeFrame(self: *History, machine: *const Emulator) void {
    std.debug.assert(self.cursor == null);
    if (self.slots.len == 0) return;
    if (self.frames_until_capture == 0) {
        if (self.count == self.slots.len - 1) {
            self.oldest = (self.oldest + 1) % self.slots.len;
            self.count -= 1;
        }
        machine.checkpoint(self.slot(self.count));
        self.count += 1;
        self.frames_until_capture = interval_frames;
    }
    self.frames_until_capture -= 1;
}

pub fn begin(self: *History, machine: *Emulator) void {
    std.debug.assert(self.cursor == null and self.count > 0);
    machine.checkpoint(self.slot(self.count));
    self.cursor = self.count;
    _ = self.move(machine, .older);
}

pub const Direction = enum { older, newer };

pub fn move(self: *History, machine: *Emulator, direction: Direction) bool {
    const current = self.cursor orelse return false;
    const next = switch (direction) {
        .older => current -| 1,
        .newer => @min(self.count, current + 1),
    };
    if (next == current) return false;
    const saved = self.slot(next);
    const previous = machine.saveMemory();
    const target = &saved.state.state.bus.save;
    const dirty = previous.dirty or !std.mem.eql(u8, previous.bytes(), target.bytes());
    machine.restore(saved);
    machine.saveMemory().dirty = machine.saveMemory().dirty or dirty;
    self.cursor = next;
    return true;
}

pub fn finish(self: *History) void {
    const selected = self.cursor orelse return;
    if (selected < self.count) {
        // Capture the branch point again before its first new frame.
        self.count = selected;
        self.frames_until_capture = 0;
    }
    self.cursor = null;
}

test "rewind browses fixed frames and branches after the ring wraps" {
    const gba = @import("libzaza");
    const gpa = std.testing.allocator;
    var history = try History.init(gpa, 1);
    defer gpa.free(history.slots);
    const machine = try gpa.create(Emulator);
    defer gpa.destroy(machine);
    // Copy KEYINPUT to the backdrop in a loop so different inputs produce distinct screens.
    const words = [_]u32{ 0xE59F000C, 0xE59F100C, 0xE1D020B0, 0xE1C120B0, 0xEAFFFFFC, 0x04000130, 0x05000000 };
    try machine.init(std.mem.asBytes(&words), .{});
    var screens: [3]gba.video.Frame = undefined;
    for ([_]gba.input.Button{ .a, .b, .left }, 0..) |button, i| {
        const frames: usize = if (i == 2) 1 else interval_frames;
        for (0..frames) |_| {
            history.beforeFrame(machine);
            try machine.runFrame(button.mask());
        }
        try machine.snapshotFrame(&screens[i]);
    }
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&screens[0]), std.mem.asBytes(&screens[1])));
    history.begin(machine);
    var screen: gba.video.Frame = undefined;
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[1]), std.mem.asBytes(&screen));
    try std.testing.expect(history.move(machine, .newer));
    try std.testing.expect(!history.move(machine, .newer));
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[2]), std.mem.asBytes(&screen));
    try std.testing.expect(history.move(machine, .older));
    try std.testing.expect(history.move(machine, .older));
    try std.testing.expect(!history.move(machine, .older));
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[0]), std.mem.asBytes(&screen));
    history.finish();
    history.beforeFrame(machine);
    try machine.runFrame(gba.input.Button.right.mask());
    try machine.snapshotFrame(&screen);
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&screens[1]), std.mem.asBytes(&screen)));
    try std.testing.expectEqual(@as(usize, 1), history.count);
    history.clear();
    try std.testing.expectEqual(@as(usize, 0), history.count);
}
