//! Physical input bits 0–23 are numbered buttons. Bits 24–27 are D-pad
//! directions (right, left, up, down) and bits 28–31 are stick directions.
const std = @import("std");
const input = @import("libzaza").input;
const Button = input.Button;
const Layout = @This();
const Speedrun = @import("speedrun_controls.zig");

const legacy_count = 11;
const speedrun_start: usize = 17;
pub const Masks = [speedrun_start + std.meta.tags(Speedrun.Action).len]u32;
// GBA buttons, library, fast-forward, quick save, quick load, turbo A, turbo B, cheat button, speedrun actions.
masks: Masks = .{
    face(1),            face(2),           face(9) | face(3), face(10),
    directions(.right), directions(.left), directions(.up),   directions(.down),
    face(6),            face(5),           face(4),           face(7),
    face(8),            face(12),          0,                 0,
    0,                  0,                 0,                 0,
    0,                  0,                 0,                 0,
},

pub fn face(number: u32) u32 {
    std.debug.assert(number >= 1 and number <= 24);
    return @as(u32, 1) << @intCast(number - 1);
}

pub fn directionBits(buttons: input.Buttons, stick: bool) u32 {
    const directions_only: u32 = (buttons >> @intFromEnum(Button.right)) & 15;
    return directions_only << @as(u5, if (stick) 28 else 24);
}

fn directions(button: Button) u32 {
    return directionBits(button.mask(), false) | directionBits(button.mask(), true);
}

pub fn valid(self: Layout) bool {
    var used: u32 = 0;
    for (self.masks, 0..) |mask, i| {
        if ((i < legacy_count and mask == 0) or used & mask != 0) return false;
        used |= mask;
    }
    return true;
}

pub const State = struct {
    buttons: input.Buttons = 0,
    cheat_button: bool = false,
    turbo: u2 = 0,
    library: bool = false,
    fast: bool = false,
    save: bool = false,
    load: bool = false,
    speedrun: Speedrun.Mask = 0,
};

pub fn map(self: Layout, physical: u32) State {
    var buttons: input.Buttons = 0;
    for (std.enums.values(Button)) |button| {
        if (self.masks[@intFromEnum(button)] & physical != 0) buttons |= button.mask();
    }
    var speedrun: Speedrun.Mask = 0;
    for (std.enums.values(Speedrun.Action)) |control| {
        if (self.masks[speedrun_start + @as(usize, @intFromEnum(control))] & physical != 0) speedrun |= control.mask();
    }
    return .{
        .buttons = buttons,
        .turbo = @as(u2, @intFromBool(self.masks[14] & physical != 0)) |
            (@as(u2, @intFromBool(self.masks[15] & physical != 0)) << 1),
        .cheat_button = self.masks[16] & physical != 0,
        .library = self.masks[10] & physical != 0,
        .fast = self.masks[11] & physical != 0,
        .save = self.masks[12] & physical != 0,
        .load = self.masks[13] & physical != 0,
        .speedrun = speedrun,
    };
}

pub fn decode(json: []const u8) !Layout {
    var storage: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);
    const masks = try std.json.parseFromSliceLeaky([]const u32, fba.allocator(), json, .{});
    var layout: Layout = .{};
    switch (masks.len) {
        legacy_count => {
            @memcpy(layout.masks[0..legacy_count], masks);
            var used: u32 = 0;
            for (masks) |mask| used |= mask;
            for (layout.masks[legacy_count..]) |*shortcut| shortcut.* &= ~used;
        },
        14, 16, speedrun_start, speedrun_start + 6 => @memcpy(layout.masks[0..masks.len], masks),
        layout.masks.len => @memcpy(&layout.masks, masks),
        else => return error.InvalidControllerLayout,
    }
    if (!layout.valid()) return error.InvalidControllerLayout;
    return layout;
}

