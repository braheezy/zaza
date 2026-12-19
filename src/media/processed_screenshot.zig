//! Sample the clean framebuffer at viewport pixel centers, matching framebuffer.wgsl.
const std = @import("std");
const video = @import("libzaza").video;
const Mmpx = @import("mmpx.zig");
const Image = @This();

pub const Filter = enum(u8) {
    nearest,
    bicubic,
    mmpx,

    pub fn atViewport(self: Filter, width: f32, height: f32) Filter {
        if (self == .mmpx and (width < 2 * video.width or height < 2 * video.height)) return .nearest;
        return self;
    }
};
pub const Sampling = union(Filter) { nearest, bicubic, mmpx: *const Mmpx.Frame };

const Color = @Vector(3, f32);

frame: *const video.Frame,
affine: ?*const Mmpx.Frame = null,
width: u32,
height: u32,
viewport_width: f32,
viewport_height: f32,
sampling: Sampling,
profile: u32,
pixel_grid: u32,

pub const Options = struct {
    width: f32,
    height: f32,
    filter: Filter,
    profile: u32,
    pixel_grid: u32,
    sharpness: u8,
};

pub fn write(allocator: std.mem.Allocator, io: std.Io, path: []const u8, frame: *const video.Frame, affine: ?*const video.AffineFrame, options: Options) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    try writePng(allocator, &writer.interface, frame, affine, options);
    try writer.interface.flush();
    try file.replace(io);
}

pub fn writePng(allocator: std.mem.Allocator, writer: *std.Io.Writer, frame: *const video.Frame, affine: ?*const video.AffineFrame, options: Options) !void {
    const filter = options.filter;
    var sharpened: video.Frame = undefined;
    const source = @import("sharpness.zig").apply(frame, options.sharpness, &sharpened);
    const enlarged = if (filter == .mmpx or affine != null) try allocator.create(Mmpx.Frame) else null;
    defer if (enlarged) |pixels| allocator.destroy(pixels);
    const image: Image = .{
        .frame = source,
        .affine = if (affine != null) enlarged else null,
        .width = @intFromFloat(@round(options.width)),
        .height = @intFromFloat(@round(options.height)),
        .viewport_width = options.width,
        .viewport_height = options.height,
        .pixel_grid = options.pixel_grid,
        .profile = options.profile,
        .sampling = switch (filter) {
            .nearest => .nearest,
            .bicubic => .bicubic,
            .mmpx => .{ .mmpx = enlarged.? },
        },
    };
    if (image.width == 0 or image.height == 0) return error.EmptyViewport;
    if (affine) |samples| {
        for (enlarged.?, 0..) |*line, y| {
            for (line, 0..) |*pixel, x| pixel.* = samples.pixel(x, y, frame[y / 2][x / 2], source[y / 2][x / 2]);
        }
    } else if (enlarged) |pixels| Mmpx.magnify(source, pixels);
    try @import("png.zig").writeRows(writer, allocator, image);
}

const Axis = struct {
    indices: [4]usize,
    weights: [4]f32,

    fn init(pixel: f32, limit: usize) Axis {
        const center = pixel - 0.5;
        const base = @floor(center);
        const t = center - base;
        const t2 = t * t;
        const t3 = t2 * t;
        var result: Axis = .{ .indices = undefined, .weights = .{
            (-t + 2 * t2 - t3) / 2,    (2 - 5 * t2 + 3 * t3) / 2,
            (t + 4 * t2 - 3 * t3) / 2, (-t2 + t3) / 2,
        } };
        for (&result.indices, 0..) |*index, i| {
            index.* = @intFromFloat(std.math.clamp(base + @as(f32, @floatFromInt(i)) - 1, 0, @as(f32, @floatFromInt(limit - 1))));
        }
        return result;
    }
};

fn color(pixel: video.Rgb) Color {
    return .{ @floatFromInt(pixel.red), @floatFromInt(pixel.green), @floatFromInt(pixel.blue) };
}

