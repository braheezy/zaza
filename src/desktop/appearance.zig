//! Named desktop palettes in the portable INI. Keep the public vocabulary
//! independent of the WebKit selectors and the native appearance names.
const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;

const Theme = @import("palette.zig");
pub const Palette = Theme.Palette;
pub const Catalog = Theme.Catalog;
pub const catalog = Theme.catalog;
pub const preference = Theme.preference;
const css = Theme.css;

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
