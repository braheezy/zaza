//! Fixed-interval desktop checkpoints. The last slot also holds the live position while browsing.
const std = @import("std");
const video = @import("libzaza").video;
const Emulator = @import("libzaza").Emulator;
const History = @This();

// One checkpoint per 1.5 emulated seconds. Inputs retain frame precision.
pub const interval_frames = 90;
pub const diagnostic_frames = 1800;
const capacity_frames = diagnostic_frames + interval_frames;
pub const Sample = struct {
    cheat_button: bool = false,
    buttons: @import("libzaza").input.Buttons,
    log_position: u64 = 0,
    gyro: ?i8 = null,
    tilt: ?@import("libzaza").Tilt.Axes = null,
    battle_chip: ?@import("libzaza").BattleChipGate.Selection = null,
    sunlight: ?u8 = null,
    clock: ?@import("../cli/session.zig").RecordedClock = null,
};
samples: []Sample,
elapsed: u64 = 0,
rewind_slots: usize,
slots: []Emulator.Checkpoint,
oldest: usize = 0,
count: usize = 0,
frames_until_capture: usize = 0,
// Positions run from zero (oldest) through count (where browsing began).
cursor: ?usize = null,

pub fn init(arena: std.mem.Allocator, seconds: u8) !History {
    const rewind_slots = std.math.divCeil(usize, @as(usize, seconds) * 60, interval_frames) catch unreachable;
    const capacity = @max(rewind_slots, capacity_frames / interval_frames);
    const slots = try arena.alloc(Emulator.Checkpoint, capacity + 1);
    errdefer arena.free(slots);
    return .{ .slots = slots, .rewind_slots = rewind_slots, .samples = try arena.alloc(Sample, capacity_frames) };
}

pub fn clear(self: *History) void {
    self.* = .{ .slots = self.slots, .rewind_slots = self.rewind_slots, .samples = self.samples };
}

pub fn recent(self: *History) !struct { checkpoint: *Emulator.Checkpoint, first: u64, end: u64 } {
    if (self.cursor != null) return error.FinishRewinding;
    if (self.elapsed == 0) return error.NoGameplayYet;
    const first = (self.elapsed -| diagnostic_frames) / interval_frames * interval_frames;
    const back = (self.elapsed - 1 - first) / interval_frames;
    const next = (self.oldest + self.count) % self.slots.len;
    const index = (next + self.slots.len - 1 - @as(usize, @intCast(back))) % self.slots.len;
    return .{ .checkpoint = &self.slots[index], .first = first, .end = self.elapsed };
}

pub fn sample(self: *History, frame: u64) *Sample {
    return &self.samples[frame % self.samples.len];
}

pub fn latestCheckpoint(self: *History) *Emulator.Checkpoint {
    std.debug.assert(self.elapsed != 0);
    return self.slot((self.count + self.slots.len - 1) % self.slots.len);
}

fn slot(self: *History, position: usize) *Emulator.Checkpoint {
    return &self.slots[(self.oldest + position) % self.slots.len];
}

