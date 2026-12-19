//! Convert gravity in controller coordinates into cartridge tilt relative to a resting pose.
const std = @import("std");
const Axes = @import("libzaza").Tilt.Axes;
const Vec = @Vector(3, f64);
const Basis = struct { right: Vec, toward: Vec };

neutral: ?Basis = null,
filtered: ?Vec = null,

fn dot(a: Vec, b: Vec) f64 {
    return @reduce(.Add, a * b);
}

fn unit(v: Vec) ?Vec {
    const length = @sqrt(dot(v, v));
    if (!std.math.isFinite(length) or length < 0.001) return null;
    return v / @as(Vec, @splat(length));
}

fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// Convert counterclockwise roll in radians per second to cartridge input.
pub fn turnRate(rate: f64) i8 {
    if (!std.math.isFinite(rate) or @abs(rate) < 0.05) return 0;
    return @intFromFloat(@round(std.math.clamp(-rate * 6.25, -100, 100)));
}

fn axis(value: f64) i8 {
    // Suppress small hand tremors and reach full travel at about 35 degrees.
    const magnitude = std.math.clamp((@abs(value) - 0.035) / 0.54, 0, 1);
    const percent: i8 = @intFromFloat(@round(magnitude * 100));
    return if (value < 0) -percent else percent;
}

pub fn sample(self: *@This(), acceleration: Vec, raw: bool) Axes {
    if (unit(acceleration) == null) return .{};
    var gravity = acceleration;
    if (raw) {
        // Raw acceleration also includes hand movement. Low-pass it before normalization.
        if (self.filtered) |last| gravity = last + (acceleration - last) * @as(Vec, @splat(0.15));
        self.filtered = gravity;
    }
    const down = unit(gravity) orelse return .{};
    if (self.neutral == null) {
        const x: Vec = .{ 1, 0, 0 };
        const toward: Vec = .{ 0, -1, 0 };
        const right = unit(x - down * @as(Vec, @splat(down[0]))) orelse unit(cross(toward, down)).?;
        self.neutral = .{ .right = right, .toward = cross(down, right) };
    }
    const basis = self.neutral.?;
    return .{ .x = axis(dot(down, basis.right)), .y = axis(dot(down, basis.toward)) };
}

test "controller motion calibrates a pitched grip and maps gravity to Tilt Garden axes" {
    var motion: @This() = .{};
    try std.testing.expectEqual(Axes{}, motion.sample(.{ 0, 0, 0 }, false));
    try std.testing.expect(motion.neutral == null);
    const rest: Vec = .{ 0, -0.6, -0.8 };
    try std.testing.expectEqual(Axes{}, motion.sample(rest, false));
    const right = motion.sample(.{ 0.65, -0.48, -0.64 }, false);
    try std.testing.expectEqual(Axes{ .x = 100 }, right);
    const toward = motion.sample(.{ 0, -0.96, -0.28 }, false);
    try std.testing.expectEqual(Axes{ .y = 100 }, toward);
    try std.testing.expectEqual(Axes{}, motion.sample(.{ 0.01, -0.6, -0.8 }, false));
    motion = .{};
    try std.testing.expectEqual(Axes{}, motion.sample(.{ 1, 0, 0 }, true));
    try std.testing.expectEqual(Axes{}, motion.sample(.{ std.math.nan(f64), 0, 0 }, true));
    motion = .{};
    _ = motion.sample(rest, true);
    const filtered = motion.sample(.{ 0.65, -0.48, -0.64 }, true);
    try std.testing.expect(filtered.x > 0 and filtered.x < right.x);
}
