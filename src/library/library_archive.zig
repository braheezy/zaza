//! Read individual regular files using macOS libarchive. Member names never become output paths.
const std = @import("std");
const Handle = opaque {};
const Entry = opaque {};
extern "archive" fn archive_read_new() ?*Handle;
extern "archive" fn archive_read_support_format_7zip(*Handle) c_int;
extern "archive" fn archive_read_support_format_zip(*Handle) c_int;
extern "archive" fn archive_read_support_format_rar(*Handle) c_int;
extern "archive" fn archive_read_support_format_rar5(*Handle) c_int;
extern "archive" fn archive_read_open_filename(*Handle, [*:0]const u8, usize) c_int;
extern "archive" fn archive_read_next_header(*Handle, *?*Entry) c_int;
extern "archive" fn archive_entry_pathname_utf8(*Entry) ?[*:0]const u8;
extern "archive" fn archive_entry_size(*Entry) i64;
extern "archive" fn archive_entry_filetype(*Entry) c_uint;
extern "archive" fn archive_read_data(*Handle, [*]u8, usize) isize;
extern "archive" fn archive_read_free(*Handle) c_int;

pub const Archive = struct {
    handle: *Handle,
    count: usize = 0,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !Archive {
        if (@import("builtin").os.tag != .macos) return error.UnsupportedArchive;
        const name = try allocator.dupeZ(u8, path);
        defer allocator.free(name);
        const h = archive_read_new() orelse return error.OutOfMemory;
        errdefer _ = archive_read_free(h);
        _ = archive_read_support_format_zip(h);
        _ = archive_read_support_format_7zip(h);
        _ = archive_read_support_format_rar(h);
        _ = archive_read_support_format_rar5(h);
        if (archive_read_open_filename(h, name, 64 * 1024) != 0) return error.InvalidArchive;
        return .{ .handle = h };
    }

    pub fn close(a: Archive) void {
        if (@import("builtin").os.tag == .macos) _ = archive_read_free(a.handle);
    }

    pub const Member = struct { name: []const u8, size: usize };
    pub fn next(a: *Archive) !?Member {
        if (@import("builtin").os.tag != .macos) return error.UnsupportedArchive;
        while (a.count < 16384) {
            var entry: ?*Entry = null;
            const rc = archive_read_next_header(a.handle, &entry);
            if (rc == 1) return null;
            if (rc != 0) return error.InvalidArchive;
            a.count += 1;
            const e = entry orelse return error.InvalidArchive;
            if (archive_entry_filetype(e) != 0o100000) continue;
            const name = std.mem.span(archive_entry_pathname_utf8(e) orelse continue);
            const size = std.math.cast(usize, archive_entry_size(e)) orelse continue;
            if (!std.unicode.utf8ValidateSlice(name)) continue;
            return .{ .name = name, .size = size };
        }
        return error.TooManyArchiveEntries;
    }

    pub fn read(a: Archive, allocator: std.mem.Allocator, member: Member, limit: usize) ![]u8 {
        if (@import("builtin").os.tag != .macos) return error.UnsupportedArchive;
        if (member.size > limit) return error.StreamTooLong;
        const bytes = try allocator.alloc(u8, member.size);
        errdefer allocator.free(bytes);
        try a.readInto(bytes, null);
        return bytes;
    }

    pub fn readInto(a: Archive, bytes: []u8, cancel: ?*std.atomic.Value(bool)) !void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
            const n = archive_read_data(a.handle, bytes[pos..].ptr, @min(bytes.len - pos, 256 * 1024));
            if (n <= 0) return error.InvalidArchive;
            pos += @intCast(n);
        }
        var tail: [1]u8 = undefined;
        if (archive_read_data(a.handle, &tail, 1) != 0) return error.InvalidArchive;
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
        var archive = try Archive.open(allocator, s.path);
        defer archive.close();
        while (try archive.next()) |member| {
            if (std.mem.eql(u8, member.name, wanted)) return archive.read(allocator, member, limit);
        }
        return error.ArchiveMemberMissing;
    }
};
