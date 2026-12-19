//! Rasterize the pad only when its displayed state changes. Cairo is
//! already part of the Linux desktop stack, but load it only for sensor games.
const std = @import("std");
const Pad = @import("linux_motion_pad.zig");
const O = *anyopaque;
const Api = struct {
    cairo_image_surface_create_for_data: *const fn (*anyopaque, c_int, c_int, c_int, c_int) callconv(.c) O,
    cairo_surface_destroy: *const fn (O) callconv(.c) void,
    cairo_surface_flush: *const fn (O) callconv(.c) void,
    cairo_create: *const fn (O) callconv(.c) O,
    cairo_destroy: *const fn (O) callconv(.c) void,
    cairo_scale: *const fn (O, f64, f64) callconv(.c) void,
    cairo_rectangle: *const fn (O, f64, f64, f64, f64) callconv(.c) void,
    cairo_arc: *const fn (O, f64, f64, f64, f64, f64) callconv(.c) void,
    cairo_fill: *const fn (O) callconv(.c) void,
    cairo_move_to: *const fn (O, f64, f64) callconv(.c) void,
    cairo_set_source_rgb: *const fn (O, f64, f64, f64) callconv(.c) void,
    cairo_select_font_face: *const fn (O, [*:0]const u8, c_int, c_int) callconv(.c) void,
    cairo_set_font_size: *const fn (O, f64) callconv(.c) void,
    cairo_show_text: *const fn (O, [*:0]const u8) callconv(.c) void,
};
var api: Api = undefined;
var ready = false;
pub fn load() !void {
    if (ready) return;
    var lib = try std.DynLib.open("libcairo.so.2");
    errdefer lib.close();
    inline for (std.meta.fields(Api)) |field|
        @field(api, field.name) = lib.lookup(field.type, field.name) orelse return error.CairoUnavailable;
    ready = true;
}

const Canvas = struct {
    c: O,
    fn color(self: Canvas, rgb: u24) void {
        api.cairo_set_source_rgb(self.c, @as(f64, @floatFromInt(rgb >> 16)) / 255, @as(f64, @floatFromInt(rgb >> 8 & 255)) / 255, @as(f64, @floatFromInt(rgb & 255)) / 255);
    }
    fn rect(self: Canvas, x: f64, y: f64, w: f64, h: f64, rgb: u24) void {
        self.color(rgb);
        api.cairo_rectangle(self.c, x, y, w, h);
        api.cairo_fill(self.c);
    }
    fn dot(self: Canvas, x: f64, y: f64, r: f64, rgb: u24) void {
        self.color(rgb);
        api.cairo_arc(self.c, x, y, r, 0, 2 * std.math.pi);
        api.cairo_fill(self.c);
    }
    fn text(self: Canvas, x: f64, y: f64, s: [:0]const u8, rgb: u24) void {
        self.color(rgb);
        api.cairo_move_to(self.c, x, y);
        api.cairo_show_text(self.c, s.ptr);
    }
    fn option(self: Canvas, y: f64, label: [:0]const u8, checked: bool) void {
        self.rect(12, y - 11, 13, 13, if (checked) accent else 0x716c7b);
        self.rect(13, y - 10, 11, 11, 0x211f29);
        if (checked) self.rect(15, y - 8, 7, 7, accent);
        self.text(32, y, label, text_color);
    }
};
const text_color = 0xf6f2e9;
const muted = 0xc6bdca;
const accent = 0xe4c796;
pub const Pixels = [Pad.height * 2][Pad.width * 2][4]u8;

