//! Source-resolution display filter shared by the player and processed PNG export.
const std = @import("std");
const video = @import("libzaza").video;

pub fn apply(source: *const video.Frame, strength: u8, dest: *video.Frame) *const video.Frame {
    if (strength == 0) return source;
    std.debug.assert(strength <= 2);
    for (source, dest, 0..) |*row, *out, y| {
        const above = &source[y -| 1];
        const below = &source[@min(y + 1, video.height - 1)];
        for (row, out, 0..) |center, *pixel, x| {
            const left = row[x -| 1];
            const right = row[@min(x + 1, video.width - 1)];
            inline for (.{ "red", "green", "blue" }) |channel| {
                const value: i16 = @field(center, channel);
                const detail = 4 * value - @field(left, channel) - @field(right, channel) -
                    @field(above[x], channel) - @field(below[x], channel);
                // Limit overshoot on high-contrast sprite and text outlines.
                const boost = @divTrunc(std.math.clamp(detail, -128, 128) * strength, 8);
                @field(pixel, channel) = @intCast(std.math.clamp(value + boost, 0, 255));
            }
        }
    }
    return dest;
}

test "display sharpness enhances edges independently by channel and replicates borders" {
    const base = video.Rgb{ .red = 80, .green = 160, .blue = 100 };
    const step = video.Rgb{ .red = 160, .green = 80, .blue = 100 };
    var source: video.Frame = @splat(@splat(base));
    // The vertical edge touches both frame borders; the last column stays flat.
    for (&source) |*row| @memset(row[1..], step);
    var dest: video.Frame = undefined;
    try std.testing.expect(apply(&source, 0, &dest) == &source);
    for ([_]u8{ 1, 2 }) |strength| {
        const result = apply(&source, strength, &dest);
        const boost = 10 * strength;
        for ([_]usize{ 0, video.height / 2, video.height - 1 }) |y| {
            try std.testing.expectEqual(video.Rgb{ .red = 80 - boost, .green = 160 + boost, .blue = 100 }, result[y][0]);
            try std.testing.expectEqual(video.Rgb{ .red = 160 + boost, .green = 80 - boost, .blue = 100 }, result[y][1]);
            try std.testing.expectEqual(step, result[y][video.width - 1]);
        }
    }
    try std.testing.expectEqual(base, source[0][0]);
}