pub fn beforeFrame(self: *History, machine: *const Emulator, input: Sample) void {
    std.debug.assert(self.cursor == null);
    self.sample(self.elapsed).* = input;
    self.elapsed += 1;
    if (self.frames_until_capture == 0) {
        machine.checkpoint(self.slot(self.count));
        self.count += 1;
        if (self.count > self.rewind_slots) {
            self.oldest = (self.oldest + 1) % self.slots.len;
            self.count -= 1;
        }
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
    return self.select(machine, next);
}

pub fn select(self: *History, machine: *Emulator, next: usize) bool {
    const current = self.cursor orelse return false;
    if (next > self.count) return false;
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

fn offsetLabel(self: *const History, buf: *[16]u8) []const u8 {
    const older = self.count - self.cursor.?;
    if (older == 0) return "0.00s";
    const frames = older * interval_frames - self.frames_until_capture;
    const ns = @as(u64, frames) * @import("libzaza").frame_period_ns;
    const hundredths = (ns + std.time.ns_per_s / 200) / (std.time.ns_per_s / 100);
    return std.fmt.bufPrint(buf, "-{d}.{d:0>2}s", .{ hundredths / 100, hundredths % 100 }) catch unreachable;
}

pub fn finish(self: *History) void {
    const selected = self.cursor orelse return;
    if (selected < self.count) {
        // Capture the branch point again before its first new frame.
        self.count = selected;
        self.elapsed = 0;
        self.frames_until_capture = 0;
    }
    self.cursor = null;
}

// Only the visible checkpoints are sampled, and only when the selection changes.
pub const Strip = struct {
    first: usize,
    visible: usize,

    const max_visible = 5;
    const width = 42;
    const height = 28;
    const border = 1;
    const tile_width = width + 2 * border;
    const tile_height = height + 2 * border;
    const gap = 3;
    const stride = tile_width + gap;
    const top = video.height - tile_height - 4;
    const preview_height = 112;
    const preview_width = preview_height * video.width / video.height;
    const preview_left = (video.width - preview_width) / 2;
    const preview_top = (top - 8 - preview_height) / 2;
    const panel: video.Rgb = .{ .red = 17, .green = 20, .blue = 25 };
    const outline: video.Rgb = .{ .red = 98, .green = 105, .blue = 116 };
    const highlight: video.Rgb = .{ .red = 255, .green = 215, .blue = 83 };

    fn init(total: usize, selected: usize) Strip {
        const visible = @min(total, max_visible);
        return .{ .first = @min(selected -| (visible / 2), total - visible), .visible = visible };
    }

    fn left(self: Strip) usize {
        return (video.width - (self.visible * stride - gap)) / 2;
    }

    pub fn hit(self: Strip, x: usize, y: usize) ?usize {
        if (y < top or y >= top + tile_height or x < self.left()) return null;
        const offset = x - self.left();
        const tile = offset / stride;
        if (tile >= self.visible or offset % stride >= tile_width) return null;
        return self.first + tile;
    }

    fn draw(self: Strip, history: *History, frame: *video.Frame) void {
        const selected = history.cursor.?;
        var source = frame.*;
        for (frame) |*row| @memset(row, panel);
        // Fit the whole selected frame above its timeline, preserving the GBA aspect ratio.
        for (0..preview_height) |y| {
            const source_y = (2 * y + 1) * video.height / (2 * preview_height);
            for (0..preview_width) |x| {
                const source_x = (2 * x + 1) * video.width / (2 * preview_width);
                frame[preview_top + y][preview_left + x] = source[source_y][source_x];
            }
        }
        for (0..self.visible) |tile| {
            const position = self.first + tile;
            history.slot(position).state.state.snapshotFrame(&source) catch {
                source = @splat(@splat(.{ .red = 0, .green = 0, .blue = 0 }));
            };
            const x = self.left() + stride * tile;
            const edge = if (position == selected) highlight else outline;
            for (frame[top..][0..tile_height]) |*row| @memset(row[x..][0..tile_width], edge);
            for (0..height) |y| {
                for (0..width) |col| {
                    frame[top + border + y][x + border + col] =
                        source[(2 * y + 1) * video.height / (2 * height)][(2 * col + 1) * video.width / (2 * width)];
                }
            }
            if (position == selected) {
                @memset(frame[top + tile_height + 1][x..][0..tile_width], highlight);
                var buf: [16]u8 = undefined;
                const label = history.offsetLabel(&buf);
                @import("../desktop/fps.zig").drawLabelAt(frame, label, x + (tile_width - label.len * 4) / 2, top - 8, panel, highlight);
            }
        }
    }
};

pub fn drawStrip(self: *History, frame: *video.Frame) ?Strip {
    const selected = self.cursor orelse return null;
    const strip = Strip.init(self.count + 1, selected);
    strip.draw(self, frame);
    return strip;
}

test "rewind browses fixed frames and branches after the ring wraps" {
    const gba = @import("libzaza");
    const gpa = std.testing.allocator;
    var history = try History.init(gpa, 3);
    defer gpa.free(history.slots);
    defer gpa.free(history.samples);
    const machine = try gpa.create(Emulator);
    defer gpa.destroy(machine);
    // Copy KEYINPUT to the backdrop in a loop so different inputs produce distinct screens.
    const words = [_]u32{ 0xE59F000C, 0xE59F100C, 0xE1D020B0, 0xE1C120B0, 0xEAFFFFFC, 0x04000130, 0x05000000 };
    try machine.init(std.mem.asBytes(&words), .{});
    var screens: [3]gba.video.Frame = undefined;
    for ([_]gba.input.Button{ .a, .b, .left }, 0..) |button, i| {
        const frames: usize = if (i == 2) 1 else interval_frames;
        for (0..frames) |_| {
            history.beforeFrame(machine, .{ .buttons = button.mask() });
            try machine.runFrame(button.mask());
        }
        try machine.snapshotFrame(&screens[i]);
    }
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&screens[0]), std.mem.asBytes(&screens[1])));
    history.begin(machine);
    var screen: gba.video.Frame = undefined;
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[1]), std.mem.asBytes(&screen));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-0.02s", history.offsetLabel(&buf));
    const strip = history.drawStrip(&screen).?;
    try std.testing.expectEqual(Strip.panel, screen[0][0]);
    try std.testing.expectEqual(screens[1][0][0], screen[Strip.preview_top][Strip.preview_left]);
    try std.testing.expectEqual(screens[1][video.height - 1][video.width - 1], screen[Strip.preview_top + Strip.preview_height - 1][Strip.preview_left + Strip.preview_width - 1]);
    const x = strip.left();
    for (&screens, 0..) |*saved_frame, tile| {
        const tile_x = x + tile * Strip.stride;
        try std.testing.expectEqual(saved_frame[2][2], screen[Strip.top + 1][tile_x + 1]);
        try std.testing.expectEqual(if (tile == 1) Strip.highlight else Strip.outline, screen[Strip.top][tile_x]);
        try std.testing.expectEqual(tile, strip.hit(tile_x, Strip.top).?);
    }
    // Drawing on the presentation copy leaves the selected guest screenshot untouched.
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[1]), std.mem.asBytes(&screen));
    try std.testing.expect(history.select(machine, strip.hit(x + 2 * Strip.stride, Strip.top + 1).?));
    try std.testing.expectEqualStrings("0.00s", history.offsetLabel(&buf));
    try std.testing.expect(!history.move(machine, .newer));
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[2]), std.mem.asBytes(&screen));
    try std.testing.expect(history.move(machine, .older));
    try std.testing.expect(history.move(machine, .older));
    try std.testing.expect(!history.move(machine, .older));
    try machine.snapshotFrame(&screen);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&screens[0]), std.mem.asBytes(&screen));
    try std.testing.expectEqualStrings("-1.52s", history.offsetLabel(&buf));
    history.finish();
    history.beforeFrame(machine, .{ .buttons = 0 });
    try machine.runFrame(gba.input.Button.right.mask());
    try machine.snapshotFrame(&screen);
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&screens[1]), std.mem.asBytes(&screen)));
    try std.testing.expectEqual(@as(usize, 1), history.count);
    history.clear();
    try std.testing.expectEqual(@as(usize, 0), history.count);
}

