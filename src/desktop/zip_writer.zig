//! Streaming ZIP32 writer shared by portable backups and input replays.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zip = std.zip;
pub const max_entries = 32_000;
pub const max_bytes = std.math.maxInt(u32) - 1;
const Member = struct { name: []const u8, offset: u32, size: u32, crc: u32 };
const Archive = @This();

a: Allocator,
file: Io.File,
io: Io,
offset: u64 = 0,
entries: std.ArrayList(Member) = .empty,

fn write(self: *Archive, bytes: []const u8) !void {
    if (self.offset + bytes.len > max_bytes) return error.BackupTooLarge;
    try self.file.writePositionalAll(self.io, bytes, self.offset);
    self.offset += bytes.len;
}

fn headerBytes(comptime T: type, header: T) [@sizeOf(T)]u8 {
    var bytes: [@sizeOf(T)]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    out.writeStruct(header, .little) catch unreachable;
    return bytes;
}

pub fn add(self: *Archive, name: []const u8, source: union(enum) { file: Io.File, bytes: []const u8 }) !void {
    if (self.entries.items.len == max_entries) return error.BackupTooLarge;
    const offset: u32 = @intCast(self.offset);
    try self.write(&@as([@sizeOf(zip.LocalFileHeader)]u8, @splat(0)));
    try self.write(name);
    var hash = std.hash.Crc32.init();
    const start = self.offset;
    switch (source) {
        .bytes => |bytes| {
            try self.write(bytes);
            hash.update(bytes);
        },
        .file => |file| {
            var buf: [64 * 1024]u8 = undefined;
            const size = try file.length(self.io);
            if (size > max_bytes - self.offset) return error.BackupTooLarge;
            while (self.offset - start < size) {
                const want = @min(buf.len, size - (self.offset - start));
                const n = try file.readPositionalAll(self.io, buf[0..want], self.offset - start);
                if (n != want) return error.BackupFileChanged;
                try self.write(buf[0..n]);
                hash.update(buf[0..n]);
            }
        },
    }
    const size: u32 = @intCast(self.offset - start);
    const entry: Member = .{ .name = try self.a.dupe(u8, name), .offset = offset, .size = size, .crc = hash.final() };
    const header: zip.LocalFileHeader = .{
        .signature = zip.local_file_header_sig,
        .version_needed_to_extract = 20,
        .flags = @bitCast(@as(u16, 0)),
        .compression_method = .store,
        .last_modification_time = 0,
        .last_modification_date = 33,
        .crc32 = entry.crc,
        .compressed_size = size,
        .uncompressed_size = size,
        .filename_len = @intCast(name.len),
        .extra_len = 0,
    };
    try self.file.writePositionalAll(self.io, &headerBytes(zip.LocalFileHeader, header), offset);
    try self.entries.append(self.a, entry);
}

pub fn finish(self: *Archive) !void {
    const start: u32 = @intCast(self.offset);
    for (self.entries.items) |item| {
        try self.write(&headerBytes(zip.CentralDirectoryFileHeader, .{
            .signature = zip.central_file_header_sig,
            .version_made_by = 20,
            .version_needed_to_extract = 20,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 33,
            .crc32 = item.crc,
            .compressed_size = item.size,
            .uncompressed_size = item.size,
            .filename_len = @intCast(item.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = 0,
            .local_file_header_offset = item.offset,
        }));
        try self.write(item.name);
    }
    const count: u16 = @intCast(self.entries.items.len);
    try self.write(&headerBytes(zip.EndRecord, .{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = count,
        .record_count_total = count,
        .central_directory_size = @intCast(self.offset - start),
        .central_directory_offset = start,
        .comment_len = 0,
    }));
}
