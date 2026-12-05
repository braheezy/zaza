//! Seek through the central directory. Decompress only a requested regular file.
const std = @import("std");
const Zip = @This();
const Member = @import("library_archive.zig").Archive.Member;
const zip = std.zip;
const alloc = std.heap.page_allocator;

reader: std.Io.File.Reader,
iterator: zip.Iterator,
current: zip.Iterator.Entry = undefined,
file_buffer: [8192]u8 = undefined,
name: [65535]u8 = undefined,

pub fn open(io: std.Io, path: []const u8) !*Zip {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    errdefer file.close(io);
    const self = try alloc.create(Zip);
    errdefer alloc.destroy(self);
    self.reader = file.reader(io, &self.file_buffer);
    self.iterator = try zip.Iterator.init(&self.reader);
    if (self.iterator.cd_record_count > 16384) return error.TooManyArchiveEntries;
    return self;
}
pub fn close(self: *Zip) void {
    self.reader.file.close(self.reader.io);
    alloc.destroy(self);
}
pub fn next(self: *Zip) !?Member {
    while (try self.iterator.next()) |entry| {
        try self.reader.seekTo(entry.header_zip_offset);
        const header = try self.reader.interface.takeStruct(zip.CentralDirectoryFileHeader, .little);
        const name = self.name[0..entry.filename_len];
        try self.reader.interface.readSliceAll(name);
        const kind = (header.external_file_attributes >> 28) & 15;
        if ((header.version_made_by >> 8 == 3 and kind != 0 and kind != 8) or
            header.external_file_attributes & 0x10 != 0 or std.mem.endsWith(u8, name, "/") or
            name.len == 0 or !std.unicode.utf8ValidateSlice(name)) continue;
        self.current = entry;
        return .{ .name = name, .size = std.math.cast(usize, entry.uncompressed_size) orelse return error.StreamTooLong };
    }
    return null;
}
pub fn readInto(self: *Zip, bytes: []u8, cancel: ?*std.atomic.Value(bool)) !void {
    const entry = self.current;
    if (entry.compression_method != .store and entry.compression_method != .deflate) return error.UnsupportedCompressionMethod;
    if (entry.uncompressed_size != bytes.len or (entry.compression_method == .store and entry.compressed_size != bytes.len)) return error.InvalidArchive;
    try self.reader.seekTo(entry.file_offset);
    const h = try self.reader.interface.takeStruct(zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &h.signature, &zip.local_file_header_sig) or h.flags.encrypted or h.filename_len != entry.filename_len or h.compression_method != entry.compression_method) return error.InvalidArchive;
    var local_name: [65535]u8 = undefined;
    try self.reader.interface.readSliceAll(local_name[0..h.filename_len]);
    if (!std.mem.eql(u8, local_name[0..h.filename_len], self.name[0..entry.filename_len])) return error.InvalidArchive;
    try self.reader.interface.discardAll(h.extra_len);
    var compressed_buffer: [4096]u8 = undefined;
    var limited = self.reader.interface.limited(.limited64(entry.compressed_size), &compressed_buffer);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&limited.interface, .raw, &window);
    const reader = if (entry.compression_method == .store) &limited.interface else &inflate.reader;
    var pos: usize = 0;
    while (pos < bytes.len) {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        const chunk = bytes[pos..][0..@min(256 * 1024, bytes.len - pos)];
        try reader.readSliceAll(chunk);
        pos += chunk.len;
    }
    if (try reader.readSliceShort(local_name[0..1]) != 0 or std.hash.Crc32.hash(bytes) != entry.crc32) return error.InvalidArchive;
}