fn display(raw: Color, profile: u32, brightness: f32) video.Rgb {
    var c = @min(@max(raw, @as(Color, @splat(0))), @as(Color, @splat(255)));
    if (profile != 0) {
        const gba = profile == 1;
        inline for (0..3) |i| c[i] = std.math.pow(f32, c[i] / 255, if (gba) 1.35 else 1.10);
        const mixed: Color = if (gba) .{
            @reduce(.Add, c * Color{ 0.78, 0.16, 0.06 }),
            @reduce(.Add, c * Color{ 0.09, 0.83, 0.08 }),
            @reduce(.Add, c * Color{ 0.10, 0.19, 0.71 }),
        } else .{
            @reduce(.Add, c * Color{ 0.94, 0.04, 0.02 }),
            @reduce(.Add, c * Color{ 0.03, 0.93, 0.04 }),
            @reduce(.Add, c * Color{ 0.02, 0.06, 0.92 }),
        };
        c = (if (gba) Color{ 0.085, 0.09, 0.075 } + mixed * Color{ 0.80, 0.79, 0.73 } else @as(Color, @splat(0.015)) + mixed * Color{ 0.965, 0.97, 0.985 }) * @as(Color, @splat(255));
    }
    const rgb: @Vector(3, u8) = @intFromFloat(@round(c * @as(Color, @splat(brightness))));
    return .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2] };
}

// Only whole LCD cells repeat with the same coverage across the display.
pub fn gridStrength(width: f32, height: f32, requested: u32) u32 {
    const scale = @floor(width / video.width);
    if (scale < 2 or width != scale * video.width or height != scale * video.height) return 0;
    return requested;
}

// Keep the fractional coverage calculation in sync with framebuffer.wgsl.
fn gapIntegral(p: f32) f32 {
    const whole = @floor(p);
    return whole * 0.2 + @max(p - whole - 0.8, 0);
}

fn gapCoverage(pixel: f32, footprint: f32) f32 {
    const cell = pixel - @floor(pixel);
    const half = footprint * 0.5;
    return std.math.clamp((gapIntegral(cell + half) - gapIntegral(cell - half)) / footprint, 0, 1);
}

pub fn row(self: Image, y: usize, out: []video.Rgb) void {
    const py = (@as(f32, @floatFromInt(y)) + 0.5) * video.height / self.viewport_height;
    const dx = video.width / self.viewport_width;
    const dy = video.height / self.viewport_height;
    const strength = gridStrength(self.viewport_width, self.viewport_height, self.pixel_grid);
    const opacity = 0.35 * @as(f32, @floatFromInt(strength));
    const gap_y = if (opacity > 0) gapCoverage(py, dy) else 0;
    const scale: f32 = if (self.affine != null) 2 else 1;
    const ay = Axis.init(py * scale, if (self.affine != null) video.height * 2 else video.height);
    for (out, 0..) |*pixel, x| {
        const px = (@as(f32, @floatFromInt(x)) + 0.5) * video.width / self.viewport_width;
        const brightness = if (opacity > 0) blk: {
            const gap_x = gapCoverage(px, dx);
            break :blk 1 - opacity * (gap_x + gap_y - gap_x * gap_y);
        } else 1;
        if (self.sampling == .bicubic) {
            const ax = Axis.init(px * scale, if (self.affine != null) video.width * 2 else video.width);
            var sum: Color = @splat(0);
            for (ay.indices, ay.weights) |sy, wy| {
                for (ax.indices, ax.weights) |sx, wx| sum += color(if (self.affine) |hi| hi[sy][sx] else self.frame[sy][sx]) * @as(Color, @splat(wx * wy));
            }
            pixel.* = display(sum, self.profile, brightness);
        } else if (self.affine != null or self.sampling == .mmpx) {
            const sy = @min(@as(usize, @intFromFloat(py * 2)), 2 * video.height - 1);
            const sx = @min(@as(usize, @intFromFloat(px * 2)), 2 * video.width - 1);
            pixel.* = display(color((self.affine orelse self.sampling.mmpx)[sy][sx]), self.profile, brightness);
        } else {
            const sy = @min(@as(usize, @intFromFloat(py)), video.height - 1);
            const sx = @min(@as(usize, @intFromFloat(px)), video.width - 1);
            pixel.* = display(color(self.frame[sy][sx]), self.profile, brightness);
        }
    }
}

