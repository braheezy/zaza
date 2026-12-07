//! Resolve library fingerprints without relying on filenames from the sender.
const std = @import("std");
const Library = @import("library.zig");
const Source = @import("library_archive.zig").Source;
const Manifest = @import("../desktop/shared_replay.zig").Manifest;
const Allocator = std.mem.Allocator;

pub const Match = struct { image: []const u8, rom: Source, patch: ?Source = null };

const Candidates = struct {
    playable: ?Source = null,
    base: ?Source = null,
    patch: ?Source = null,

    fn slot(self: *Candidates, manifest: Manifest, hash: []const u8) ?*?Source {
        if (std.ascii.eqlIgnoreCase(hash, manifest.playable_sha1 orelse manifest.source) and
            (manifest.base == null or manifest.playable_sha1 != null)) return &self.playable;
        if (std.ascii.eqlIgnoreCase(hash, manifest.base orelse return null)) return &self.base;
        if (std.ascii.eqlIgnoreCase(hash, manifest.source)) return &self.patch;
        return null;
    }

    fn resolve(self: Candidates, a: Allocator, io: std.Io, manifest: Manifest) !?Match {
        const limit = @import("libzaza").max_rom_size;
        if (self.playable) |source| {
            if (source.read(io, a, limit)) |image| {
                if (manifest.matches(image)) return .{ .image = image, .rom = source };
                a.free(image);
            } else |_| {}
        }
        const patch = self.patch orelse return null;
        const base = self.base orelse return null;
        const rom = try base.read(io, a, limit);
        defer a.free(rom);
        const delta = try patch.read(io, a, 64 * 1024 * 1024);
        defer a.free(delta);
        const image = try @import("../desktop/last_session.zig").applyPatch(a, rom, delta);
        if (manifest.matches(image)) return .{ .image = image, .rom = base, .patch = patch };
        a.free(image);
        return null;
    }
};

fn cachedSource(a: Allocator, cache: *Library.Cache, folder: []const u8, path: []const u8) !Source {
    // Archive members are keyed as archive/member in the same cache as loose ROMs.
    var parent = std.fs.path.dirname(path);
    while (parent) |dir| : (parent = std.fs.path.dirname(dir)) {
        if (cache.old.get(dir)) |record| {
            if (record.members != null) return .{
                .path = try std.fs.path.join(a, &.{ folder, dir }),
                .member = path[dir.len + 1 ..],
            };
        }
    }
    return .{ .path = try std.fs.path.join(a, &.{ folder, path }) };
}

pub fn find(gpa: Allocator, io: std.Io, manifest: Manifest, folder: []const u8, cache_root: ?[]const u8) !?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const match = try locate(arena.allocator(), gpa, io, manifest, folder, cache_root);
    return if (match) |m| m.image else null;
}

// Paths live in the scan arena. Only the verified image is owned by gpa.
pub fn locate(a: Allocator, gpa: Allocator, io: std.Io, manifest: Manifest, folder: []const u8, cache_root: ?[]const u8) !?Match {
    var cache = if (cache_root) |root| try Library.Cache.open(a, io, root, folder) else null;
    if (cache) |*c| {
        var known: Candidates = .{};
        var records = c.old.valueIterator();
        while (records.next()) |record| {
            if (record.hash.len == 0) continue;
            const slot = known.slot(manifest, record.hash) orelse continue;
            slot.* = try cachedSource(a, c, folder, record.path);
        }
        if (known.resolve(gpa, io, manifest) catch null) |image| return image;
    }

    // A moved or newly added ROM may not have been seen in Game Library yet.
    var canceled = std.atomic.Value(bool).init(false);
    const entries = try Library.scan(a, io, folder, &canceled, if (cache) |*c| c else null);
    var found: Candidates = .{};
    for (entries) |entry| {
        const slot = found.slot(manifest, entry.content_hash) orelse continue;
        slot.* = .{ .path = try std.fs.path.join(a, &.{ folder, entry.archive_path orelse entry.path }), .member = entry.member };
    }
    if (try found.resolve(gpa, io, manifest)) |match| return match;
    // Older patch manifests may only identify the finished image by BLAKE3.
    if (manifest.playable_sha1 == null) {
        for (entries) |entry| {
            if (entry.kind != .rom) continue;
            const source: Source = .{ .path = try std.fs.path.join(a, &.{ folder, entry.archive_path orelse entry.path }), .member = entry.member };
            const candidate: Candidates = .{ .playable = source };
            if (try candidate.resolve(gpa, io, manifest)) |match| return match;
        }
    }
    return null;
}
