//! The page sends a row number. Only the host resolves paths and writes files.
const std = @import("std");
const Files = @import("../library/game_files.zig");
const Entry = @import("../library/library.zig").Entry;
const page = @import("../library/library_page.zig");
const Web = @import("windows/web_dialog.zig");
const gtk = @import("windows/gtk.zig");
const Replay = @import("shared_replay.zig");
const Allocator = std.mem.Allocator;

const Row = struct {
    file: Files.File,
    image: [32]u8,

    fn exportFile(self: Row, a: Allocator, io: std.Io, entry: Entry) !void {
        const replay = self.file.replay_state != null;
        const path = try gtk.choose(a, null, if (replay) "Export replay as a ZIP file" else "Export a copy", .save) orelse return;
        if (std.mem.eql(u8, path, self.file.path)) return error.SameFile;
        if (self.file.replay_state) |id| {
            if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".zip")) return error.ExpectedZipFile;
            const report_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(self.file.path).?, "diagnostic.json" });
            const report = std.Io.Dir.cwd().readFileAlloc(io, report_path, a, .limited(65536)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            try Replay.writeRecording(a, io, path, .{
                .game = entry.title,
                .title = self.file.name,
                .source = entry.content_hash,
                .image = &std.fmt.bytesToHex(self.image, .lower),
            }, self.file.path, id, report);
        } else try std.Io.Dir.cwd().copyFile(self.file.path, .cwd(), path, io, .{});
    }
};

pub fn show(a: Allocator, io: std.Io, entry: Entry, collection: Files.Collection) !void {
    var rows: std.ArrayList(Row) = .empty;
    var html: std.Io.Writer.Allocating = .init(a);
    const w = &html.writer;
    try w.writeAll(
        \\<!doctype html><meta charset=utf-8><meta name=color-scheme content="light dark">
        \\<style>body{margin:20px;background:var(--background);color:var(--text);font:14px system-ui;overflow-wrap:anywhere}
        \\h1{font-size:20px}h2{font-size:15px;margin-top:24px}small,p{color:var(--muted)}article{padding:12px 0;border-top:1px solid var(--border)}button{font:inherit;padding:5px 12px;float:right;margin-left:10px}</style>
        \\<button autofocus onclick="document.title='cancel'">Done</button><h1>
    );
    try page.escaped(w, entry.title);
    try w.writeAll("</h1><p>");
    if (entry.archive_path) |archive| {
        try page.escaped(w, archive);
        try w.writeAll("<br>");
    }
    try page.escaped(w, entry.path);
    try w.print("<br>SHA-1　{s}<br>Play time　{d} min</p>", .{ entry.content_hash, entry.playtime_ms / 60000 });
    if (collection.source_error) |err| try w.print("<p>Could not read the cartridge ({s}). Only indexed files appear below.</p>", .{@errorName(err)});
    for (collection.variants) |variant| {
        if (variant.files.items.len == 0) continue;
        try w.writeAll("<h2>");
        try page.escaped(w, variant.base);
        try w.print(" · {x}</h2>", .{variant.hash[0..4]});
        for (variant.files.items) |file| {
            try w.writeAll("<article>");
            if (file.replay_state != null or !std.mem.endsWith(u8, file.path, ".zaza-session")) {
                const label: []const u8 = if (file.replay_state != null) "Export Replay…" else "Export Copy…";
                try w.print("<button onclick=\"document.title='export:{d}'\">{s}</button>", .{ rows.items.len, label });
                try rows.append(a, .{ .file = file, .image = variant.hash });
            }
            try w.print("<strong>{s}</strong>　", .{@tagName(file.kind)});
            try page.escaped(w, file.name);
            try w.writeAll("<br><small>");
            try page.escaped(w, file.path);
            try w.writeAll("</small></article>");
        }
    }
    if (rows.items.len == 0) try w.writeAll("<p>No files available for export.</p>");
    try w.writeByte(0);
    while (true) {
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer pool.deinit();
        const temp = pool.allocator();
        const reply = try Web.run(temp, "Game details", .{ .width = 660, .height = 540 }, @ptrCast(html.written().ptr), "export:") orelse return;
        const row = std.fmt.parseInt(usize, reply, 10) catch continue;
        if (row >= rows.items.len) continue;
        rows.items[row].exportFile(temp, io, entry) catch |err| try @import("linux_settings.zig").showError(err);
    }
}
