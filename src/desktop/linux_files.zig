//! GTK actions for the shared Game Details page. The page only supplies
//! indices into the host's current collection, never filesystem paths.
const std = @import("std");
const gtk = @import("windows/gtk.zig");
const Web = @import("windows/linux_web.zig");
const Settings = @import("linux_settings.zig");
const Files = @import("../library/game_files.zig");
const Allocator = std.mem.Allocator;

pub fn showError(_: []const u8, _: []const u8, err: anyerror) void {
    Settings.showError(err) catch std.log.err("Game details: {s}", .{@errorName(err)});
}

pub fn run(a: Allocator, html: [*:0]const u8, context: anytype) !?[]const u8 {
    var host: Web.Host = undefined;
    try host.init("Game Details", 740, 680, Web.dialog_script);
    defer host.deinit();
    const styled = try std.fmt.allocPrintSentinel(a, "{s}<style>{s}</style><script>{s}</script>", .{ std.mem.span(html), @embedFile("appearance.css"), @embedFile("windows/dialog_gamepad.js") }, 0);
    host.load(styled.ptr, null);
    while (host.next()) |msg| {
        defer std.heap.page_allocator.free(msg);
        if (std.mem.eql(u8, msg, "cancel")) break;
        if (std.mem.startsWith(u8, msg, "details:")) return try a.dupe(u8, msg["details:".len..]);
        if (!std.mem.startsWith(u8, msg, "action:")) continue;
        const colon = std.mem.indexOfScalarPos(u8, msg, "action:".len, ':') orelse continue;
        context.action(msg[colon + 1 ..], host.window) catch |err| try Settings.showError(err);
    }
    return null;
}

pub fn editGame(_: @import("linux_backup.zig"), _: ?*Web.Host, rom: ?[32]u8, title: ?[]const u8) anyerror!void {
    var launch: @import("scoped_settings.zig").Launch = .{};
    var outputs: @import("linux_audio_outputs.zig") = .{ .allocator = @import("preferences.zig").user.allocator };
    defer outputs.deinit();
    _ = try Settings.editGame(rom, title, &launch, null, &outputs, null);
}

pub fn exportCopy(io: std.Io, parent: gtk.Object, file: Files.File) !void {
    const a = std.heap.page_allocator;
    const path = try gtk.saveAs(a, parent, "Export a Copy", .copy, std.fs.path.basename(file.path)) orelse return;
    defer a.free(path);
    if (std.mem.eql(u8, path, file.path)) return error.SameFile;
    try std.Io.Dir.cwd().copyFile(file.path, .cwd(), path, io, .{});
}

pub const ReplayExport = struct { path: []const u8, display: bool };

pub fn replayExport(a: Allocator, game: []const u8, diagnostic: bool) !?ReplayExport {
    var display = false;
    if (!diagnostic) {
        const html =
            \\<!doctype html><meta charset=utf-8><style>body{font:14px system-ui;margin:20px}footer{text-align:right;margin-top:24px}button{font:inherit;padding:5px 12px}</style>
            \\<label><input type=checkbox id=display> Include my display settings</label>
            \\<footer><button onclick="document.title='cancel'">Cancel</button>
            \\<button autofocus onclick="document.title='export:'+Number(document.querySelector('#display').checked)">Continue…</button></footer>
        ;
        const reply = try Web.run(a, "Export Replay", .{ .width = 360, .height = 130 }, html, "export:") orelse return null;
        display = std.mem.eql(u8, reply, "1");
    }
    const suggested = try std.fmt.allocPrint(a, "{s} {s}.zip", .{ game, if (diagnostic) @as([]const u8, "Bug Report") else "Replay" });
    const path = try gtk.saveAs(a, Web.currentWindow(), if (diagnostic) "Export Bug Report" else "Export Replay", .replay, suggested) orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".zip")) return error.ExpectedZipFile;
    return .{ .path = path, .display = display };
}

pub fn bios(a: Allocator) !?[]const u8 {
    return gtk.choose(a, Web.currentWindow(), "Choose a 16 KiB GBA BIOS", .bios);
}

pub fn capture(a: Allocator, kind: Files.Capture) !?[]const u8 {
    return switch (kind) {
        .screenshot => gtk.choose(a, Web.currentWindow(), "Link Existing Screenshot", .screenshot),
        .movie => gtk.choose(a, Web.currentWindow(), "Link Existing Movie", .movie),
    };
}