fn drawSunlight(canvas: Canvas, level: u8) void {
    const slider = Pad.slider;
    const fill = @as(f64, @floatFromInt(level)) * slider.span / 100;
    var buf: [5]u8 = undefined;
    const value = std.fmt.bufPrintZ(&buf, "{d}%", .{level}) catch unreachable;
    api.cairo_set_font_size(canvas.c, 26);
    canvas.text(16, 79, value, text_color);
    api.cairo_set_font_size(canvas.c, 13);
    for (0..10) |i| {
        const h: f64 = @floatFromInt(7 + i * 2);
        canvas.rect(@floatFromInt(126 + 10 * i), 79 - h, 7, h, if (level >= (i + 1) * 10) accent else 0x504958);
    }
    canvas.rect(slider.left, slider.y - 2, slider.span, 4, 0x625871);
    canvas.rect(slider.left, slider.y - 2, fill, 4, accent);
    canvas.dot(slider.left + fill, slider.y, 8, accent);
    canvas.dot(slider.left + fill, slider.y, 3, 0x211d19);
    canvas.text(14, 158, "Shade", muted);
    canvas.text(178, 158, "Full sun", muted);
    canvas.rect(64, 181, 112, 32, 0x34313e);
    canvas.text(78, 202, "Reset to 50%", accent);
}

pub fn draw(pixels: *Pixels, face: Pad.Face) void {
    const surface = api.cairo_image_surface_create_for_data(pixels, 0, Pad.width * 2, Pad.height * 2, Pad.width * 8);
    defer api.cairo_surface_destroy(surface);
    defer api.cairo_surface_flush(surface);
    const canvas: Canvas = .{ .c = api.cairo_create(surface) };
    defer api.cairo_destroy(canvas.c);
    api.cairo_scale(canvas.c, 2, 2);
    const tilt = face.kind == .tilt;
    canvas.rect(0, 0, Pad.width, Pad.height, 0x504958);
    canvas.rect(1, 1, 238, 222, 0x211f29);
    canvas.rect(1, 1, 238, 32, 0x34313e);
    api.cairo_select_font_face(canvas.c, "sans", 0, 1);
    api.cairo_set_font_size(canvas.c, 13);
    canvas.text(12, 22, switch (face.kind) {
        .tilt => "Tilt Pad",
        .gyro => "Gyroscope",
        .solar => "Sunlight",
        .none => unreachable,
    }, text_color);
    api.cairo_select_font_face(canvas.c, "sans", 0, 0);
    canvas.text(161, 22, if (face.docked) "Float" else "Dock", accent);
    canvas.text(219, 22, "×", text_color);
    if (face.kind == .solar) return drawSunlight(canvas, face.sunlight);
    canvas.rect(8, 39, 224, 116, 0x171720);
    canvas.rect(16, 96.5, 208, 1, 0x625871);
    canvas.rect(119.5, if (tilt) 43 else 84, 1, if (tilt) 108 else 26, 0x625871);
    if (!tilt) {
        canvas.text(17, 75, "Left", muted);
        canvas.text(185, 75, "Right", muted);
    }
    const x = @as(f64, @floatFromInt(face.axes.x)) * 1.04;
    const y = @as(f64, @floatFromInt(face.axes.y)) * 0.54;
    canvas.rect(@min(120, 120 + x), 96, @abs(x), 2, accent);
    canvas.rect(119 + x, @min(97, 97 + y), 2, @abs(y), accent);
    canvas.dot(120 + x, 97 + y, 7, accent);
    canvas.dot(120 + x, 97 + y, 3, 0x211d19);
    if (face.motion) {
        canvas.text(12, 180, if (tilt) "Tilt the controller" else "Rotate the controller", muted);
    } else {
        canvas.option(180, if (tilt) "Hold tilt" else "Hold rate", face.hold);
        canvas.text(175, 180, if (tilt) "Center" else "Stop", accent);
    }
    if (face.available) {
        canvas.option(211, if (tilt) "Motion" else "Controller gyro", face.motion);
        if (tilt) canvas.text(149, 211, "Set neutral", accent);
    } else canvas.text(12, 211, if (tilt) "Drag or use the right stick" else "Drag, use [ ] or the right stick", muted);
}
