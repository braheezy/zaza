//! Per-folder ROM fingerprints. Paths are relative and are only looked up after a directory walk.
const std = @import("std");
const Cache = @This();

pub const Stamp = struct {
    inode: u64,
    size: u64,
    modified: i96,
    changed: i96,

    pub fn from(stat: std.Io.File.Stat) Stamp {
        return .{ .inode = stat.inode, .size = stat.size, .modified = stat.mtime.nanoseconds, .changed = stat.ctime.nanoseconds };
    }
};

pub const Record = struct {
    path: []const u8,
    stamp: Stamp,
    members: ?[]const @import("library_archive.zig").Archive.Member = null,
    // An empty hash remembers a rejected cartridge too.
    hash: []const u8,
    source: ?@import("../patches/bps.zig").Info = null,
};

allocator: std.mem.Allocator,
path: []const u8,
old: std.StringHashMapUnmanaged(Record) = .empty,
current: std.ArrayList(Record) = .empty,
hits: usize = 0,

pub fn open(arena: std.mem.Allocator, io: std.Io, root: []const u8, folder: []const u8) !Cache {
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(folder, &digest, .{});
    var cache: Cache = .{ .allocator = arena, .path = try std.fmt.allocPrint(arena, "{s}/v2-{x}.json", .{ root, &digest }) };
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, cache.path, arena, .limited(32 * 1024 * 1024)) catch return cache;
    const records = std.json.parseFromSliceLeaky([]Record, arena, bytes, .{}) catch return cache;
    for (records) |record| {
        if (record.hash.len != 0 and record.hash.len != 40) continue;
        for (record.hash) |byte| if (!std.ascii.isHex(byte)) break else {} else {
            try cache.old.put(arena, record.path, record);
        }
    }
    return cache;
}

pub fn lookup(cache: *Cache, path: []const u8, stamp: Stamp) !?Record {
    const record = cache.old.get(path) orelse return null;
    if (!std.meta.eql(stamp, record.stamp)) return null;
    try cache.current.append(cache.allocator, record);
    cache.hits += 1;
    return record;
}

pub fn remember(cache: *Cache, path: []const u8, stamp: Stamp, hash: []const u8, source: ?@import("../patches/bps.zig").Info) !void {
    try cache.current.append(cache.allocator, .{
        .path = try cache.allocator.dupe(u8, path),
        .stamp = stamp,
        .source = source,
        .hash = try cache.allocator.dupe(u8, hash),
    });
}

// An early launch or folder change can interrupt a scan. Keep verified new
// fingerprints and retain old records for paths the walker has not reached.
pub fn checkpoint(cache: *Cache, io: std.Io) !void {
    if (cache.hits == cache.current.items.len) return;
    for (cache.current.items) |record| _ = cache.old.remove(record.path);
    var remaining = cache.old.valueIterator();
    while (remaining.next()) |record| try cache.current.append(cache.allocator, record.*);
    try cache.save(io);
}

pub fn save(cache: Cache, io: std.Io) !void {
    if (cache.hits == cache.current.items.len and cache.hits == cache.old.count()) return;
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(cache.path).?, .{});
    defer dir.close(io);
    var output = try dir.createFileAtomic(io, std.fs.path.basename(cache.path), .{ .replace = true });
    defer output.deinit(io);
    var buffer: [8192]u8 = undefined;
    var writer = output.file.writer(io, &buffer);
    try std.json.Stringify.value(cache.current.items, .{}, &writer.interface);
    try writer.interface.flush();
    try output.replace(io);
}
