//! One player per process. Keep titles in the profile and use abstract Unix
//! sockets so a crashed player's address disappears without a cleanup handler.
const std = @import("std");
const linux = std.os.linux;
const gtk = @import("windows/gtk.zig");
const Web = @import("windows/linux_web.zig");
const page = @import("../library/library_page.zig");
const Id = [32]u8;
const Entry = struct { id: Id, title: []const u8 };
var current: ?Player = null;

fn address(id: Id) linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    addr.path[1..33].* = id;
    return addr;
}

fn socket() !i32 {
    const fd = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd) != .SUCCESS) return error.PlayerSocketUnavailable;
    return @intCast(fd);
}

const Player = struct {
    io: std.Io,
    dir: std.Io.Dir,
    id: Id,
    fd: i32,
    buffer: [4096]u8 = undefined,

    fn open(io: std.Io, root: []const u8) !Player {
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var hash = std.hash.Wyhash.init(0);
        hash.update(path[0..try std.process.executablePath(io, &path)]);
        inline for (.{ "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR" }) |name| {
            if (std.c.getenv(name)) |value| hash.update(std.mem.span(value));
        }
        const folder = try std.fmt.bufPrint(&path, "{s}/players/{x}", .{ root, hash.final() });
        const dir = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{ .open_options = .{ .iterate = true } });
        errdefer dir.close(io);
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        const id = std.fmt.bytesToHex(nonce, .lower);
        const fd = try socket();
        errdefer _ = linux.close(fd);
        const addr = address(id);
        if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.PlayerSocketUnavailable;
        return .{ .io = io, .dir = dir, .fd = fd, .id = id };
    }

    fn close(self: *Player) void {
        self.dir.deleteFile(self.io, &self.id) catch {};
        self.dir.close(self.io);
        _ = linux.close(self.fd);
    }

    fn publish(self: *Player, title: []const u8) !void {
        const label = if (std.mem.startsWith(u8, title, "Zaza - ")) title[7..] else title;
        try self.dir.writeFile(self.io, .{ .sub_path = &self.id, .data = label });
    }

    fn list(self: *Player, a: std.mem.Allocator) ![]Entry {
        var entries: std.ArrayList(Entry) = .empty;
        const probe = try socket();
        defer _ = linux.close(probe);
        var it = self.dir.iterate();
        while (try it.next(self.io)) |file| {
            if (file.kind != .file or file.name.len != 32 or std.mem.indexOfNone(u8, file.name, "0123456789abcdef") != null) continue;
            const id = file.name[0..32].*;
            const addr = address(id);
            switch (linux.errno(linux.connect(probe, &addr, @sizeOf(linux.sockaddr.un)))) {
                .SUCCESS => {},
                .CONNREFUSED => {
                    self.dir.deleteFile(self.io, file.name) catch {};
                    continue;
                },
                else => continue,
            }
            const label = self.dir.readFileAlloc(self.io, file.name, a, .limited(8192)) catch continue;
            try entries.append(a, .{ .id = id, .title = label });
        }
        std.mem.sort(Entry, entries.items, {}, struct {
            fn less(_: void, lhs: Entry, rhs: Entry) bool {
                return switch (std.ascii.orderIgnoreCase(lhs.title, rhs.title)) {
                    .eq => std.mem.lessThan(u8, &lhs.id, &rhs.id),
                    .lt => true,
                    .gt => false,
                };
            }
        }.less);
        return entries.items;
    }

    fn send(self: *Player, id: Id, token: [:0]const u8) bool {
        const addr = address(id);
        return linux.sendto(self.fd, token.ptr, token.len + 1, 0, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)) == token.len + 1;
    }

    fn receive(self: *Player) ?[:0]const u8 {
        const n = linux.recvfrom(self.fd, &self.buffer, self.buffer.len, linux.MSG.TRUNC, null, null);
        if (n == 0 or n > self.buffer.len or self.buffer[n - 1] != 0) return null;
        return self.buffer[0 .. n - 1 :0];
    }
};

