//! Named desktop palettes in the portable INI. Keep the public vocabulary
//! independent of the WebKit selectors and the native appearance names.
const std = @import("std");
const objc = @import("objc");
const Prefs = @import("preferences.zig");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;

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

var active: Palette = .{};
var top: ?*View = null;

// Modal editors are nested. Keep their underlying pages in sync as well.
pub const View = struct {
    web: *Id,
    parent: ?*View,

    pub fn attach(self: *View, web: *Id) void {
        self.* = .{ .web = web, .parent = top };
        top = self;
    }

    pub fn detach(self: *View) void {
        std.debug.assert(top == self);
        top = self.parent;
    }
};

pub fn restore() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const items = try catalog(arena.allocator());
    try apply(items.get(preference()) orelse .{});
}

fn css(a: std.mem.Allocator, palette: Palette) ![]const u8 {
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

pub fn load(web: *Id, html: [*:0]const u8, origin: ?*Id) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const document = try std.fmt.allocPrintSentinel(a, "{s}<style id=zaza-appearance>{s}</style>", .{ std.mem.span(html), try css(a, active) }, 0);
    _ = send(web, "loadHTMLString:baseURL:", ?*Id, .{ string(document), origin });
}

pub fn apply(palette: Palette) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const script = try std.fmt.allocPrintSentinel(a, "document.getElementById('zaza-appearance')?.replaceChildren({f})", .{std.json.fmt(try css(a, palette), .{})}, 0);
    const Appearance = objc.objc.ExternClass("NSAppearance", Id, objc.foundation.ObjectInterface, &.{});
    const native = switch (palette.base) {
        .system => null,
        .light, .dark => send(Appearance.class(), "appearanceNamed:", ?*Id, .{string(if (palette.base == .dark) "NSAppearanceNameDarkAqua" else "NSAppearanceNameAqua")}),
    };
    send(objc.app_kit.Application.sharedApplication(), "setAppearance:", void, .{native});
    active = palette;
    var view = top;
    while (view) |v| : (view = v.parent)
        send(v.web, "evaluateJavaScript:completionHandler:", void, .{ string(script), @as(?*Id, null) });
}
