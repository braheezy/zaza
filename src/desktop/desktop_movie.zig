//! One producer submits native frames. The worker owns media packaging and file I/O.
const std = @import("std");
const zaza = @import("libzaza");
const Movie = @This();
const macos = @import("builtin").os.tag == .macos;
const Writer = if (macos) @import("macos_movie.zig") else @import("../media/quicktime.zig");
const clock = 1 << 24;
const cycles = zaza.cycles_per_frame;
const Packet = struct {
    frame: zaza.video.Frame,
    pcm: [4096]u8,
    len: usize,
};

io: std.Io,
allocator: std.mem.Allocator,
destination: []const u8,
files: @import("../library/game_files.zig").Location,
temporary: [:0]const u8,
writer: Writer,
thread: std.Thread = undefined,
mutex: std.Io.Mutex = .init,
ready: std.Io.Condition = .init,
packets: [16]Packet = undefined,
head: u64 = 0,
tail: u64 = 0,
closing: bool = false,
failure: ?anyerror = null,

pub fn start(io: std.Io, allocator: std.mem.Allocator, path: []const u8, files: @import("../library/game_files.zig").Location) !*Movie {
    const self = try allocator.create(Movie);
    errdefer allocator.destroy(self);
    const dest = try allocator.dupe(u8, path);
    errdefer allocator.free(dest);
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const temp = try std.fmt.allocPrintSentinel(allocator, "{s}/.zaza-{x}.mov", .{ std.fs.path.dirname(path) orelse ".", &nonce }, 0);
    errdefer allocator.free(temp);
    errdefer std.Io.Dir.cwd().deleteFile(io, temp) catch {};
    self.* = .{
        .io = io,
        .allocator = allocator,
        .destination = dest,
        .files = files,
        .temporary = temp,
        .writer = if (macos)
            try Writer.open(temp, zaza.video.width, zaza.video.height, zaza.sample_rate, clock / std.math.gcd(clock, cycles))
        else
            try Writer.open(io, allocator, temp),
    };
    errdefer self.writer.deinit();
    self.thread = try std.Thread.spawn(.{}, run, .{self});
    return self;
}

pub fn submit(self: *Movie, frame: *const zaza.video.Frame, pcm: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.failure) |err| return err;
    const packet = &self.packets[self.head % self.packets.len];
    if (self.head - self.tail == self.packets.len or pcm.len > packet.pcm.len) {
        self.failure = error.MovieQueueFull;
        self.closing = true;
        self.ready.signal(self.io);
        return error.MovieQueueFull;
    }
    packet.frame = frame.*;
    @memcpy(packet.pcm[0..pcm.len], pcm);
    packet.len = pcm.len;
    self.head += 1;
    self.ready.signal(self.io);
}

fn run(self: *Movie) void {
    const pool = if (macos) Writer.pool() else {};
    defer if (macos) pool.release();
    self.drain() catch |err| {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.failure = err;
    };
    self.writer.deinit();
    std.Io.Dir.cwd().deleteFile(self.io, self.temporary) catch {};
}

fn drain(self: *Movie) !void {
    var samples: i64 = 0;
    while (true) {
        self.mutex.lockUncancelable(self.io);
        while (self.tail == self.head and !self.closing) self.ready.waitUncancelable(self.io, &self.mutex);
        const index = self.tail;
        const empty = index == self.head;
        self.mutex.unlock(self.io);
        if (empty) break;
        const frame_pool = if (macos) Writer.pool() else {};
        defer if (macos) frame_pool.release();
        const packet = &self.packets[index % self.packets.len];
        if (macos) try self.writer.video(std.mem.asBytes(&packet.frame), .{ .value = @intCast(index * cycles), .scale = clock }, .{ .value = cycles, .scale = clock });
        // A partial startup frame or STOP can advance the display with little or no PCM.
        const expected: i64 = @intCast((index + 1) * cycles / (clock / zaza.sample_rate));
        const available: i64 = @intCast(packet.len / 4);
        const count: usize = @intCast(if (expected - samples > available + 1) expected - samples else available);
        @memset(packet.pcm[packet.len .. count * 4], 0);
        const pcm = packet.pcm[0 .. count * 4];
        if (macos) try self.writer.audio(pcm, samples) else try self.writer.append(&packet.frame, pcm);
        samples += @intCast(count);
        self.mutex.lockUncancelable(self.io);
        self.tail += 1;
        self.mutex.unlock(self.io);
    }
    if (self.tail == 0) return error.MovieHasNoFrames;
    try self.writer.finish();
    try std.Io.Dir.renameAbsolute(self.temporary, self.destination, self.io);
    self.files.rememberCapture(self.io, .movie, self.destination);
    if (!macos) std.log.info("Saved movie to {s}", .{self.destination});
}

pub fn stop(self: *Movie) !void {
    self.mutex.lockUncancelable(self.io);
    self.closing = true;
    self.ready.signal(self.io);
    self.mutex.unlock(self.io);
    self.thread.join();
    const failure = self.failure;
    const allocator = self.allocator;
    allocator.free(self.destination);
    allocator.free(self.temporary);
    allocator.destroy(self);
    if (failure) |err| return err;
}

test "Linux movie captures native frames, pads silent audio and indexes both tracks" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "game.mov" });
    defer a.free(path);
    const location: @import("../library/game_files.zig").Location = .{ .root = root, .image = @splat(1) };
    const empty = try Movie.start(io, a, path, location);
    try std.testing.expectError(error.MovieHasNoFrames, empty.stop());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "game.mov", .{}));

    const movie = try Movie.start(io, a, path, location);
    var frame: zaza.video.Frame = undefined;
    @memset(std.mem.asBytes(&frame), 0x12);
    try movie.submit(&frame, &.{});
    @memset(std.mem.asBytes(&frame), 0x34);
    const pcm = [_]u8{0xab} ** (549 * 4);
    try movie.submit(&frame, &pcm);
    try movie.stop();

    const data = try tmp.dir.readFileAlloc(io, "game.mov", a, .limited(300000));
    defer a.free(data);
    const rgb = @sizeOf(zaza.video.Frame);
    const offsets = [_]usize{ 36, 36 + rgb, 36 + rgb + 548 * 4, 36 + 2 * rgb + 548 * 4 };
    try std.testing.expectEqual(0x12, data[offsets[0]]);
    try std.testing.expectEqual(0, data[offsets[1]]);
    try std.testing.expectEqual(0x34, data[offsets[2]]);
    try std.testing.expectEqualSlices(u8, &pcm, data[offsets[3]..][0..pcm.len]);
    const moov = offsets[3] + pcm.len;
    try std.testing.expectEqualSlices(u8, "moov", data[moov + 4 ..][0..4]);
    var tables = std.mem.splitSequence(u8, data[moov..], "co64");
    _ = tables.next();
    for (0..2) |track| {
        const table = tables.next().?;
        try std.testing.expectEqual(2, std.mem.readInt(u32, table[4..8], .big));
        try std.testing.expectEqual(offsets[track], std.mem.readInt(u64, table[8..16], .big));
        try std.testing.expectEqual(offsets[track + 2], std.mem.readInt(u64, table[16..24], .big));
    }
}
