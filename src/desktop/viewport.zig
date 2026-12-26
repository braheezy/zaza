const video = @import("libzaza").video;
const Viewport = @This();
x: f32,
y: f32,
width: f32,
height: f32,

pub fn fit(window_w: u32, window_h: u32, fractional: bool) Viewport {
    const w: f32 = @floatFromInt(window_w);
    const h: f32 = @floatFromInt(window_h);
    const maximum = @min(w / video.width, h / video.height);
    // Sub-native windows still need a visible picture on a lower-density screen.
    const scale = if (fractional or maximum < 1) maximum else @floor(maximum);
    const width = @min(w, scale * video.width);
    const height = @min(h, scale * video.height);
    return .{ .x = @floor((w - width) / 2), .y = @floor((h - height) / 2), .width = width, .height = height };
}

/// Fraction of the source image visible when it covers the entire window.
pub const Crop = struct {
    x: f32,
    y: f32,

    pub fn cover(width: f32, height: f32, aspect: f32) Crop {
        const ratio = (width / height) / aspect;
        return .{ .x = @min(1, ratio), .y = @min(1, 1 / ratio) };
    }

    // Instance values 0–31 are game effects. Higher values encode a centered
    // crop on X (32) or Y (33), with 16 bits of fractional image coverage.
    pub fn instance(self: Crop) u32 {
        const coverage: u32 = @intFromFloat(@round(65535 * @min(self.x, self.y)));
        return 32 + 2 * coverage + @as(u32, @intFromBool(self.y < 1));
    }
};

test "desktop background covers wide, tall and matching windows independently of game scaling" {
    const expect = @import("std").testing.expectEqual;
    try expect(Crop{ .x = 1, .y = 0.5 }, Crop.cover(960, 320, 1.5));
    try expect(Crop{ .x = 0.5, .y = 1 }, Crop.cover(480, 640, 1.5));
    try expect(Crop{ .x = 1, .y = 1 }, Crop.cover(480, 320, 1.5));
    try expect(65569, Crop.cover(960, 320, 1.5).instance());
    try expect(65568, Crop.cover(480, 640, 1.5).instance());
    for ([_]bool{ false, true }) |fractional| {
        try expect(Viewport{ .x = 0, .y = 0, .width = 480, .height = 320 }, fit(480, 320, fractional));
    }
}
