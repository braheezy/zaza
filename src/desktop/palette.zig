//! Portable theme parsing and WebKit styles.
const std = @import("std");
const Prefs = @import("preferences.zig");
const Colors = struct {
    background: ?u24 = null,
    surface: ?u24 = null,
    control: ?u24 = null,
    text: ?u24 = null,
    muted: ?u24 = null,
    border: ?u24 = null,
    accent: ?u24 = null,
    on_accent: ?u24 = null,
    selection: ?u24 = null,
    on_selection: ?u24 = null,
    focus: ?u24 = null,
};

const Scheme = enum { system, light, dark };
pub const Palette = struct { base: Scheme = .system, colors: Colors = .{} };
pub const Catalog = std.StringArrayHashMapUnmanaged(Palette);

pub fn catalog(arena: std.mem.Allocator) !Catalog {
    var items: Catalog = .empty;
    inline for (.{ Scheme.system, Scheme.light, Scheme.dark }) |scheme|
        try items.put(arena, @tagName(scheme), .{ .base = scheme });
    var current: ?*Palette = null;
    var lines = std.mem.tokenizeScalar(u8, Prefs.user.text, '\n');
    while (lines.next()) |line| switch (Prefs.Line.parse(line)) {
        .section => |section| {
            current = null;
            if (!std.mem.startsWith(u8, section, "theme.")) continue;
            const name = section["theme.".len..];
            if (name.len == 0 or name.len > 64 or std.meta.stringToEnum(Scheme, name) != null) continue;
            for (name) |c| {
                if (!(std.ascii.isAlphanumeric(c) or c == ' ' or c == '-' or c == '_')) break;
            } else {
                const entry = try items.getOrPut(arena, try arena.dupe(u8, name));
                if (!entry.found_existing) entry.value_ptr.* = .{ .base = .dark };
                current = entry.value_ptr;
            }
        },
        .property => |kv| if (current) |palette| {
            if (std.mem.eql(u8, kv.key, "base")) {
                palette.base = std.meta.stringToEnum(Scheme, kv.value) orelse continue;
            } else if (kv.value.len == 6) {
                for (kv.value) |c| {
                    if (!std.ascii.isHex(c)) break;
                } else inline for (std.meta.fields(Colors)) |field| {
                    if (std.mem.eql(u8, kv.key, field.name))
                        @field(palette.colors, field.name) = std.fmt.parseInt(u24, kv.value, 16) catch unreachable;
                }
            }
        },
        .other => {},
    };
    return items;
}

pub fn preference() []const u8 {
    return Prefs.user.get(null, "appearance") orelse "system";
}

pub fn css(a: std.mem.Allocator, palette: Palette) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll(@embedFile("appearance.css"));
    try out.writer.print(":root{{color-scheme:{s};", .{switch (palette.base) {
        .system => "light dark",
        .light => "light",
        .dark => "dark",
    }});
    inline for (std.meta.fields(Colors)) |field| {
        if (@field(palette.colors, field.name)) |rgb|
            try out.writer.print("--{s}:#{x:0>6};", .{ field.name, rgb });
    }
    try out.writer.writeByte('}');
    return out.written();
}
