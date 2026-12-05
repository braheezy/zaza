//! z7z reads the header by range. Keep one decoded solid folder for adjacent
//! members, and skip all unrelated folders when opening a game from the shelf.
const std = @import("std");
const z7z = @import("z7z");
const Seven = @This();
const Member = @import("library_archive.zig").Archive.Member;
const pages = std.heap.page_allocator;
const Budget = std.heap.DebugAllocator(.{ .enable_memory_limit = true, .safety = false, .thread_safe = false, .stack_trace_frames = 0 });
const Range = z7z.range_source.RangeSource;
const Slice = struct { folder: ?usize = null, start: usize = 0, len: usize = 0, crc: ?u32 = null };
const Block = struct { offset: u64, size: u64, first: usize, streams: usize };

io: std.Io,
file: std.Io.File,
budget: Budget,
arena: std.heap.ArenaAllocator,
meta: z7z.metadata.ArchiveMetadata,
members: []Slice,
blocks: []Block,
pos: usize = 0,
cached: ?usize = null,
decoded: []u8 = &.{},

pub fn open(io: std.Io, path: []const u8) !*Seven {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    errdefer file.close(io);
    const self = try pages.create(Seven);
    errdefer pages.destroy(self);
    self.* = .{ .io = io, .file = file, .budget = .init, .arena = undefined, .meta = undefined, .members = undefined, .blocks = undefined };
    self.budget.requested_memory_limit = 32 * 1024 * 1024;
    errdefer _ = self.budget.deinit();
    self.arena = std.heap.ArenaAllocator.init(self.budget.allocator());
    errdefer self.arena.deinit();
    const a = self.arena.allocator();
    const source: Range = .{ .ptr = self, .len = try file.length(io), .readFn = readAt };
    var signature: [32]u8 = undefined;
    try source.readExact(0, &signature);
    const hdr = try z7z.header.parse(&signature);
    const offset = try std.math.add(u64, 32, hdr.next_header_offset);
    const header = try source.readRange(offset, hdr.next_header_size, a);
    if (std.hash.Crc32.hash(header.bytes) != hdr.next_header_crc) return error.ChecksumError;
    self.meta = try z7z.metadata.parseNextHeaderFromSource(header.bytes, source, null, a);
    if (self.meta.files.len > 16384) return error.TooManyArchiveEntries;
    self.members = try a.alloc(Slice, self.meta.files.len);
    @memset(self.members, .{});
    self.blocks = try a.alloc(Block, self.meta.folders.len);
    try self.index(offset);
    self.budget.requested_memory_limit = 256 * 1024 * 1024;
    return self;
}

fn readAt(ctx: *anyopaque, offset: u64, dest: []u8) z7z.range_source.RangeReadError!usize {
    const self: *Seven = @ptrCast(@alignCast(ctx));
    return self.file.readPositional(self.io, &.{dest}, offset) catch error.ReadFailed;
}

fn index(self: *Seven, header_start: u64) !void {
    const pi = self.meta.pack_info;
    var offset = try std.math.add(u64, 32, if (pi) |p| p.pack_pos else 0);
    var stream: usize = 0;
    var sub: usize = 0;
    var file: usize = 0;
    var digest: usize = 0;
    for (self.meta.folders, self.blocks, 0..) |folder, *block, i| {
        const pack = pi orelse return error.InvalidArchive;
        const count = @max(1, folder.packed_indices.len);
        if (count > pack.pack_sizes.len - stream) return error.InvalidArchive;
        block.* = .{ .offset = offset, .size = 0, .first = stream, .streams = count };
        for (pack.pack_sizes[stream..][0..count]) |n| offset = try std.math.add(u64, offset, n);
        if (offset > header_start) return error.InvalidArchive;
        block.size = offset - block.offset;
        stream += count;
        const length = folder.getFinalUnpackSize();
        const ss = self.meta.sub_streams;
        if (ss) |info| if (i >= info.num_unpack_per_folder.len) return error.InvalidArchive;
        const parts = if (ss) |info| info.num_unpack_per_folder[i] else 1;
        if (parts > self.members.len) return error.InvalidArchive;
        var start: usize = 0;
        for (0..@intCast(parts)) |_| {
            while (file < self.members.len and self.meta.files[file].is_empty_stream) file += 1;
            if (file == self.members.len) return error.InvalidArchive;
            const n = if (ss) |info| blk: {
                if (sub >= info.unpack_sizes.len) return error.InvalidArchive;
                break :blk info.unpack_sizes[sub];
            } else length;
            if (n > length - start) return error.InvalidArchive;
            const item = &self.members[file];
            item.* = .{ .folder = i, .start = start, .len = std.math.cast(usize, n) orelse return error.StreamTooLong };
            if (parts == 1 and folder.unpack_crc != null) {
                item.crc = folder.unpack_crc;
            } else if (ss) |info| {
                if (digest < info.digests.len) item.crc = info.digests[digest];
                digest += 1;
            }
            start = try std.math.add(usize, start, item.len);
            file += 1;
            sub += 1;
        }
        if (start != length) return error.InvalidArchive;
    }
    for (self.meta.files[file..]) |item| if (!item.is_empty_stream) return error.InvalidArchive;
}

pub fn close(self: *Seven) void {
    self.file.close(self.io);
    self.budget.allocator().free(self.decoded);
    self.arena.deinit();
    _ = self.budget.deinit();
    pages.destroy(self);
}

pub fn next(self: *Seven) !?Member {
    while (self.pos < self.members.len) {
        const i = self.pos;
        self.pos += 1;
        const info = self.meta.files[i];
        const name = info.name orelse continue;
        const attr = info.win_attrib orelse 0;
        const kind = attr >> 28;
        if (info.is_anti or (info.is_empty_stream and !info.is_empty_file) or attr & 0x410 != 0 or (attr & 0x8000 != 0 and kind != 0 and kind != 8)) continue;
        return .{ .name = name, .size = self.members[i].len };
    }
    return null;
}

pub fn readInto(self: *Seven, bytes: []u8, cancel: ?*std.atomic.Value(bool)) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    const item = self.members[self.pos - 1];
    if (item.len != bytes.len) return error.InvalidArchive;
    const i = item.folder orelse return;
    if (self.cached != i) {
        const a = self.budget.allocator();
        a.free(self.decoded);
        self.decoded = &.{};
        self.cached = null;
        const block = self.blocks[i];
        const blob = try a.alloc(u8, std.math.cast(usize, block.size) orelse return error.StreamTooLong);
        defer a.free(blob);
        if (try self.file.readPositionalAll(self.io, blob, block.offset) != blob.len) return error.InvalidArchive;
        const pack = self.meta.pack_info.?;
        try pack.checkCrcs(block.first, block.streams, blob);
        const folder = self.meta.folders[i];
        const data = try z7z.codec.decompressFolder(folder, blob, pack.pack_sizes[block.first..][0..block.streams], folder.getFinalUnpackSize(), null, a);
        errdefer a.free(data);
        if (data.len != folder.getFinalUnpackSize()) return error.InvalidArchive;
        if (folder.unpack_crc) |crc| if (std.hash.Crc32.hash(data) != crc) return error.ChecksumError;
        self.decoded = data;
        self.cached = i;
    }
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    const data = self.decoded[item.start..][0..bytes.len];
    if (item.crc) |crc| if (std.hash.Crc32.hash(data) != crc) return error.ChecksumError;
    @memcpy(bytes, data);
}