pub fn start(io: std.Io, root: []const u8, title: []const u8) void {
    current = Player.open(io, root) catch |err| {
        std.log.warn("Player window list unavailable ({s})", .{@errorName(err)});
        return;
    };
    publish(title);
}
pub fn publish(title: []const u8) void {
    if (current) |*player| player.publish(title) catch |err| std.log.warn("Cannot publish window title ({s})", .{@errorName(err)});
}
pub fn stop() void {
    if (current) |*player| player.close();
    current = null;
}
pub fn poll() void {
    if (receive()) |token| @import("linux_activation").request(token);
}
fn receive() ?[:0]const u8 {
    return if (current) |*player| player.receive() else null;
}
pub fn present(window: gtk.Object) callconv(.c) c_int {
    if (receive()) |token| {
        if (token.len != 0) gtk.api.gtk_window_set_startup_id(window, token.ptr);
        gtk.api.gtk_window_present(window);
    }
    return 1;
}

pub fn choose(io: std.Io) !void {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const player = &(current orelse return error.PlayerSocketUnavailable);
    const entries = try player.list(a);
    var html: std.Io.Writer.Allocating = .init(a);
    const w = &html.writer;
    try w.writeAll(@embedFile("windows/linux_players.html"));
    for (entries, 0..) |entry, i| {
        const active = std.mem.eql(u8, &player.id, &entry.id);
        try w.print("<button value='{d}' {s}>", .{ i, if (active) @as([]const u8, "disabled") else "" });
        try page.escaped(w, entry.title);
        if (active) try w.writeAll(" (current)");
        try w.writeAll("</button>");
    }
    try w.writeAll("<hr><button value=new>New Player Window</button><button value=cancel>Cancel</button>\x00");
    var host: Web.Host = undefined;
    try host.init("Player Windows", 400, 340, Web.dialog_script);
    defer host.deinit();
    const answer = try Web.dialog(&host, a, @ptrCast(html.written().ptr), "choose:") orelse return;
    if (std.mem.eql(u8, answer, "new")) return gtk.newPlayer(io, a);
    const index = std.fmt.parseInt(usize, answer, 10) catch return;
    if (index >= entries.len) return;
    // Request the token while the chooser still owns keyboard focus.
    const token = gtk.activationToken();
    defer gtk.api.g_free(token);
    if (!player.send(entries[index].id, if (token) |t| std.mem.span(t) else "")) return error.PlayerWindowClosed;
    // Closing the source window first can invalidate the seat serial on
    // Wayland. Give the compositor time to transfer focus, with a deadline
    // for a paused target or a window manager that refuses the request.
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 300 * std.time.ns_per_ms;
    while (!host.closed and gtk.api.gtk_window_is_active(host.window) != 0 and std.Io.Clock.awake.now(io).nanoseconds < deadline) {
        if (gtk.api.g_main_context_iteration(null, 0) == 0) try io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "Linux player windows publish titles, switch and discard closed peers" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const io = std.testing.io;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    var first = try Player.open(io, root);
    defer first.close();
    try first.publish("Zaza - A.gba");
    var second = try Player.open(io, root);
    defer second.close();
    try second.publish("Game Library");
    try second.publish("B · Replay");
    const entries = try first.list(a);
    try std.testing.expectEqual(2, entries.len);
    try std.testing.expectEqualStrings("A.gba", entries[0].title);
    try std.testing.expectEqualStrings("B · Replay", entries[1].title);
    try std.testing.expect(first.send(entries[1].id, "test-token"));
    try std.testing.expectEqualStrings("test-token", second.receive().?);
    try std.testing.expect(first.receive() == null);
    var stale = try Player.open(io, root);
    try stale.publish("stale");
    stale.dir.close(io);
    _ = linux.close(stale.fd);
    try std.testing.expectEqual(2, (try first.list(a)).len);
    try std.testing.expect(!first.send(stale.id, ""));
}
