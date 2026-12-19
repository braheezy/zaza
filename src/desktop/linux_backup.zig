//! Own the profile lock across the library, player and settings window.
const std = @import("std");
const Prefs = @import("preferences.zig");
const Backup = @import("portable_backup.zig");
const Inventory = @import("../library/game_files.zig").Inventory;
const Profile = @This();
const Allocator = std.mem.Allocator;

lock: std.Io.File,
paths: Backup.Profile,

pub fn open(init: std.process.Init) !Profile {
    const a = init.arena.allocator();
    const data = init.environ_map.get("XDG_DATA_HOME") orelse "";
    const base = if (std.fs.path.isAbsolute(data)) data else try std.fs.path.join(a, &.{ init.environ_map.get("HOME") orelse return error.MissingHomeDirectory, ".local/share" });
    const root = try std.fs.path.join(a, &.{ base, "zaza" });
    const dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, root, .{});
    defer dir.close(init.io);
    const lock = try dir.createFile(init.io, "profile.lock", .{ .truncate = false, .lock = .shared });
    errdefer lock.close(init.io);
    const config = try Prefs.userPath(init);
    Prefs.user = .{ .allocator = init.gpa, .io = init.io, .path = config };
    try Prefs.user.reload();
    return .{ .lock = lock, .paths = .{ .root = root, .config = config, .layout = .xdg } };
}

pub fn close(self: Profile) void {
    self.lock.close(Prefs.user.io);
    Prefs.user.allocator.free(Prefs.user.text);
}

pub fn transfer(self: Profile, path: []const u8, restoring: bool) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".zip")) return error.ExpectedZipFile;
    const io = Prefs.user.io;
    self.lock.unlock(io);
    defer self.lock.lock(io, .shared) catch |err| std.debug.panic("profile lock: {s}", .{@errorName(err)});
    if (!try self.lock.tryLock(io, .exclusive)) return error.BackupOtherPlayers;
    defer self.lock.unlock(io);
    var arena = std.heap.ArenaAllocator.init(Prefs.user.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (restoring) {
        _ = try Backup.restoreZip(a, io, self.paths, path, Inventory);
        try Prefs.user.reload();
    } else {
        try Prefs.user.reload();
        try Backup.exportZip(Prefs.user.allocator, io, self.paths, path, try snapshot(a, Prefs.user.text), Inventory);
    }
}

fn snapshot(a: Allocator, text: []const u8) ![]Backup.Preference {
    var rows: std.ArrayList(Backup.Preference) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var defaults = false;
    while (lines.next()) |line| switch (Prefs.Line.parse(line)) {
        .section => |section| defaults = std.mem.eql(u8, section, "defaults"),
        .property => |property| {
            if (!defaults) continue;
            const dot = std.mem.indexOfScalar(u8, property.key, '.') orelse continue;
            const game = property.key[dot + 1 ..];
            if (game.len != 40) continue;
            var bytes: [20]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, game) catch continue;
            const kind = std.meta.stringToEnum(@FieldType(Backup.Preference, "kind"), property.key[0..dot]) orelse continue;
            var row: Backup.Preference = .{ .game = game, .kind = kind };
            switch (kind) {
                .base => row.text = try std.fmt.allocPrint(a, "{s}\n", .{property.value}),
                .cover => {
                    row.text = try decodeCover(a, property.value) orelse property.value;
                    if (row.text.len > 8192 or !std.unicode.utf8ValidateSlice(row.text) or std.mem.indexOfScalar(u8, row.text, 0) != null) continue;
                },
                .played => row.number = try std.math.mul(i64, try std.fmt.parseInt(i64, property.value, 10), std.time.ms_per_s),
                else => row.number = try std.fmt.parseInt(i64, property.value, 10),
            }
            try rows.append(a, row);
        },
        .other => {},
    };
    return rows.items;
}

// Older Linux builds stored the one-based position instead of the filename.
pub fn decodeCover(a: Allocator, value: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, value, "hex:")) return null;
    const hex = value[4..];
    return std.fmt.hexToBytes(try a.alloc(u8, hex.len / 2), hex) catch null;
}
