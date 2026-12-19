const std = @import("std");
const Prefs = @import("preferences.zig");
const Last = @import("last_session.zig");
const gtk = @import("windows/gtk.zig");
const Web = @import("windows/web_dialog.zig");
const page = @import("../library/library_page.zig");
const Allocator = std.mem.Allocator;

pub const Request = union(enum) { resume_last, rom: []const u8 };
const key = "recent_roms";
const limit = 10;

fn recent(a: Allocator, value: ?[]const u8) ![]const []const u8 {
    const paths = try a.alloc([]const u8, limit);
    var count: usize = 0;
    var items = std.mem.tokenizeScalar(u8, value orelse "", ',');
    while (items.next()) |hex| {
        if (hex.len > 2 * std.Io.Dir.max_path_bytes) continue;
        const path = std.fmt.hexToBytes(try a.alloc(u8, hex.len / 2), hex) catch continue;
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) continue;
        paths[count] = path;
        count += 1;
        if (count == limit) break;
    }
    return paths[0..count];
}

fn prepend(a: Allocator, value: ?[]const u8, path: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("{x}", .{path});
    var count: usize = 1;
    for (try recent(a, value)) |item| {
        if (std.mem.eql(u8, item, path)) continue;
        try out.writer.print(",{x}", .{item});
        count += 1;
        if (count == limit) break;
    }
    return out.written();
}

pub fn remember(a: Allocator, path: []const u8) !void {
    // Another player can launch between reading the list and locking zaza.ini.
    while (true) {
        const old = Prefs.user.get(null, key);
        const value = try prepend(a, old, path);
        Prefs.user.save(&.{.{ .rom = null, .key = key, .value = value, .expected = .{ .value = old } }}) catch |err| {
            if (err != error.PreferencesChanged) return err;
            try Prefs.user.reload();
            continue;
        };
        return;
    }
}

pub fn openRom(a: Allocator, parent: ?gtk.Object) !?Request {
    const path = try gtk.choose(a, parent, "Open ROM", .rom) orelse return null;
    return .{ .rom = path };
}

pub fn choose(result: Allocator, io: std.Io, root: []const u8) !?Request {
    while (true) {
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer pool.deinit();
        const a = pool.allocator();
        try Prefs.user.reload();
        const paths = try recent(a, Prefs.user.get(null, key));
        const enabled = Prefs.user.resumeOnLaunch();
        var html: std.Io.Writer.Allocating = .init(a);
        const w = &html.writer;
        try w.writeAll(
            \\<!doctype html><meta charset=utf-8><style>
            \\body{font:14px system-ui;margin:18px;background:var(--background);color:var(--text)}
            \\button{padding:6px 10px}h2{font-size:16px}
            \\main{max-height:340px;overflow:auto;padding:3px}
            \\main button{display:block;width:100%;text-align:left;margin-bottom:4px}
            \\span,small{display:block;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
            \\small{opacity:.75}footer{text-align:right;margin-top:12px}</style>
            \\<button value=resume
        );
        std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ root, Last.filename }), .{}) catch try w.writeAll(" disabled");
        try w.writeAll(">Resume Last Session</button> <button value=toggle>Resume on Launch: ");
        try w.writeAll(if (enabled) "On" else "Off");
        try w.writeAll("</button><h2>Open Recent</h2><main>");
        if (paths.len == 0) try w.writeAll("<p>No recent games.</p>");
        for (paths, 0..) |path, i| {
            try w.print("<button value={d}><span>", .{i});
            try page.escaped(w, std.fs.path.basename(path));
            try w.writeAll("</span><small>");
            try page.escaped(w, std.fs.path.dirname(path) orelse "");
            try w.writeAll("</small></button>");
        }
        try w.writeAll(
            \\</main><footer><button value=cancel>Cancel</button></footer><script>
            \\document.onclick=e=>{const b=e.target.closest('button');if(b)document.title='choose:'+b.value};
            \\document.onkeydown=e=>{
            \\  if(e.key==='Escape')document.title='choose:cancel';
            \\  if(e.key==='ArrowUp'||e.key==='ArrowDown'){
            \\    e.preventDefault();
            \\    globalThis.dialogGamepad(e.key==='ArrowUp'?'up':'down');
            \\  }
            \\};
            \\document.querySelector('button:enabled').focus();
            \\</script>
        );
        try w.writeByte(0);
        const reply = try Web.run(a, "Sessions", .{ .width = 490, .height = 530 }, @ptrCast(html.written().ptr), "choose:") orelse return null;
        if (std.mem.eql(u8, reply, "toggle")) {
            try Prefs.saveNumber(null, "resume_on_launch", @intFromBool(!enabled));
            continue;
        }
        if (std.mem.eql(u8, reply, "resume")) return .resume_last;
        const i = std.fmt.parseInt(usize, reply, 10) catch return null;
        if (i >= paths.len) return null;
        return .{ .rom = try result.dupe(u8, paths[i]) };
    }
}

test "recent ROMs keep ten absolute paths and move repeat launches to the front" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var value: ?[]const u8 = null;
    for (0..12) |i| value = try prepend(a, value, try std.fmt.allocPrint(a, "/a,#;/{d}.gba", .{i}));
    const paths = try recent(a, try prepend(a, value, "/a,#;/5.gba"));
    try std.testing.expectEqual(limit, paths.len);
    try std.testing.expectEqualStrings("/a,#;/5.gba", paths[0]);
    try std.testing.expectEqualStrings("/a,#;/11.gba", paths[1]);
    try std.testing.expectEqualStrings("/a,#;/2.gba", paths[9]);
}