test "rewind thumbnail window scrolls and excludes gaps from click targets" {
    const start = Strip.init(21, 0);
    const middle = Strip.init(21, 10);
    const end = Strip.init(21, 20);
    try std.testing.expectEqual(@as(usize, 0), start.first);
    try std.testing.expectEqual(@as(usize, 8), middle.first);
    try std.testing.expectEqual(@as(usize, 16), end.first);
    const x = middle.left();
    try std.testing.expectEqual(@as(usize, 12), middle.hit(x + 4 * Strip.stride, Strip.top).?);
    try std.testing.expectEqual(null, middle.hit(x + Strip.tile_width, Strip.top));
    try std.testing.expectEqual(null, middle.hit(x - 1, Strip.top));
    try std.testing.expectEqual(null, middle.hit(x, Strip.top - 1));
    try std.testing.expectEqual(null, middle.hit(x, Strip.top + Strip.tile_height));
}

test "diagnostic capture retains the matching checkpoint and inputs after ring wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const emu = try a.create(Emulator);
    try emu.init("\xfe\xff\xff\xea" ** 2, .{});
    var history = try History.init(a, 10);
    for (0..capacity_frames * 2 + 17) |frame| {
        emu.machine.elapsed_cycles = frame;
        history.beforeFrame(emu, .{ .buttons = @intCast(frame % 1024) });
    }
    const range = try history.recent();
    try std.testing.expectEqual(range.first, range.checkpoint.state.state.elapsed_cycles);
    try std.testing.expect(range.end - range.first >= diagnostic_frames);
    try std.testing.expect(range.end - range.first < capacity_frames);
    for (range.first..range.end) |i| try std.testing.expectEqual(i % 1024, history.sample(i).buttons);
    history.begin(emu);
    try std.testing.expectError(error.FinishRewinding, history.recent());
    history.finish();
    try std.testing.expectError(error.NoGameplayYet, history.recent());
}
