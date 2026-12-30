const std = @import("std");
const Prefs = @import("../preferences.zig");
const Config = @import("../desktop_config.zig");
const Button = @import("libzaza").input.Button;
const Key = Config.Key;
const buttons = std.meta.tags(Button);
const Speedrun = @import("../speedrun_controls.zig");
const speedrun_start: usize = 3;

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

    // Turbo A, Turbo B, cheat-device button, then speedrun actions.
    optional_keys: [speedrun_start + std.meta.tags(Speedrun.Action).len]?Key = .{ null, null, null, .one, .zero, .two, .three, .four, .five, null },

    pub fn speedrunAction(self: Bindings, key: Key) ?Speedrun.Action {
        for (std.enums.values(Speedrun.Action)) |control| {
            if (self.optional_keys[speedrun_start + @as(usize, @intFromEnum(control))] == key) return control;
        }
        return null;
    }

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
        // Older layouts end after the GBA buttons, turbo buttons, or cheat button.
        var index: usize = 0;
        while (tokens.next()) |token| : (index += 1) {
            if (index >= result.optional_keys.len) return error.InvalidBindings;
            const slot = &result.optional_keys[index];
            if (std.mem.eql(u8, token, "none")) {
                slot.* = null;
                continue;
            }
            const key = std.meta.stringToEnum(Key, token) orelse return error.InvalidBindings;
            if (key == .unknown or seen.contains(key)) return error.InvalidBindings;
            seen.insert(key);
            slot.* = key;
        }
        switch (index) {
            0, 2, speedrun_start => {
                // Preserve the user's older assignments when adding defaults.
                for (result.optional_keys[speedrun_start..]) |*slot| {
                    if (slot.*) |key| {
                        if (seen.contains(key)) slot.* = null else seen.insert(key);
                    }
                }
            },
            speedrun_start + 6, result.optional_keys.len => {},
            else => return error.InvalidBindings,
        }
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

test "speedrun keyboard defaults and migrated bindings avoid game input collisions" {
    const bindings: Bindings = .{};
    try std.testing.expectEqual(Speedrun.Action.split, bindings.speedrunAction(.one).?);
    try std.testing.expectEqual(Speedrun.Action.reset, bindings.speedrunAction(.zero).?);
    try std.testing.expectEqual(null, bindings.speedrunAction(.x));
    const legacy = "one,z,left_shift,enter,right,left,up,down,s,a,none,none,two";
    const migrated = try Bindings.decode(legacy);
    try std.testing.expectEqual(Button.a, migrated.button(.one).?);
    try std.testing.expectEqual(null, migrated.speedrunAction(.one));
    try std.testing.expectEqual(null, migrated.speedrunAction(.two));
    try std.testing.expectEqual(Speedrun.Action.skip, migrated.speedrunAction(.three).?);
    const previous = legacy ++ ",none,zero,none,three,four,five";
    var retry = try Bindings.decode(previous);
    try std.testing.expectEqual(null, retry.speedrunAction(.six));
    retry.optional_keys[retry.optional_keys.len - 1] = .six;
    try std.testing.expectEqual(Speedrun.Action.retry, retry.speedrunAction(.six).?);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(migrated, try Bindings.decode(migrated.encode(&buf)));
    try std.testing.expectEqual(retry, try Bindings.decode(retry.encode(&buf)));
}