test "controller speedrun bindings migrate without assigning existing physical controls" {
    var layout: Layout = .{};
    const a = std.testing.allocator;
    const old = try std.json.Stringify.valueAlloc(a, layout.masks[0..speedrun_start], .{});
    defer a.free(old);
    try std.testing.expectEqual(layout, try decode(old));
    layout.masks[speedrun_start + @intFromEnum(Speedrun.Action.split)] = face(11);
    layout.masks[speedrun_start + @intFromEnum(Speedrun.Action.reset)] = face(13);
    try std.testing.expect(layout.valid());
    const state = layout.map(face(11) | face(1));
    try std.testing.expectEqual(Speedrun.Action.split.mask(), state.speedrun);
    try std.testing.expectEqual(Button.a.mask(), state.buttons);
    const before_retry = try std.json.Stringify.valueAlloc(a, layout.masks[0 .. layout.masks.len - 1], .{});
    defer a.free(before_retry);
    try std.testing.expectEqual(layout, try decode(before_retry));
    layout.masks[speedrun_start + @intFromEnum(Speedrun.Action.retry)] = face(14);
    try std.testing.expectEqual(Speedrun.Action.retry.mask(), layout.map(face(14)).speedrun);
    const encoded = try std.json.Stringify.valueAlloc(a, layout.masks, .{});
    defer a.free(encoded);
    try std.testing.expectEqual(layout, try decode(encoded));
    layout.masks[speedrun_start + @intFromEnum(Speedrun.Action.reset)] = face(11);
    try std.testing.expect(!layout.valid());
}

test "controller layout swaps face buttons, preserves independent aliases, and rejects overlapping bindings" {
    var layout: Layout = .{};
    std.mem.swap(u32, &layout.masks[0], &layout.masks[1]);
    try std.testing.expectEqual(Button.a.mask(), layout.map(face(2)).buttons);
    try std.testing.expectEqual(Button.b.mask(), layout.map(face(1)).buttons);
    try std.testing.expectEqual(Button.select.mask(), layout.map(face(3) | face(9)).buttons);
    try std.testing.expectEqual(Button.down.mask(), layout.map(@as(u32, 1) << 31).buttons);
    try std.testing.expect(layout.valid());
    layout.masks[3] = layout.masks[0];
    try std.testing.expect(!layout.valid());
}

test "controller layout preserves legacy bindings when new shortcut buttons are occupied" {
    var old: Layout = .{};
    old.masks[0] = face(7);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, old.masks[0..legacy_count], .{});
    defer std.testing.allocator.free(json);
    const layout = try decode(json);
    try std.testing.expectEqualSlices(u32, old.masks[0..legacy_count], layout.masks[0..legacy_count]);
    try std.testing.expect(!layout.map(face(7)).fast);
    try std.testing.expect(layout.map(face(8)).save);
    try std.testing.expect(layout.map(face(12)).load);
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, layout.masks, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqual(layout, try decode(encoded));
}

test "turbo controller assignments round trip and existing layouts keep their shortcuts" {
    var layout: Layout = .{};
    layout.masks[13] = face(16);
    const allocator = std.testing.allocator;
    const previous = try std.json.Stringify.valueAlloc(allocator, layout.masks[0..14], .{});
    defer allocator.free(previous);
    try std.testing.expectEqual(layout, try decode(previous));
    layout.masks[14] = face(11);
    layout.masks[15] = face(12);
    const current = try std.json.Stringify.valueAlloc(allocator, layout.masks, .{});
    defer allocator.free(current);
    const loaded = try decode(current);
    try std.testing.expectEqual(layout, loaded);
    try std.testing.expectEqual(1, loaded.map(face(11)).turbo);
    try std.testing.expectEqual(2, loaded.map(face(12)).turbo);
    const chord = loaded.map(face(1) | face(11) | face(12));
    try std.testing.expectEqual(3, chord.turbo);
    try std.testing.expectEqual(Button.a.mask(), chord.buttons);
}

test "cheat button controller binding preserves old layouts and maps independently" {
    var layout: Layout = .{};
    const old = try std.json.Stringify.valueAlloc(std.testing.allocator, layout.masks[0..16], .{});
    defer std.testing.allocator.free(old);
    try std.testing.expectEqual(layout, try decode(old));
    layout.masks[16] = face(11);
    try std.testing.expect(layout.valid());
    const held = layout.map(face(11) | face(1));
    try std.testing.expect(held.cheat_button);
    try std.testing.expectEqual(Button.a.mask(), held.buttons);
    try std.testing.expect(!layout.map(face(1)).cheat_button);
}

pub fn load(rom: ?[32]u8) ?Layout {
    const value = @import("preferences.zig").user.get(rom, "controller") orelse return null;
    return Layout.decode(value) catch null;
}

pub fn effective(rom: ?[32]u8) Layout {
    if (rom != null) if (load(rom)) |local| return local;
    return load(null) orelse .{};
}
