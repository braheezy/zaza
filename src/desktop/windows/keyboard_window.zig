const std = @import("std");
const Prefs = @import("../preferences.zig");
const Config = @import("../desktop_config.zig");
const Button = @import("libzaza").input.Button;
const Key = Config.Key;
const buttons = std.meta.tags(Button);

pub const Bindings = struct {
    keys: std.EnumArray(Button, Key) = .init(.{
        .a = .x,
        .b = .z,
        .l = .a,
        .r = .s,
        .start = .enter,
        .select = .left_shift,
        .up = .up,
        .down = .down,
        .left = .left,
        .right = .right,
    }),

    optional_keys: [3]?Key = @splat(null), // Turbo A, Turbo B, cheat-device button.

    pub fn turboButton(self: Bindings, key: Key) ?Button {
        for (self.optional_keys[0..2], [_]Button{ .a, .b }) |assigned, tag| {
            if (assigned == key) return tag;
        }
        return null;
    }

    pub fn button(self: Bindings, key: Key) ?Button {
        for (buttons) |tag| if (self.keys.get(tag) == key) return tag;
        return null;
    }

    pub fn encode(self: Bindings, buf: *[512]u8) [:0]const u8 {
        var w = std.Io.Writer.fixed(buf);
        for (buttons, 0..) |tag, i| {
            if (i != 0) w.writeByte(',') catch unreachable;
            w.writeAll(@tagName(self.keys.get(tag))) catch unreachable;
        }
        for (self.optional_keys) |key| {
            w.writeByte(',') catch unreachable;
            w.writeAll(if (key) |assigned| @tagName(assigned) else "none") catch unreachable;
        }
        w.writeByte(0) catch unreachable;
        return buf[0 .. w.end - 1 :0];
    }

    pub fn decode(value: []const u8) !Bindings {
        var tokens = std.mem.splitScalar(u8, value, ',');
        var result: Bindings = .{};
        var seen = std.EnumSet(Key).initEmpty();
        for (buttons) |tag| {
            const key = std.meta.stringToEnum(Key, tokens.next() orelse return error.InvalidBindings) orelse return error.InvalidBindings;
            if (key == .unknown or seen.contains(key)) return error.InvalidBindings;
            result.keys.set(tag, key);
            seen.insert(key);
        }
        // Older layouts end after the ten GBA buttons.
        if (tokens.peek() == null) return result;
        for (&result.optional_keys, 0..) |*slot, index| {
            if (index == 2 and tokens.peek() == null) break; // Layout saved before the cheat button.
            const token = tokens.next() orelse return error.InvalidBindings;
            if (std.mem.eql(u8, token, "none")) continue;
            const key = std.meta.stringToEnum(Key, token) orelse return error.InvalidBindings;
            if (key == .unknown or seen.contains(key)) return error.InvalidBindings;
            seen.insert(key);
            slot.* = key;
        }
        if (tokens.next() != null) return error.InvalidBindings;
        return result;
    }
};

pub fn load(rom: ?[32]u8) ?Bindings {
    const value = Prefs.user.get(rom, "keyboard") orelse return null;
    return Bindings.decode(value) catch null;
}

pub fn effective(rom: ?[32]u8) Bindings {
    if (rom != null) if (load(rom)) |local| return local;
    return load(null) orelse .{};
}

pub fn writeKeyboardConfig(w: *std.Io.Writer, config: *const Config) !void {
    var buf: [512]u8 = undefined;
    try w.print("<script>const factoryKeys = '{s}'.split(','); const reserved = new Set([", .{(Bindings{}).encode(&buf)});
    for (std.enums.values(Key)) |key| {
        const reserved = if (@import("builtin").os.tag == .linux) switch (key) {
            .escape, .space, .f1, .f2, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => true,
            else => config.action(key, .{}) != null,
        } else config.action(key, .{}) != null;
        if (reserved) try w.print("'{s}',", .{@tagName(key)});
    }
    try w.writeAll("]);</script>");
}

test "turbo keyboard layout accepts legacy and unassigned bindings and saves distinct keys" {
    const old = "x,z,left_shift,enter,right,left,up,down,s,a";
    var layout = try Bindings.decode(old);
    try std.testing.expectEqual(Bindings{}, layout);
    layout = try Bindings.decode(old ++ ",c,none");
    try std.testing.expectEqual(Button.a, layout.turboButton(.c).?);
    try std.testing.expectEqual(null, layout.button(.c));
    try std.testing.expectEqual(null, layout.turboButton(.x));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(layout, try Bindings.decode(layout.encode(&buf)));
    try std.testing.expectError(error.InvalidBindings, Bindings.decode(old ++ ",x,none"));
    try std.testing.expectError(error.InvalidBindings, Bindings.decode(old ++ ",c,c"));
    try std.testing.expectError(error.InvalidBindings, Bindings.decode(old ++ ",c"));
}

test "cheat button keyboard binding preserves turbo layouts and rejects collisions" {
    const old = "x,z,left_shift,enter,right,left,up,down,s,a,c,none";
    try std.testing.expectEqual(null, (try Bindings.decode(old)).optional_keys[2]);
    const layout = try Bindings.decode(old ++ ",v");
    try std.testing.expectEqual(Key.v, layout.optional_keys[2].?);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(layout, try Bindings.decode(layout.encode(&buf)));
    try std.testing.expectError(error.InvalidBindings, Bindings.decode(old ++ ",c"));
}