test "LCD pixel grid covers aligned cell edges and skips fractional viewports" {
    const white: video.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    const frame: video.Frame = @splat(@splat(white));
    var image: Image = .{
        .frame = &frame,
        .width = video.width * 5,
        .height = video.height * 5,
        .viewport_width = video.width * 5,
        .viewport_height = video.height * 5,
        .sampling = .nearest,
        .profile = 0,
        .pixel_grid = 0,
    };
    var pixels: [10]video.Rgb = undefined;
    for ([_]u8{ 255, 166, 77 }, 0..) |edge, strength| {
        image.pixel_grid = @intCast(strength);
        image.row(0, &pixels);
        try std.testing.expectEqual(white, pixels[0]);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(edge)), @as(f32, @floatFromInt(pixels[4].red)), 1);
        try std.testing.expectEqual(pixels[4], pixels[9]);
        image.row(4, &pixels);
        try std.testing.expectEqual(pixels[0], pixels[4]); // The crossing has one layer of grid.
    }
    image.pixel_grid = 2;
    for ([_]bool{ false, true }) |bicubic| {
        image.sampling = if (bicubic) .bicubic else .nearest;
        for ([_]f32{ 0.75, 1, 1.5, 2.5, 3.125, 4.99, 5.01 }) |scale| {
            image.viewport_width = @as(f32, video.width) * scale;
            image.viewport_height = @as(f32, video.height) * scale;
            for (0..10) |y| {
                image.row(y, &pixels);
                for (pixels) |pixel| try std.testing.expectEqual(white, pixel);
            }
        }
    }
    try std.testing.expectEqual(0, gridStrength(480, 319.5, 2));
    try std.testing.expectEqual(1, gridStrength(480, 320, 1));
    try std.testing.expectEqual(2, gridStrength(720, 480, 2));
}

test "MMPX processed screenshot matches the authors' reference pixel for pixel" {
    // Reference digest from runMMPX2X in the JCGT supplement's js-demo.html.
    // Include dense binary patterns, equal-luma colors, and all four clamped borders.
    const palette = [_]video.Rgb{
        .{ .red = 240, .green = 40, .blue = 32 },
        .{ .red = 32, .green = 240, .blue = 40 },
        .{ .red = 10, .green = 12, .blue = 18 },
        .{ .red = 255, .green = 255, .blue = 255 },
    };
    var seed: u32 = 13;
    var source: video.Frame = undefined;
    for (&source) |*line| {
        for (line, 0..) |*pixel, x| {
            seed = seed *% 1664525 +% 1013904223;
            const mask: u32 = if (x < video.width / 2) 1 else 3;
            pixel.* = palette[(seed >> 30) & mask];
        }
    }
    const enlarged = try std.testing.allocator.create(Mmpx.Frame);
    defer std.testing.allocator.destroy(enlarged);
    Mmpx.magnify(&source, enlarged);
    var image: Image = .{
        .frame = &source,
        .width = 480,
        .height = 320,
        .viewport_width = 480,
        .viewport_height = 320,
        .profile = 0,
        .pixel_grid = 0,
        .sampling = .{ .mmpx = enlarged },
    };
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var pixels: [480]video.Rgb = undefined;
    for (0..image.height) |y| {
        image.row(y, &pixels);
        hash.update(std.mem.asBytes(&pixels));
    }
    try std.testing.expectEqualStrings("64ee6404741d27380345f395597a2aa511a56f480aeaa8edce41860fd354888b", &std.fmt.bytesToHex(hash.finalResult(), .lower));

    const filter: Filter = .mmpx;
    try std.testing.expectEqual(Filter.nearest, filter.atViewport(479, 319));
    try std.testing.expectEqual(Filter.mmpx, filter.atViewport(480, 320));
    image.viewport_width = 600;
    image.viewport_height = 400;
    image.pixel_grid = 2;
    image.row(31, &pixels);
    for (pixels, 0..) |pixel, x| {
        try std.testing.expectEqual(enlarged[25][((2 * x + 1) * 480) / 1200], pixel);
    }
}

test "2x affine processed screenshot preserves independent half-pixel samples" {
    const black: video.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    const gold: video.Rgb = .{ .red = 255, .green = 180, .blue = 20 };
    const native: video.Frame = @splat(@splat(black));
    const enlarged = try std.testing.allocator.create(Mmpx.Frame);
    defer std.testing.allocator.destroy(enlarged);
    @memset(std.mem.asBytes(enlarged), 0);
    enlarged[0][1] = gold;
    for ([_]Sampling{ .nearest, .bicubic }) |sampling| {
        const image: Image = .{
            .frame = &native,
            .affine = enlarged,
            .width = 480,
            .height = 320,
            .viewport_width = 480,
            .viewport_height = 320,
            .sampling = sampling,
            .profile = 0,
            .pixel_grid = 0,
        };
        var pixels: [2]video.Rgb = undefined;
        image.row(0, &pixels);
        try std.testing.expectEqual(black, pixels[0]);
        try std.testing.expectEqual(gold, pixels[1]);
    }
}
