const std = @import("std");
const Layout = @import("../controller_layout.zig");
const Prefs = @import("../preferences.zig");
const Keyboard = @import("keyboard_window.zig");
pub const Layouts = struct { defaults: []const u8, overrides: ?[]const u8 };

pub const ControllerLayouts = struct { defaults: Layout.Masks, overrides: ?Layout.Masks };

pub fn appendChanges(a: std.mem.Allocator, rom: ?[32]u8, layouts: Layouts, controllers: ControllerLayouts, edited: Layouts, next: ControllerLayouts, changes: *std.ArrayList(Prefs.Change)) !void {
    const local = if (layouts.overrides) |encoded| try Keyboard.Bindings.decode(encoded) else null;
    _ = try Keyboard.Bindings.decode(edited.defaults);
    const new_local = if (edited.overrides) |encoded| try Keyboard.Bindings.decode(encoded) else null;
    if (!(Layout{ .masks = next.defaults }).valid()) return error.InvalidControllerLayout;
    if (next.overrides) |masks| {
        if (!(Layout{ .masks = masks }).valid()) return error.InvalidControllerLayout;
    }
    if (!std.meta.eql(controllers.defaults, next.defaults)) {
        try changes.append(a, .{ .rom = null, .key = "controller", .value = try std.json.Stringify.valueAlloc(a, next.defaults, .{}) });
    }
    if (rom != null and !std.meta.eql(controllers.overrides, next.overrides)) {
        try changes.append(a, .{ .rom = rom, .key = "controller", .value = if (next.overrides) |masks| try std.json.Stringify.valueAlloc(a, masks, .{}) else null });
    }
    if (!std.mem.eql(u8, layouts.defaults, edited.defaults)) {
        try changes.append(a, .{ .rom = null, .key = "keyboard", .value = edited.defaults });
    }
    if (rom != null and !std.meta.eql(local, new_local)) {
        try changes.append(a, .{ .rom = rom, .key = "keyboard", .value = edited.overrides });
    }
}
