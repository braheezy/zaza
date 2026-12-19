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
