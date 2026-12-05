//! Archive member names stay in memory and are never used as output paths.
const std = @import("std");
const Rar = @import("rar_archive.zig");
const Zip = @import("zip_archive.zig");
const Seven = @import("seven_archive.zig");

pub const Archive = union(enum) {
    rar: Rar,
    zip: *Zip,
    seven: *Seven,

    pub const Member = struct { name: []const u8, size: usize };

    pub fn open(a: std.mem.Allocator, io: std.Io, path: []const u8) !Archive {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".zip")) return .{ .zip = try Zip.open(io, path) };
        if (std.ascii.eqlIgnoreCase(ext, ".7z")) return .{ .seven = try Seven.open(io, path) };
        return .{ .rar = try Rar.open(a, path) };
    }

    pub fn close(self: Archive) void {
        switch (self) {
            inline else => |backend| backend.close(),
        }
    }

    pub fn next(self: *Archive) !?Member {
        return switch (self.*) {
            .rar => |*rar| rar.next(),
            inline else => |backend| backend.next(),
        };
    }

    pub fn read(self: Archive, a: std.mem.Allocator, member: Member, limit: usize) ![]u8 {
        if (member.size > limit) return error.StreamTooLong;
        const bytes = try a.alloc(u8, member.size);
        errdefer a.free(bytes);
        try self.readInto(bytes, null);
        return bytes;
    }

    pub fn readInto(self: Archive, bytes: []u8, cancel: ?*std.atomic.Value(bool)) !void {
        return switch (self) {
            inline else => |backend| backend.readInto(bytes, cancel),
        };
    }
};

pub const Source = struct {
    path: []const u8,
    member: ?[]const u8 = null,

    pub fn name(s: Source) []const u8 {
        return std.fs.path.basename(s.member orelse s.path);
    }

    pub fn read(s: Source, io: std.Io, allocator: std.mem.Allocator, limit: usize) ![]u8 {
        const wanted = s.member orelse return std.Io.Dir.cwd().readFileAlloc(io, s.path, allocator, .limited(limit));
        var archive = try Archive.open(allocator, io, s.path);
        defer archive.close();
        while (try archive.next()) |member| {
            if (std.mem.eql(u8, member.name, wanted)) return archive.read(allocator, member, limit);
        }
        return error.ArchiveMemberMissing;
    }
};
