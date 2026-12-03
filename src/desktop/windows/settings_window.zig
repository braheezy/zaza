const std = @import("std");
const Settings = @import("../scoped_settings.zig");

const Keyboard = @import("keyboard_window.zig");
const Config = @import("../desktop_config.zig");
const objc = @import("objc");
const Layouts = struct { defaults: []const u8, overrides: ?[]const u8 };

fn configureKeyboard(config: *const Config, request: []const u8, web: *objc.objc.Id) !void {
    const original = try Keyboard.Bindings.decode(request);
    const edited = try Keyboard.edit(original, config, true) orelse return;
    var buf: [512]u8 = undefined;
    var script: [560]u8 = undefined;
    // The encoded values are validated Key enum names.
    const js = try std.fmt.bufPrintZ(&script, "acceptKeyboardLayout('{s}')", .{edited.encode(&buf)});
    objc.objc.msgSend(web, "evaluateJavaScript:completionHandler:", void, .{ objc.foundation.String.stringWithUTF8String(js), @as(?*anyopaque, null) });
}

pub fn edit(a: std.mem.Allocator, rom: ?[32]u8, title: ?[]const u8, audio_available: bool, launch: *Settings.Launch, config: *const Config) !void {
    const before = Settings.load(rom);
    const global = Keyboard.effective(null);
    const local = if (rom != null) Keyboard.load(rom) else null;
    var global_buf: [512]u8 = undefined;
    var local_buf: [512]u8 = undefined;
    const layouts: Layouts = .{ .defaults = global.encode(&global_buf), .overrides = if (local) |v| v.encode(&local_buf) else null };
    var html: std.Io.Writer.Allocating = .init(a);
    defer html.deinit();
    try html.writer.writeAll(@embedFile("settings.html") ++ "<textarea hidden id='initial'>");
    const json = try std.json.Stringify.valueAlloc(a, .{ .settings = before, .layouts = layouts, .game = title, .audio_available = audio_available, .launch = launch.* }, .{});
    defer a.free(json);
    try @import("../../library/library_page.zig").escaped(&html.writer, json);
    try html.writer.writeAll("</textarea><script>" ++ @embedFile("settings.js") ++ "</script>\x00");
    const reply = try @import("web_dialog.zig").runWithAction(a, "Settings", .{ .width = 520, .height = 520 }, @ptrCast(html.written().ptr), "settings:", config, configureKeyboard) orelse return;
    defer a.free(reply);
    const parsed = try std.json.parseFromSlice(struct { settings: Settings, layouts: Layouts }, a, reply, .{});
    defer parsed.deinit();
    const after = parsed.value;
    const new_global = try Keyboard.Bindings.decode(after.layouts.defaults);
    const new_local = if (after.layouts.overrides) |encoded| try Keyboard.Bindings.decode(encoded) else null;
    try before.commit(after.settings, rom, launch);
    if (!std.meta.eql(global, new_global)) Keyboard.store(null, new_global);
    if (rom != null and !std.meta.eql(local, new_local)) Keyboard.store(rom, new_local);
}
