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

    turbo_keys: [2]?Key = .{ null, null },

    pub fn turboButton(self: Bindings, key: Key) ?Button {
        for (self.turbo_keys, [_]Button{ .a, .b }) |assigned, tag| {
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
        for (self.turbo_keys) |key| {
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
        for (&result.turbo_keys) |*slot| {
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

pub fn store(rom: ?[32]u8, layout: Bindings) !void {
    var buf: [512]u8 = undefined;
    try Prefs.user.save(&.{.{ .rom = rom, .key = "keyboard", .value = layout.encode(&buf) }});
}

const Web = @import("web_dialog.zig");

pub fn edit(host: ?*Web.Host, current: Bindings, config: *const Config, nested: bool) !?Bindings {
    var html: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer html.deinit();
    try html.writer.writeAll(@embedFile("keyboard.html"));
    const original: Bindings = .{};
    for (buttons) |tag| {
        try html.writer.print("<button class='control {s}' data-name='{s}' data-key='{s}' data-default='{s}'></button>", .{
            @tagName(tag), @tagName(tag), @tagName(current.keys.get(tag)), @tagName(original.keys.get(tag)),
        });
    }
    try html.writer.writeAll("</div><div class='turbo-keys' role='group' aria-label='Turbo keys'>");
    for (current.turbo_keys, [_][]const u8{ "Turbo A", "Turbo B" }) |key, name| {
        try html.writer.print("<button class='control' data-turbo data-name='{s}' data-key='{s}' data-default='none'></button>", .{
            name, if (key) |assigned| @tagName(assigned) else "none",
        });
    }
    try html.writer.writeAll("</div>");
    if (host != null) try html.writer.writeAll(
        \\<style>
        \\body {background:#171720;color:#f6f2e9;color-scheme:dark;min-height:100vh;display:flex;flex-direction:column}
        \\header {margin:0;padding:14px 24px;justify-content:flex-start;gap:22px;background:#1c1b25;border-bottom:1px solid #393842}
        \\header h1 {font:500 22px Georgia,serif}
        \\#cancel {color:#e4c796;background:transparent;border:0;padding:4px 0}
        \\footer {position:sticky;bottom:0;order:1;margin:auto 0 0;padding:12px 24px;background:#1c1b25;border-top:1px solid #393842}
        \\footer button {background:#34313e;color:#f6f2e9;border-color:#47434f}
        \\#save {background:#e4c796;color:#211d19}
        \\.console {flex-shrink:0}
        \\</style><script>
        \\const backToInput = document.querySelector('#cancel');
        \\backToInput.textContent = '← Input settings';
        \\document.querySelector('header').prepend(backToInput);
        \\</script>
    );
    try html.writer.writeAll("<script>const reserved = new Set([");
    for (std.enums.values(Key)) |key| {
        if (config.action(key, .{}) != null) try html.writer.print("'{s}',", .{@tagName(key)});
    }
    try html.writer.writeAll("]);\n");
    if (nested) try html.writer.writeAll("document.querySelector('#save').textContent='Done';\n");
    try html.writer.writeAll("" ++ @embedFile("keyboard.js") ++ "</script>\x00");
    const allocator = std.heap.page_allocator;
    const value = try Web.runWithAction(host, allocator, "Configure Keyboard", .{ .width = 660, .height = 420 }, @ptrCast(html.written().ptr), "save:", {}, null, null) orelse return null;
    defer allocator.free(value);
    return try Bindings.decode(value);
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
