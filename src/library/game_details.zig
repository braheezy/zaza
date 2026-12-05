//! Native actions address items in the current details view by index.
const std = @import("std");
const objc = @import("objc");
const Files = @import("game_files.zig");
const Entry = @import("library.zig").Entry;
const Source = @import("library_archive.zig").Source;
const escaped = @import("library_page.zig").escaped;
const Web = @import("../desktop/windows/web_dialog.zig");
const Id = objc.objc.Id;

pub fn show(gpa: std.mem.Allocator, io: std.Io, host: *Web.Host, root: []const u8, entry: Entry, rom: ?Source, patch: ?Source, app: anytype, comptime edit: fn (@TypeOf(app), ?*Web.Host, ?[32]u8, ?[]const u8) anyerror!void) !void {
    while (true) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        if (!try view(arena.allocator(), io, host, root, entry, rom, patch, app, edit)) return;
    }
}

fn view(a: std.mem.Allocator, io: std.Io, host: *Web.Host, root: []const u8, entry: Entry, rom: ?Source, patch: ?Source, app: anytype, comptime edit: fn (@TypeOf(app), ?*Web.Host, ?[32]u8, ?[]const u8) anyerror!void) !bool {
    const collection = try Files.collect(a, io, root, entry.content_hash, rom, patch);
    const variants = collection.variants;
    var html: std.Io.Writer.Allocating = .init(a);
    defer html.deinit();
    const w = &html.writer;
    try w.writeAll(@embedFile("game_details.html") ++ "<main><button id=done>← Library</button><header><h1>");
    try escaped(w, entry.title);
    try w.writeAll("</h1></header><details><summary>File information</summary><dl><dt>Library file</dt><dd>");
    try escaped(w, entry.path);
    try w.writeAll("</dd><dt>Format</dt><dd>");
    try escaped(w, if (entry.kind == .rom) "Game Boy Advance ROM" else @tagName(entry.format));
    try w.writeAll("</dd><dt>SHA-1</dt><dd><code>");
    try escaped(w, entry.content_hash);
    try w.writeAll("</code></dd>");
    if (entry.last_played > 0) {
        try w.print("<dt>Last played</dt><dd><time data-ms='{d}'></time></dd>", .{entry.last_played});
    }
    try w.writeAll("</dl></details>");
    if (collection.source_error != null) {
        try w.writeAll("<p>The library file or its base could not be matched. Check its location and rescan the library.</p>");
    } else if (variants.len == 0) try w.writeAll("<p>Choose a base game for this patch to see its files and settings.</p>");
    for (variants, 0..) |v, i| {
        try w.writeAll("<section><div class=heading><h2>");
        if (entry.kind == .patch) {
            try w.writeAll("Base game · ");
            try escaped(w, v.base);
            if (variants.len > 1) try w.print(" <code>({x})</code>", .{v.hash[0..4]});
        } else try w.writeAll("Game files");
        try w.print("</h2><button data-command='settings:{d}'>Game Settings…</button></div>", .{i});
        inline for (.{ .save, .state, .screenshot, .recording }, .{ "Battery saves", "Save states", "Screenshots", "Recordings" }) |kind, title| {
            try w.writeAll("<div class=group><h3>" ++ title ++ "</h3>");
            if (kind == .screenshot or kind == .recording) {
                const capture: Files.Capture = if (kind == .screenshot) .screenshot else .movie;
                try w.print("<button data-attach='{s}:{d}'>Link existing {s}…</button>", .{ @tagName(capture), i, @tagName(capture) });
            }
            try w.writeAll("</div>");
            var count: usize = 0;
            for (v.files.items, 0..) |file, j| {
                if (file.kind != kind) continue;
                count += 1;
                try w.writeAll("<article><div><strong>");
                try escaped(w, file.name);
                try w.writeAll("</strong><small>");
                try escaped(w, file.path);
                try w.print("</small></div><button data-command='file:{d}:{d}'>Show in Finder</button></article>", .{ i, j });
            }
            if (count == 0) try w.writeAll("<p class=empty>None found</p>");
        }
        try w.writeAll("</section>");
    }
    try w.writeAll("</main>\x00");
    const Context = struct {
        owner: @TypeOf(app),
        host: *Web.Host,
        title: []const u8,
        variants: []const Files.Variant,
        allocator: std.mem.Allocator,

        fn action(self: *@This(), request: []const u8, _: *Id) !void {
            var parts = std.mem.splitScalar(u8, request, ':');
            const verb = parts.next() orelse return;
            const i = std.fmt.parseInt(usize, parts.next() orelse return, 10) catch return;
            if (i >= self.variants.len) return;
            const v = self.variants[i];
            if (std.mem.eql(u8, verb, "settings")) {
                if (parts.next() == null) try edit(self.owner, self.host, v.hash, self.title);
            } else if (std.mem.eql(u8, verb, "file")) {
                const j = std.fmt.parseInt(usize, parts.next() orelse return, 10) catch return;
                if (j >= v.files.items.len or parts.next() != null) return;
                const path = try self.allocator.dupeZ(u8, v.files.items[j].path);
                defer self.allocator.free(path);
                const Workspace = objc.objc.ExternClass("NSWorkspace", Id, objc.foundation.ObjectInterface, &.{});
                const send = objc.objc.msgSend;
                const string = objc.foundation.String.stringWithUTF8String;
                const workspace = send(Workspace.class(), "sharedWorkspace", *Id, .{});
                if (!send(workspace, "selectFile:inFileViewerRootedAtPath:", bool, .{ string(path), string("") }))
                    @import("../desktop/macos_menu.zig").showError("Couldn’t reveal the file", path, error.FileNotFound);
            }
        }
    };
    var context = Context{ .owner = app, .host = host, .title = entry.title, .variants = variants, .allocator = a };
    const reply = try Web.runWithAction(host, a, "Game Details", .{ .width = 600, .height = 520 }, @ptrCast(html.written().ptr), "attach:", &context, Context.action, null) orelse return false;
    var parts = std.mem.splitScalar(u8, reply, ':');
    const kind = std.meta.stringToEnum(Files.Capture, parts.next() orelse return false) orelse return false;
    const i = std.fmt.parseInt(usize, parts.next() orelse return false, 10) catch return false;
    if (i >= variants.len or parts.next() != null) return false;
    if (@import("../desktop/macos_menu.zig").chooseExistingCapture(kind)) |path| {
        const location: Files.Location = .{ .root = root, .image = variants[i].hash };
        try location.putCapture(io, kind, path);
    }
    return true;
}
