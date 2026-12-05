//! Physical input bits 0–23 are numbered buttons. Bits 24–27 are D-pad
//! directions (right, left, up, down) and bits 28–31 are stick directions.
const std = @import("std");
const input = @import("libzaza").input;
const Button = input.Button;
const Layout = @This();

const legacy_count = 11;
pub const Masks = [14]u32;
// GBA buttons, library, fast-forward, quick save, quick load.
masks: Masks = .{
    face(1),            face(2),           face(9) | face(3), face(10),
    directions(.right), directions(.left), directions(.up),   directions(.down),
    face(6),            face(5),           face(4),           face(7),
    face(8),            face(12),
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
    library: bool = false,
    fast: bool = false,
    save: bool = false,
    load: bool = false,
};

pub fn map(self: Layout, physical: u32) State {
    var buttons: input.Buttons = 0;
    for (std.enums.values(Button)) |button| {
        if (self.masks[@intFromEnum(button)] & physical != 0) buttons |= button.mask();
    }
    return .{
        .buttons = buttons,
        .library = self.masks[10] & physical != 0,
        .fast = self.masks[11] & physical != 0,
        .save = self.masks[12] & physical != 0,
        .load = self.masks[13] & physical != 0,
    };
}

pub fn decode(json: []const u8) !Layout {
    var storage: [1024]u8 = undefined;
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
        layout.masks.len => @memcpy(&layout.masks, masks),
        else => return error.InvalidControllerLayout,
    }
    if (!layout.valid()) return error.InvalidControllerLayout;
    return layout;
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
