//! Reflective LCD afterimage. Time constants, spatial scales and panel color
//! are estimates, pending measurements of an AGB-001.
const std = @import("std");
const video = @import("libzaza").video;
const Shutdown = @This();

pub const duration_ns = 2800 * std.time.ns_per_ms;
const rest: video.Rgb = .{ .red = 143, .green = 151, .blue = 130 };

start_ns: i96,
source: video.Frame,
rows: [video.height]Row,

// A row can retain an offset relative to the common electrode even after
// the picture loses contrast. Approximate its extent along the gate line
// with a tapered segment. No charge or RGB samples move between pixels.
const Row = struct {
    center: f32,
    radius: f32,
    bias: f32,
    lifetime: f32,
};

pub fn start(self: *Shutdown, frame: *const video.Frame, now: i96) void {
    self.start_ns = now;
    self.source = frame.*;
    var prng = std.Random.DefaultPrng.init(@truncate(@as(u96, @bitCast(now))));
    const random = prng.random();
    // Approximate opposite drive polarity on successive lines. Vary the
    // strengths and lengths at switch-off, keeping each line stable in time.
    const phase = random.int(u1);
    for (&self.rows, 0..) |*row, y| {
        const polarity: f32 = if (y % 2 == phase) 1 else -1;
        const strength = random.float(f32);
        row.* = .{
            .center = random.float(f32) * video.width,
            .radius = 32 + random.float(f32) * 200,
            .bias = polarity * (5 + 67 * strength * strength * strength),
            .lifetime = 1.2 + random.float(f32) * 1.5,
        };
    }
}

fn smooth(value: f32) f32 {
    const x = std.math.clamp(value, 0, 1);
    return x * x * (3 - 2 * x);
}

pub fn draw(self: *const Shutdown, out: *video.Frame, now: i96) void {
    const t = @as(f32, @floatFromInt(@max(0, now - self.start_ns))) / std.time.ns_per_s;
    // Approximate the optical threshold of the discharging cells. The
    // residual image loses saturation faster than it loses detail.
    const contrast = smooth((@exp(-t / 1.65) - 0.23) / 0.77);
    const saturation = @exp(-t / 0.38);
    const onset = 1 - @exp(-t / 0.11);
    for (out, &self.source, &self.rows) |*row, *src, line| {
        const offset = line.bias * onset * smooth((line.lifetime - t) / 1.3);
        for (row, src, 0..) |*pixel, original, x| {
            const distance = @abs(@as(f32, @floatFromInt(x)) - line.center);
            const streak = offset * smooth((line.radius - distance) / (line.radius * 0.65));
            const luma = @as(f32, @floatFromInt(54 * @as(u16, original.red) +
                183 * @as(u16, original.green) + 19 * @as(u16, original.blue))) / 256;
            inline for (.{ "red", "green", "blue" }) |channel| {
                const color = std.math.lerp(luma, @as(f32, @floatFromInt(@field(original, channel))), saturation);
                const base: f32 = @floatFromInt(@field(rest, channel));
                const value = std.math.lerp(base, color, contrast) + streak;
                @field(pixel, channel) = @intFromFloat(@round(std.math.clamp(value, 0, 255)));
            }
        }
    }
}

test "LCD power-off keeps fine detail at one second and leaves bright and dark row streaks" {
    var lcd: Shutdown = undefined;
    var frame: video.Frame = @splat(@splat(rest));
    frame[0][0] = .{ .red = 255, .green = 255, .blue = 255 };
    frame[0][1] = .{ .red = 0, .green = 0, .blue = 0 };
    lcd.start(&frame, 1234);
    lcd.draw(&frame, 1234 + std.time.ns_per_s);
    try std.testing.expect(frame[0][0].red -| frame[0][1].red > 80);
    lcd.draw(&frame, 1234 + 1800 * std.time.ns_per_ms);
    var bright = false;
    var dark = false;
    for (frame[1..]) |row| {
        // A visible offset must span neighboring cells on the same row.
        for (row[0 .. video.width - 8], row[8..]) |a, b| {
            bright = bright or @min(a.red, b.red) > rest.red + 10;
            dark = dark or @max(a.red, b.red) < rest.red - 10;
        }
    }
    try std.testing.expect(bright and dark);
}

test "LCD power-off preserves the frame, varies spatially and settles independently of frame rate" {
    var lcd: Shutdown = undefined;
    var frame: video.Frame = @splat(@splat(.{ .red = 0, .green = 0, .blue = 0 }));
    frame[0][0] = .{ .red = 255, .green = 48, .blue = 192 };
    lcd.start(&frame, 0);
    lcd.draw(&frame, 0);
    try std.testing.expectEqualDeep(lcd.source, frame);
    lcd.draw(&frame, 400 * std.time.ns_per_ms);
    const partial = frame;
    var min: u8 = 255;
    var max: u8 = 0;
    for (frame[1..]) |row| for (row) |p| {
        min = @min(min, p.red);
        max = @max(max, p.red);
    };
    try std.testing.expect(max - min > 40);
    lcd.draw(&frame, duration_ns);
    for (&frame) |*row| for (row) |p| try std.testing.expectEqual(rest, p);
    lcd.draw(&frame, 400 * std.time.ns_per_ms);
    try std.testing.expectEqualDeep(partial, frame);
    lcd.start(&lcd.source, 1);
    lcd.draw(&frame, 400 * std.time.ns_per_ms + 1);
    try std.testing.expect(!std.meta.eql(partial, frame));
}
