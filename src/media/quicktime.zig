//! Native RGB and stereo PCM in a QuickTime movie. Stream one video chunk
//! and one audio chunk per emulated frame. Only the chunk index stays in RAM.
const std = @import("std");
const gba = @import("libzaza");
const Movie = @This();
const frame_bytes = @sizeOf(gba.video.Frame);
const clock = 1 << 24;
const divisor = std.math.gcd(clock, gba.cycles_per_frame);
const timescale = clock / divisor;
const duration = gba.cycles_per_frame / divisor;
const Chunk = struct { offset: u64, samples: u32 };
const header = "\x00\x00\x00\x14ftypqt  \x00\x00\x00\x00qt  " ++
    "\x00\x00\x00\x01mdat" ++ "\x00" ** 8;

io: std.Io,
allocator: std.mem.Allocator,
file: std.Io.File,
offset: u64 = header.len,
chunks: std.ArrayList(Chunk) = .empty,
samples: u32 = 0,

pub fn open(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Movie {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    errdefer file.close(io);
    try file.writePositionalAll(io, header, 0);
    return .{ .io = io, .allocator = allocator, .file = file };
}

pub fn deinit(self: *Movie) void {
    self.file.close(self.io);
    self.chunks.deinit(self.allocator);
}

pub fn append(self: *Movie, frame: *const gba.video.Frame, pcm: []const u8) !void {
    std.debug.assert(pcm.len != 0 and pcm.len % 4 == 0);
    const count: u32 = @intCast(pcm.len / 4);
    self.samples = try std.math.add(u32, self.samples, count);
    try self.chunks.append(self.allocator, .{ .offset = self.offset, .samples = count });
    try self.file.writePositionalAll(self.io, std.mem.asBytes(frame), self.offset);
    try self.file.writePositionalAll(self.io, pcm, self.offset + frame_bytes);
    self.offset += frame_bytes + pcm.len;
}

pub fn finish(self: *Movie) !void {
    var index: std.Io.Writer.Allocating = .init(self.allocator);
    defer index.deinit();
    const w = &index.writer;
    const moov = try begin(w, "moov");
    const mvhd = try begin(w, "mvhd");
    const ticks = self.chunks.items.len * duration;
    try mediaTime(w, timescale, ticks);
    try word(w, 1 << 16);
    try half(w, 1 << 8);
    try w.splatByteAll(0, 10);
    try matrix(w);
    try w.splatByteAll(0, 24);
    try word(w, 3);
    end(w, mvhd);
    try self.track(w, .video, ticks);
    try self.track(w, .audio, ticks);
    end(w, moov);
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, self.offset - (header.len - 16), .big);
    try self.file.writePositionalAll(self.io, &size, header.len - 8);
    try self.file.writePositionalAll(self.io, index.written(), self.offset);
    try self.file.sync(self.io);
}

const Track = enum { video, audio };

