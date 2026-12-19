//! A nonmodal control inside the Mach window. Pointer drags never take
//! keyboard focus from the game or enter the recorded video.
const std = @import("std");
const Axes = @import("libzaza").Tilt.Axes;
const Viewport = @import("viewport.zig");
const Controller = @import("linux_controller.zig");
const Pad = @This();

pub const width = 240;
pub const height = 224;
pub const Kind = enum { none, tilt, gyro, solar };
pub const Face = struct {
    kind: Kind = .none,
    docked: bool = true,
    hold: bool = false,
    available: bool = false,
    motion: bool = false,
    axes: Axes = .{},
    sunlight: u8 = 50,
};
face: Face = .{},
visible: bool = false,
drag: enum { idle, move, input, sunlight } = .idle,
pending_sunlight: ?u8 = null,
offset_x: f32 = 0,
offset_y: f32 = 0,
rect: Viewport = .{ .x = 0, .y = 0, .width = width, .height = height },
manual: Axes = .{},
rest: Axes = .{},
spring: ?struct { start: i96, axes: Axes } = null,

pub fn init(kind: Kind) Pad {
    return .{ .visible = kind != .none, .face = .{ .kind = kind } };
}

pub const slider = struct {
    pub const left = 20;
    pub const span = width - 2 * left;
    pub const y = 126;
};

// Keep a drag live until release, including a press and release in one
// frame. State loads can change the display without writing preferences.
pub fn sunlightChange(self: *Pad) ?struct { level: u8, commit: bool } {
    const level = self.pending_sunlight orelse return null;
    const commit = self.drag != .sunlight;
    if (commit) self.pending_sunlight = null;
    return .{ .level = level, .commit = commit };
}

// Coordinates use the same logical pixels as Mach pointer events.
pub fn layout(self: *Pad, w: u32, h: u32) u32 {
    if (!self.visible or w == 0 or h == 0) return w;
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    const scale = @min(1, fw / 600, fh / height);
    const r = &self.rect;
    r.width = width * scale;
    r.height = height * scale;
    if (self.face.docked) {
        r.x = fw - r.width;
        r.y = @floor((fh - r.height) / 2);
        return @intFromFloat(r.x);
    }
    r.x = std.math.clamp(r.x, 0, fw - r.width);
    r.y = std.math.clamp(r.y, 0, fh - r.height);
    return w;
}

pub fn toggle(self: *Pad) void {
    if (self.face.kind == .none) return;
    self.visible = !self.visible;
    self.cancel();
}
pub fn cancel(self: *Pad) void {
    self.drag = .idle;
    self.spring = null;
    self.manual = .{};
    self.face.hold = false;
}
pub fn sync(self: *Pad, device: *const Controller) void {
    if (self.face.kind == .solar or self.face.kind == .none) return;
    const tilt = self.face.kind == .tilt;
    self.face.available = if (tilt) device.tilt_available else device.gyro_available;
    const active = self.face.available and (if (tilt) device.use_tilt else device.use_gyro);
    if (active != self.face.motion) self.cancel();
    self.face.motion = active;
}
pub fn press(self: *Pad, px: f32, py: f32, device: *Controller) void {
    if (!self.visible) return;
    const r = self.rect;
    const x = (px - r.x) * width / r.width;
    const y = (py - r.y) * height / r.height;
    if (x < 0 or x >= width or y < 0 or y >= height) return;
    if (y < 34) {
        if (x >= 208) return self.toggle();
        if (x >= 150) {
            self.face.docked = !self.face.docked;
            return;
        }
        self.drag = .move;
        self.offset_x = px - r.x;
        self.offset_y = py - r.y;
    } else if (self.face.kind == .solar) {
        if (@abs(y - slider.y) <= 20) {
            self.drag = .sunlight;
            self.move(px, py);
        } else if (y >= 181 and y < 213 and x >= 64 and x < 176) {
            self.pending_sunlight = 50;
        }
    } else if (y < 160) {
        if (self.face.motion) return;
        self.drag = .input;
        self.spring = null;
        self.move(px, py);
    } else if (y < 192) {
        if (self.face.motion) return;
        if (x >= 154) self.rest = .{};
        if (x >= 154 or self.face.hold) {
            self.cancel();
        } else {
            self.manual = self.face.axes;
            self.spring = null;
            self.face.hold = true;
        }
    } else if (self.face.available) {
        if (self.face.kind == .tilt) {
            device.use_tilt = x >= 140 or !device.use_tilt;
            device.calibration = .{};
        } else device.use_gyro = !device.use_gyro;
        self.sync(device);
    }
}

