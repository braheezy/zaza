const std = @import("std");
const rar = @import("rarz");
const Rar = @This();
const Member = @import("library_archive.zig").Archive.Member;
const pages = std.heap.page_allocator;

archive: *rar.rarz_archive,
data: []u8,
count: u32,
legacy: bool,
normalized: std.ArrayList(u8) = .empty,
index: u32 = 0,
crc: ?u32 = null,

pub fn open(io: std.Io, path: []const u8) !Rar {
    // rarz borrows the compressed bytes until the handle is closed. Keep them
    // outside the library scan's arena so each archive is freed immediately.
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, pages, .limited(256 * 1024 * 1024));
    errdefer pages.free(data);
    const handle = rar.rarz_open(data.ptr, data.len) orelse return error.InvalidArchive;
    errdefer rar.rarz_close(handle);
    if (rar.rarz_header_encrypted(handle) != 0) return error.UnsupportedArchive;
    const count = rar.rarz_file_count(handle);
    if (count > 16384) return error.TooManyArchiveEntries;
    if (rar.rarz_max_dictionary_size(handle) > 128 * 1024 * 1024) return error.StreamTooLong;
    return .{ .archive = handle, .data = data, .count = count, .legacy = rar.rarz_archive_format(handle) == 15 };
}

pub fn close(self: Rar) void {
    rar.rarz_close(self.archive);
    pages.free(self.data);
    var normalized = self.normalized;
    normalized.deinit(pages);
}

pub fn next(self: *Rar) !?Member {
    while (self.index < self.count) {
        const i = self.index;
        self.index += 1;
        var entry: rar.rarz_file_entry = undefined;
        if (rar.rarz_file_info(self.archive, i, &entry) != 0) return error.InvalidArchive;
        if (entry.is_directory != 0 or entry.is_encrypted != 0 or entry.split_before != 0 or entry.split_after != 0) continue;
        var meta: rar.rarz_metadata = undefined;
        if (rar.rarz_file_metadata(self.archive, i, &meta) != 0) return error.InvalidArchive;
        const kind = meta.attributes & 0o170000;
        if (meta.has_posix_mode != 0 and kind != 0 and kind != 0o100000) continue;
        if (entry.name_len == 0) continue;
        var name: []const u8 = entry.name[0..entry.name_len];
        if (self.legacy) {
            // Older Windows archives can store a legacy name followed by an encoded Unicode suffix.
            name = std.mem.sliceTo(name, 0);
            if (std.mem.indexOfScalar(u8, name, '\\') != null) {
                self.normalized.clearRetainingCapacity();
                try self.normalized.appendSlice(pages, name);
                std.mem.replaceScalar(u8, self.normalized.items, '\\', '/');
                name = self.normalized.items;
            }
        }
        if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or std.mem.indexOfScalar(u8, name, 0) != null) continue;
        self.crc = if (entry.crc32 != 0 or self.legacy) entry.crc32 else null;
        return .{ .name = name, .size = std.math.cast(usize, entry.unpacked_size) orelse return error.StreamTooLong };
    }
    return null;
}

pub fn readInto(self: Rar, bytes: []u8, cancel: ?*std.atomic.Value(bool)) !void {
    if (cancel) |c| if (c.load(.acquire)) return error.Canceled;
    const written = rar.rarz_extract_to_buffer(self.archive, self.index - 1, bytes.ptr, bytes.len);
    if (written < 0 or bytes.len != written) return error.InvalidArchive;
    if (cancel) |c| if (c.load(.acquire)) return error.Canceled;
    if (self.crc) |crc| if (std.hash.Crc32.hash(bytes) != crc) return error.ChecksumError;
}