fn track(self: *Movie, w: *std.Io.Writer, kind: Track, ticks: u64) !void {
    const video = kind == .video;
    const count: u32 = if (video) @intCast(self.chunks.items.len) else self.samples;
    const trak = try begin(w, "trak");
    const tkhd = try begin(w, "tkhd");
    try word(w, 0x01000007); // version 1, enabled for playback and preview
    try w.splatByteAll(0, 16);
    try word(w, if (video) 1 else 2);
    try word(w, 0);
    try w.writeInt(u64, ticks, .big);
    try w.splatByteAll(0, 12);
    try half(w, if (video) 0 else 256);
    try half(w, 0);
    try matrix(w);
    try word(w, if (video) gba.video.width << 16 else 0);
    try word(w, if (video) gba.video.height << 16 else 0);
    end(w, tkhd);

    const mdia = try begin(w, "mdia");
    const mdhd = try begin(w, "mdhd");
    try mediaTime(w, if (video) timescale else gba.sample_rate, if (video) ticks else count);
    try word(w, 0);
    end(w, mdhd);
    try handler(w, "mhlr", if (video) "vide" else "soun");
    const minf = try begin(w, "minf");
    const media_header = try begin(w, if (video) "vmhd" else "smhd");
    try word(w, @intFromBool(video));
    try w.splatByteAll(0, if (video) 8 else 4);
    end(w, media_header);
    try handler(w, "dhlr", "alis");
    const dinf = try begin(w, "dinf");
    const dref = try table(w, "dref", 1);
    const alias = try begin(w, "alis");
    try word(w, 1); // media in this file
    end(w, alias);
    end(w, dref);
    end(w, dinf);

    const stbl = try begin(w, "stbl");
    try description(w, video);
    const stts = try table(w, "stts", 1);
    try word(w, count);
    try word(w, if (video) duration else 1);
    end(w, stts);

    // The number of PCM samples per frame varies with the audio clock.
    const stsc = try table(w, "stsc", 0);
    var runs: u32 = 0;
    var previous: u32 = 0;
    for (self.chunks.items, 1..) |chunk, i| {
        const samples = if (video) 1 else chunk.samples;
        if (previous == samples) continue;
        try word(w, @intCast(i));
        try word(w, samples);
        try word(w, 1);
        previous = samples;
        runs += 1;
    }
    std.mem.writeInt(u32, w.buffer[stsc + 12 ..][0..4], runs, .big);
    end(w, stsc);
    const stsz = try begin(w, "stsz");
    try word(w, 0);
    try word(w, if (video) frame_bytes else 4);
    try word(w, count);
    end(w, stsz);
    const co64 = try table(w, "co64", @intCast(self.chunks.items.len));
    for (self.chunks.items) |chunk| try w.writeInt(u64, if (video) chunk.offset else chunk.offset + frame_bytes, .big);
    end(w, co64);
    end(w, stbl);
    end(w, minf);
    end(w, mdia);
    end(w, trak);
}

fn description(w: *std.Io.Writer, video: bool) !void {
    const stsd = try table(w, "stsd", 1);
    const entry = try begin(w, if (video) "raw " else "sowt");
    try w.splatByteAll(0, 6);
    try half(w, 1);
    if (video) {
        try w.splatByteAll(0, 16);
        try half(w, gba.video.width);
        try half(w, gba.video.height);
        try word(w, 72 << 16);
        try word(w, 72 << 16);
        try word(w, 0);
        try half(w, 1);
        try w.splatByteAll(0, 32);
        try half(w, 24);
        try half(w, 0xffff);
    } else {
        try w.splatByteAll(0, 8);
        try half(w, 2);
        try half(w, 16);
        try word(w, 0);
        try word(w, gba.sample_rate << 16);
    }
    end(w, entry);
    end(w, stsd);
}

fn handler(w: *std.Io.Writer, class: *const [4]u8, subtype: *const [4]u8) !void {
    const hdlr = try begin(w, "hdlr");
    try word(w, 0);
    try w.writeAll(class);
    try w.writeAll(subtype);
    try w.splatByteAll(0, 13);
    end(w, hdlr);
}

fn matrix(w: *std.Io.Writer) !void {
    for ([_]u32{ 1 << 16, 0, 0, 0, 1 << 16, 0, 0, 0, 1 << 30 }) |v| try word(w, v);
}

fn mediaTime(w: *std.Io.Writer, scale: u32, ticks: u64) !void {
    try word(w, 1 << 24); // version 1 uses 64-bit times
    try w.splatByteAll(0, 16);
    try word(w, scale);
    try w.writeInt(u64, ticks, .big);
}

fn table(w: *std.Io.Writer, tag: *const [4]u8, count: u32) !usize {
    const start = try begin(w, tag);
    try word(w, 0);
    try word(w, count);
    return start;
}

fn begin(w: *std.Io.Writer, tag: *const [4]u8) !usize {
    const start = w.end;
    try word(w, 0);
    try w.writeAll(tag);
    return start;
}

fn end(w: *std.Io.Writer, start: usize) void {
    std.mem.writeInt(u32, w.buffer[start..][0..4], @intCast(w.end - start), .big);
}

fn word(w: *std.Io.Writer, value: u32) !void {
    try w.writeInt(u32, value, .big);
}

fn half(w: *std.Io.Writer, value: u16) !void {
    try w.writeInt(u16, value, .big);
}
