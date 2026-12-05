//! Local foreground playtime, keyed by the same content fingerprint as library favorites.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Dir = Io.Dir;
const filename_len = 40 + ".ms".len;
pub const Totals = std.StringHashMapUnmanaged(u64);

pub const Timer = struct {
    previous_ns: ?i96 = null,
    pending_ns: u64 = 0,

    pub fn sample(self: *Timer, now_ns: i96, active: bool) void {
        if (active) {
            if (self.previous_ns) |previous| {
                const elapsed = now_ns - previous;
                if (elapsed > 0) self.pending_ns +|= @intCast(elapsed);
            }
            self.previous_ns = now_ns;
        } else self.previous_ns = null;
    }

    pub fn flush(self: *Timer, io: Io, root: []const u8, hash: *const [40]u8) !void {
        const ms = self.pending_ns / std.time.ns_per_ms;
        if (ms == 0) return;
        const profile = try Dir.cwd().createDirPathOpen(io, root, .{});
        defer profile.close(io);
        const dir = try profile.createDirPathOpen(io, "Playtime", .{});
        defer dir.close(io);
        const lock = try dir.createFile(io, "totals.lock", .{ .truncate = false, .lock = .exclusive });
        defer lock.close(io);
        const name = hash.* ++ ".ms".*;
        const prior = read(dir, io, &name) catch |err| switch (err) {
            error.FileNotFound => 0,
            else => return err,
        };
        var buf: [32]u8 = undefined;
        var output = try dir.createFileAtomic(io, &name, .{ .replace = true });
        defer output.deinit(io);
        try output.file.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "{d}\n", .{prior +| ms}));
        try output.replace(io);
        self.pending_ns -= ms * std.time.ns_per_ms;
    }
};

pub fn validFilename(name: []const u8) bool {
    if (name.len != filename_len or !std.mem.endsWith(u8, name, ".ms")) return false;
    for (name[0..40]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

pub fn read(dir: Dir, io: Io, name: []const u8) !u64 {
    var buf: [32]u8 = undefined;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    const size = try file.readPositionalAll(io, &buf, 0);
    if (size == buf.len) return error.InvalidPlaytime;
    return std.fmt.parseInt(u64, std.mem.trim(u8, buf[0..size], "\r\n"), 10);
}

// Load on the library worker. Only titles with recorded time have files to read.
pub fn load(arena: Allocator, io: Io, root: []const u8) !Totals {
    var totals: Totals = .empty;
    const path = try std.fs.path.join(arena, &.{ root, "Playtime" });
    const dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return totals,
        else => return err,
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !validFilename(entry.name)) continue;
        const ms = read(dir, io, entry.name) catch |err| {
            std.log.warn("reading library playtime for {s}: {s}", .{ entry.name, @errorName(err) });
            continue;
        };
        try totals.put(arena, try arena.dupe(u8, entry.name[0..40]), ms);
    }
    return totals;
}

pub fn label(buffer: []u8, ms: u64) ![]const u8 {
    const minutes = ms / std.time.ms_per_min;
    if (minutes == 0) return "Under 1 min";
    if (minutes < 60) return std.fmt.bufPrint(buffer, "{d} min", .{minutes});
    if (minutes % 60 == 0) return std.fmt.bufPrint(buffer, "{d} h", .{minutes / 60});
    return std.fmt.bufPrint(buffer, "{d} h {d} min", .{ minutes / 60, minutes % 60 });
}

test "playtime counts active wall time and merges independently flushed player windows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const game = "a" ** 40;
    const hack = "b" ** 40;
    var timer: Timer = .{};
    timer.sample(0, true);
    timer.sample(1250 * std.time.ns_per_ms, true);
    timer.sample(1300 * std.time.ns_per_ms, false);
    timer.sample(200 * std.time.ns_per_s, true);
    timer.sample(201 * std.time.ns_per_s, true);
    try timer.flush(io, root, game);
    try timer.flush(io, root, game);
    var peer: Timer = .{ .pending_ns = 3000 * std.time.ns_per_ms };
    try peer.flush(io, root, game);
    peer.pending_ns = 1700 * std.time.ns_per_ms;
    try peer.flush(io, root, hack);
    const totals = try load(a, io, root);
    try std.testing.expectEqual(@as(u64, 5250), totals.get(game).?);
    try std.testing.expectEqual(@as(u64, 1700), totals.get(hack).?);
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Under 1 min", try label(&buf, 5250));
    try std.testing.expectEqualStrings("1 h 2 min", try label(&buf, 62 * std.time.ms_per_min));
}
