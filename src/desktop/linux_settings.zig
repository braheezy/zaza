const std = @import("std");
const Web = @import("windows/web_dialog.zig");
const Input = @import("windows/input_settings.zig");
const Layout = @import("controller_layout.zig");
const Keyboard = @import("windows/keyboard_window.zig");
const Settings = @import("scoped_settings.zig");
const Prefs = @import("preferences.zig");
const page = @import("../library/library_page.zig");

fn notice(title: [:0]const u8, heading: []const u8, text: []const u8) !void {
    var html: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer html.deinit();
    const w = &html.writer;
    try w.writeAll("<!doctype html><meta charset=utf-8><style>body{font:15px system-ui;margin:24px;overflow-wrap:anywhere;white-space:pre-wrap}button{float:right;padding:6px 20px}</style><h2>");
    try page.escaped(w, heading);
    try w.writeAll("</h2><p>");
    try page.escaped(w, text);
    try w.writeAll("</p><button autofocus onclick=\"document.title='cancel'\">Close</button>\x00");
    _ = try Web.run(std.heap.page_allocator, title, .{ .width = 480, .height = 300 }, @ptrCast(html.written().ptr), "done:");
}
pub fn showError(err: anyerror) !void {
    try notice("Zaza", "Could not complete the request", @errorName(err));
}
pub const Recovery = enum { states, report, quit };

pub fn recovery(failure: anyerror, pc: u32) !Recovery {
    const a = std.heap.page_allocator;
    const html = try std.fmt.allocPrintSentinel(a,
        \\<!doctype html><meta charset=utf-8><meta name=color-scheme content="light dark">
        \\<style>body{{font:15px system-ui;margin:24px}}button{{font:inherit;padding:6px}}</style>
        \\<h2>Game stopped</h2><p>{s} at 0x{x:0>8}</p>
        \\<p>Load a save state to resume play. Closing the game keeps your last battery save.</p>
        \\<button autofocus onclick="document.title='choose:states'">Load State…</button>
        \\<button onclick="document.title='choose:report'">Save Report</button>
        \\<button onclick="document.title='choose:quit'">Close Game</button>
    , .{ @errorName(failure), pc }, 0);
    defer a.free(html);
    const answer = try Web.run(a, "Game stopped", .{ .width = 480, .height = 265 }, html.ptr, "choose:") orelse return .quit;
    defer a.free(answer);
    return std.meta.stringToEnum(Recovery, answer) orelse .quit;
}

pub fn details(entry: @import("../library/library.zig").Entry) !void {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    try notice("Game details", entry.title, try std.fmt.allocPrint(pool.allocator(), "{s}\n{s}\n\nSHA-1  {s}\nPlay time  {d} min", .{ entry.archive_path orelse "", entry.path, entry.content_hash, entry.playtime_ms / 60000 }));
}

pub fn edit() !void {
    var launch: Settings.Launch = .{};
    try editGame(null, null, &launch);
}

pub fn editGame(rom: ?[32]u8, title: ?[]const u8, launch: *Settings.Launch) !void {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const controller = Layout.effective(null);
    const before = Settings.load(rom);
    var layout: [512]u8 = undefined;
    const encoded = Keyboard.effective(null).encode(&layout);
    var local_buf: [512]u8 = undefined;
    const local = if (rom != null) Keyboard.load(rom) else null;
    const layouts: Input.Layouts = .{ .defaults = encoded, .overrides = if (local) |keys| keys.encode(&local_buf) else null };
    const local_controller = if (rom != null) Layout.load(rom) else null;
    const controllers: Input.ControllerLayouts = .{ .defaults = controller.masks, .overrides = if (local_controller) |pad| pad.masks else null };
    const data = try std.json.Stringify.valueAlloc(a, .{
        .appearance = "system",
        .themes = .{"system"},
        .hosted = false,
        .track_playtime = Prefs.user.trackPlaytime(),
        .settings = before,
        .presets = Settings.presets,
        .layouts = layouts,
        .controllers = controllers,
        .factory_controller = (Layout{}).masks,
        .game = title,
        .audio_available = true,
        .audio_pane = false,
        .outputs = [_]u8{},
        .output_key = "",
        .launch = launch.*,
    }, .{});
    var html: std.Io.Writer.Allocating = .init(a);
    const w = &html.writer;
    try w.writeAll(@embedFile("windows/settings.html") ++ "<textarea hidden id=initial>");
    try page.escaped(w, data);
    try w.writeAll("</textarea><style>" ++ @embedFile("appearance.css") ++ "</style><script>" ++ @embedFile("windows/dialog_gamepad.js") ++ "\n" ++ @embedFile("windows/settings.js") ++ "\n" ++ @embedFile("windows/controller.js") ++
        \\
        \\for (const el of [outputDevice,themeSelect]) el.closest('.row').hidden = true;
        \\</script>
    ++ "\x00");
    const Linux = @import("windows/linux_web.zig");
    var host: Web.Host = undefined;
    try host.init("Settings", 600, 615, Linux.dialog_script);
    defer host.deinit();
    host.load(@ptrCast(html.written().ptr), null);
    while (host.next()) |msg| {
        defer std.heap.page_allocator.free(msg);
        if (std.mem.eql(u8, msg, "cancel")) return;
        if (std.mem.startsWith(u8, msg, "live:")) {
            host.controller_session = try std.fmt.parseInt(u32, msg[5..], 10);
            host.last_physical = null;
            continue;
        }
        host.controller_session = null;
        if (std.mem.startsWith(u8, msg, "action:")) {
            const colon = std.mem.indexOfScalarPos(u8, msg, 7, ':') orelse continue;
            const current = Keyboard.Bindings.decode(msg[colon + 1 ..]) catch continue;
            const config = try @import("desktop_config.zig").load(Prefs.user.io, a, Prefs.user.text);
            if (try Keyboard.edit(null, current, &config, true)) |next| {
                var buf: [512]u8 = undefined;
                const js = try std.fmt.allocPrintSentinel(a, "acceptKeyboardLayout({f})", .{std.json.fmt(next.encode(&buf), .{})}, 0);
                host.evalPage(js);
            }
            continue;
        }
        const prefix = "settings:";
        if (!std.mem.startsWith(u8, msg, prefix)) continue;
        const Draft = struct { settings: Settings, controllers: Input.ControllerLayouts, layouts: Input.Layouts, track_playtime: bool };
        const draft = try std.json.parseFromSliceLeaky(Draft, a, msg[prefix.len..], .{ .ignore_unknown_fields = true });
        var changes: std.ArrayList(Prefs.Change) = .empty;
        try Input.appendChanges(a, rom, layouts, controllers, draft.layouts, draft.controllers, &changes);
        var next_launch = launch.*;
        try before.appendChanges(draft.settings, rom, a, &changes, &next_launch);
        if (draft.track_playtime != Prefs.user.trackPlaytime()) try changes.append(a, try Prefs.Change.integer(a, null, "track_playtime", @intFromBool(draft.track_playtime)));
        try Prefs.user.save(changes.items);
        launch.* = next_launch;
        return;
    }
}
