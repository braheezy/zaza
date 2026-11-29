//! Encode RGB scanlines as an 8-bit RGB PNG.
const std = @import("std");
const video = @import("libzaza").video;
const flate = std.compress.flate;
const Writer = std.Io.Writer;

pub fn write(writer: *Writer, allocator: std.mem.Allocator, frame: *const video.Frame) !void {
    try writeRows(writer, allocator, Native{ .frame = frame });
}

const Native = struct {
    frame: *const video.Frame,
    width: u32 = video.width,
    height: u32 = video.height,

    pub fn row(self: Native, y: usize, out: []video.Rgb) void {
        @memcpy(out, &self.frame[y]);
    }
};

pub fn writeRows(writer: *Writer, allocator: std.mem.Allocator, image: anytype) !void {
    var compressed = try Writer.Allocating.initCapacity(allocator, 4096);
    defer compressed.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var compressor = try flate.Compress.init(&compressed.writer, &window, .zlib, .fastest);
    const pixels = try allocator.alloc(video.Rgb, image.width);
    defer allocator.free(pixels);
    for (0..image.height) |y| {
        image.row(y, pixels);
        try compressor.writer.writeByte(0); // PNG None filter.
        try compressor.writer.writeAll(std.mem.sliceAsBytes(pixels));
    }
    try compressor.finish();

    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], image.width, .big);
    std.mem.writeInt(u32, header[4..8], image.height, .big);
    header[8] = 8; // Bits per channel.
    header[9] = 2; // RGB without alpha.
    try writer.writeAll("\x89PNG\r\n\x1a\n");
    try writeChunk(writer, "IHDR", &header);
    try writeChunk(writer, "IDAT", compressed.written());
    try writeChunk(writer, "IEND", &.{});
}

fn writeChunk(writer: *Writer, tag: *const [4]u8, data: []const u8) Writer.Error!void {
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(tag);
    try writer.writeAll(data);
    try writer.writeInt(u32, crc.final(), .big);
}
