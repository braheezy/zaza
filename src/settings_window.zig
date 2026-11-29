const std = @import("std");
const Settings = @import("scoped_settings.zig");

pub fn edit(a: std.mem.Allocator, rom: ?[32]u8, title: ?[]const u8, audio_available: bool, launch: *Settings.Launch, context: anytype, comptime configure_keyboard: fn (@TypeOf(context)) void) !void {
    const before = Settings.load(rom);
    var html: std.Io.Writer.Allocating = .init(a);
    defer html.deinit();
    try html.writer.writeAll(@embedFile("settings.html") ++ "<textarea hidden id='initial'>");
    const json = try std.json.Stringify.valueAlloc(a, .{ .settings = before, .game = title, .audio_available = audio_available, .launch = launch.* }, .{});
    defer a.free(json);
    try @import("library_page.zig").escaped(&html.writer, json);
    try html.writer.writeAll("</textarea><script>" ++ @embedFile("settings.js") ++ "</script>\x00");
    const reply = try @import("web_dialog.zig").runWithAction(a, "Settings", .{ .width = 520, .height = 520 }, @ptrCast(html.written().ptr), "settings:", context, configure_keyboard) orelse return;
    defer a.free(reply);
    const parsed = try std.json.parseFromSlice(Settings, a, reply, .{});
    defer parsed.deinit();
    try before.commit(parsed.value, rom, launch);
}