fn axis(n: f32) i8 {
    return @intFromFloat(@round(std.math.clamp(n, -1, 1) * 100));
}
pub fn move(self: *Pad, px: f32, py: f32) void {
    const r = &self.rect;
    switch (self.drag) {
        .idle => {},
        .move => {
            self.face.docked = false;
            r.x = px - self.offset_x;
            r.y = py - self.offset_y;
        },
        .sunlight => {
            const x = (px - r.x) * width / r.width;
            self.pending_sunlight = @intFromFloat(@round(std.math.clamp((x - slider.left) / slider.span, 0, 1) * 100));
        },
        .input => {
            self.manual.x = axis(((px - r.x) * width / r.width - 120) / 104);
            if (self.face.kind == .tilt) self.manual.y = axis(((py - r.y) * height / r.height - 97) / 54);
        },
    }
}
pub fn release(self: *Pad, now: i96) void {
    if (self.drag == .input and !self.face.hold)
        self.spring = .{ .start = now, .axes = self.manual };
    self.drag = .idle;
}

pub fn sample(self: *Pad, now: i96) Axes {
    if (self.spring) |s| {
        const elapsed: f32 = @floatFromInt(now - s.start);
        const remaining = 1 - elapsed / (140 * std.time.ns_per_ms);
        if (remaining <= 0) {
            self.spring = null;
            self.manual = .{};
        } else {
            inline for (.{ "x", "y" }) |field| {
                const end: f32 = @floatFromInt(@field(self.rest, field));
                const start: f32 = @floatFromInt(@field(s.axes, field));
                @field(self.manual, field) = @intFromFloat(@round(end + (start - end) * remaining * remaining));
            }
        }
    }
    return if (self.drag == .input or self.spring != null or self.face.hold) self.manual else self.rest;
}

test "Linux motion pad maps scaled drags, springs back and releases held input" {
    const expect = std.testing.expect;
    var device: Controller = .{};
    var pad = init(.tilt);
    try expect(pad.layout(300, 200) == 180);
    pad.press(292, 65, &device);
    try expect(pad.sample(0) == (Axes{ .x = 100, .y = -100 }));
    pad.release(0);
    try expect(pad.sample(70 * std.time.ns_per_ms).x == 25);
    pad.rest = .{ .y = 12 };
    try expect(pad.sample(140 * std.time.ns_per_ms).y == 12);
    pad.rest = .{};
    pad.press(200, 132, &device);
    pad.press(240, 120, &device);
    pad.release(0);
    try expect(pad.sample(std.time.ns_per_s).y == 100);
    pad.toggle();
    try expect(pad.layout(300, 200) == 300 and pad.sample(0).y == 0);
}

test "Linux motion pad limits gyro to horizontal input and respects controller mode" {
    var pad = init(.gyro);
    var device: Controller = .{ .gyro_available = true };
    pad.sync(&device);
    pad.press(16, 45, &device);
    try std.testing.expect(pad.sample(0).x == 0);
    pad.press(30, 205, &device);
    pad.press(16, 45, &device);
    try std.testing.expect(pad.sample(0) == (Axes{ .x = -100 }));
    pad.cancel();
    pad.press(20, 12, &device);
    pad.move(900, 900);
    try std.testing.expect(pad.layout(600, 400) == 600 and pad.rect.x == 360 and pad.rect.y == 176);
}

test "Linux motion pad previews scaled sunlight and commits only on release" {
    const expect = std.testing.expect;
    var pad = init(.solar);
    var device: Controller = .{ .gyro_available = true };
    pad.sync(&device);
    _ = pad.layout(300, 200);
    try expect(pad.sunlightChange() == null);
    pad.press(240, 107, &device);
    const start = pad.sunlightChange().?;
    try expect(start.level == 50 and !start.commit);
    pad.move(150, 10);
    try expect(pad.sunlightChange().?.level == 0);
    pad.move(350, 190);
    try expect(pad.sunlightChange().?.level == 100);
    pad.move(263, 107);
    pad.release(0);
    const end = pad.sunlightChange().?;
    try expect(end.level == 73 and end.commit);
    try expect(pad.sunlightChange() == null and pad.spring == null);
    pad.press(240, 142, &device);
    try expect(pad.sunlightChange().?.level == 50);
    pad.press(205, 107, &device);
    pad.toggle();
    try expect(pad.sunlightChange().?.commit);
}
