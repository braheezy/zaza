//! Sample the clean framebuffer at viewport pixel centers, matching framebuffer.wgsl.
const std = @import("std");
const video = @import("libzaza").video;
const Image = @This();
const Color = @Vector(3, f32);

frame: *const video.Frame,
width: u32,
height: u32,
viewport_width: f32,
viewport_height: f32,
bicubic: bool,
profile: u32,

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

fn display(raw: Color, profile: u32) video.Rgb {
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
    const rgb: @Vector(3, u8) = @intFromFloat(@round(c));
    return .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2] };
}

pub fn row(self: Image, y: usize, out: []video.Rgb) void {
    const py = (@as(f32, @floatFromInt(y)) + 0.5) * video.height / self.viewport_height;
    const ay = Axis.init(py, video.height);
    for (out, 0..) |*pixel, x| {
        const px = (@as(f32, @floatFromInt(x)) + 0.5) * video.width / self.viewport_width;
        if (self.bicubic) {
            const ax = Axis.init(px, video.width);
            var sum: Color = @splat(0);
            for (ay.indices, ay.weights) |sy, wy| {
                for (ax.indices, ax.weights) |sx, wx| sum += color(self.frame[sy][sx]) * @as(Color, @splat(wx * wy));
            }
            pixel.* = display(sum, self.profile);
        } else {
            const sy = @min(@as(usize, @intFromFloat(py)), video.height - 1);
            const sx = @min(@as(usize, @intFromFloat(px)), video.width - 1);
            pixel.* = display(color(self.frame[sy][sx]), self.profile);
        }
    }
}
