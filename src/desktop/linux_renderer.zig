const std = @import("std");
const gpu = @import("mach").gpu;
const video = @import("libzaza").video;
const Viewport = @import("viewport.zig");
const Renderer = @This();
const Pad = @import("linux_motion_pad.zig");
const Face = @import("linux_motion_face.zig");
const Settings = @import("scoped_settings.zig");
const Filter = @import("../media/processed_screenshot.zig").Filter;
const Mmpx = @import("../media/mmpx.zig");
pub const Enlarged = struct {
    image: Mmpx.Frame,
    pixels: [video.height * 2][video.width * 2][4]u8,
};

background: @import("background.zig") = .{},
enhanced: ?*Enlarged,
settings: Settings,
texture: *gpu.Texture,
bind_group: *gpu.BindGroup,
pipeline: *gpu.RenderPipeline,
bind_layout: *gpu.BindGroupLayout,
panel: ?struct { texture: *gpu.Texture, group: *gpu.BindGroup, face: ?Pad.Face = null } = null,

pub fn init(device: *gpu.Device, format: gpu.Texture.Format, settings: Settings, enhanced: ?*Enlarged) Renderer {
    const scale: u32 = if (enhanced == null) 1 else 2;
    const texture = device.createTexture(&.{
        .size = .{ .width = @intCast(video.width * scale), .height = @intCast(video.height * scale) },
        .format = .rgba8_unorm,
        .usage = .{ .copy_dst = true, .texture_binding = true },
    });

    const view = texture.createView(&.{});
    defer view.release();
    const bind_layout = device.createBindGroupLayout(&gpu.BindGroupLayout.Descriptor.init(.{
        .entries = &.{gpu.BindGroupLayout.Entry.initTexture(
            0,
            .{ .fragment = true },
            .float,
            .dimension_2d,
            false,
        )},
    }));
    const bind_group = device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
        .layout = bind_layout,
        .entries = &.{gpu.BindGroup.Entry.initTextureView(0, view)},
    }));

    const layout = device.createPipelineLayout(&gpu.PipelineLayout.Descriptor.init(.{
        .bind_group_layouts = &.{bind_layout},
    }));
    defer layout.release();
    const shader = device.createShaderModuleWGSL("framebuffer.wgsl", @embedFile("framebuffer.wgsl"));
    defer shader.release();
    const fragment = gpu.FragmentState.init(.{
        .module = shader,
        .entry_point = "fragment_main",
        .targets = &.{.{ .format = format }},
    });
    const pipeline = device.createRenderPipeline(&.{
        .layout = layout,
        .vertex = .{ .module = shader, .entry_point = "vertex_main" },
        .fragment = &fragment,
    });

    return .{ .bind_layout = bind_layout, .settings = settings, .enhanced = enhanced, .pipeline = pipeline, .texture = texture, .bind_group = bind_group };
}

pub fn deinit(self: Renderer) void {
    if (self.panel) |panel| {
        panel.group.release();
        panel.texture.release();
    }
    self.background.deinit();
    self.bind_layout.release();
    self.pipeline.release();
    self.bind_group.release();
    self.texture.release();
}

const Fps = @import("fps.zig");
const Overlay = struct { pad: ?*const Pad = null, meters: ?Fps.Meters, fps: ?Fps, capture: Fps.Capture, notice: ?Fps.StateNotice, achievement: ?Fps.Achievement = null };

fn updatePanel(self: *Renderer, window: anytype, face: Pad.Face) void {
    if (self.panel == null) {
        const texture = window.device.createTexture(&.{
            .size = .{ .width = Pad.width * 2, .height = Pad.height * 2 },
            .format = .bgra8_unorm,
            .usage = .{ .copy_dst = true, .texture_binding = true },
        });
        const view = texture.createView(&.{});
        defer view.release();
        const group = window.device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
            .layout = self.bind_layout,
            .entries = &.{gpu.BindGroup.Entry.initTextureView(0, view)},
        }));
        self.panel = .{ .texture = texture, .group = group };
    }
    const panel = &self.panel.?;
    if (panel.face) |prev| if (std.meta.eql(prev, face)) return;
    var pixels: Face.Pixels = undefined;
    Face.draw(&pixels, face);
    upload(window.queue, panel.texture, &pixels);
    panel.face = face;
}

pub fn draw(self: *Renderer, window: anytype, view: Viewport, frame: *const video.Frame, affine: ?*const video.AffineFrame, overlay: Overlay) void {
    const target = window.swap_chain.getCurrentTextureView() orelse return;
    defer target.release();
    if (overlay.pad) |pad| self.updatePanel(window, pad.face);
    self.drawIn(window, target, view, true, frame, affine, overlay);
}

pub fn drawLinked(self: Renderer, window: anytype, frames: []const video.Frame) void {
    const target = window.swap_chain.getCurrentTextureView() orelse return;
    defer target.release();
    const width = window.framebuffer_width / @as(u32, if (frames.len == 1) 1 else 2);
    const height = window.framebuffer_height / @as(u32, if (frames.len <= 2) 1 else 2);
    if (width == 0 or height == 0) return;
    for (frames, 0..) |*frame, i| {
        var view = Viewport.fit(width, height, self.settings.effective(.scaling) != 0);
        if (i % 2 != 0) view.x += @floatFromInt(width);
        // Mach Vulkan measures viewport Y from the bottom of the framebuffer.
        if (frames.len > 2 and i < 2) view.y += @floatFromInt(height);
        self.drawIn(window, target, view, i == 0, frame, null, .{ .meters = null, .fps = null, .capture = .{}, .notice = null });
    }
}

fn drawIn(self: Renderer, window: anytype, target: *gpu.TextureView, view: Viewport, clear: bool, frame: *const video.Frame, affine: ?*const video.AffineFrame, overlay: Overlay) void {
    var pixels: [video.height][video.width][4]u8 = undefined;
    const selected: Filter = @enumFromInt(self.settings.effective(.filtering));
    const filter = selected.atViewport(view.width, view.height);
    var sharpened: video.Frame = undefined;
    const source = @import("../media/sharpness.zig").apply(frame, self.settings.effective(.sharpness), &sharpened);
    for (&pixels, source) |*row, *source_row| {
        for (row, source_row) |*dst, rgb| dst.* = .{ rgb.red, rgb.green, rgb.blue, 255 };
    }
    if (overlay.meters) |meters| meters.draw(&pixels);
    if (overlay.fps) |fps| fps.draw(&pixels);
    overlay.capture.draw(&pixels, overlay.fps != null);
    if (overlay.notice) |notice| notice.draw(&pixels, 2);
    if (overlay.achievement) |popup| popup.draw(&pixels, false, overlay.notice != null, overlay.fps != null, overlay.capture);
    if (self.enhanced) |out| {
        if (filter == .mmpx) Mmpx.magnify(source, &out.image);
        for (&out.pixels, 0..) |*row, y| {
            for (row, 0..) |*dst, x| {
                const raw = source[y / 2][x / 2];
                const pixel = pixels[y / 2][x / 2];
                if (pixel[0] != raw.red or pixel[1] != raw.green or pixel[2] != raw.blue) {
                    dst.* = pixel;
                    continue;
                }
                const rgb = if (filter == .mmpx) out.image[y][x] else if (affine) |samples| samples.pixel(x, y, frame[y / 2][x / 2], raw) else raw;
                dst.* = .{ rgb.red, rgb.green, rgb.blue, 255 };
            }
        }
        upload(window.queue, self.texture, &out.pixels);
    } else upload(window.queue, self.texture, &pixels);
    const encoder = window.device.createCommandEncoder(null);
    defer encoder.release();
    const pass = encoder.beginRenderPass(&gpu.RenderPassDescriptor.init(.{
        .color_attachments = &.{.{ .view = target, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 }, .load_op = if (clear) .clear else .load, .store_op = .store }},
    }));
    defer pass.release();

    pass.setPipeline(self.pipeline);
    if (clear) self.background.draw(pass, window, view);
    pass.setViewport(view.x, view.y, view.width, view.height, 0, 1);
    pass.setBindGroup(0, self.bind_group, &.{});
    const bicubic: u32 = @intFromBool(filter == .bicubic);
    const grid = @import("../media/processed_screenshot.zig").gridStrength(view.width, view.height, self.settings.effective(.pixel_grid));
    pass.draw(3, 1, 0, self.settings.effective(.profile) | (bicubic << 2) | (grid << 3));
    if (overlay.pad) |pad| {
        const r = pad.rect;
        const sx = @as(f32, @floatFromInt(window.framebuffer_width)) / @as(f32, @floatFromInt(window.width));
        const sy = @as(f32, @floatFromInt(window.framebuffer_height)) / @as(f32, @floatFromInt(window.height));
        pass.setViewport(r.x * sx, (@as(f32, @floatFromInt(window.height)) - r.y - r.height) * sy, r.width * sx, r.height * sy, 0, 1);
        pass.setBindGroup(0, self.panel.?.group, &.{});
        pass.draw(3, 1, 0, 0);
    }
    pass.end();
    const command = encoder.finish(null);
    defer command.release();
    window.queue.submit(&.{command});
}

fn upload(queue: anytype, texture: *gpu.Texture, pixels: anytype) void {
    const width = pixels[0].len;
    const height = pixels.len;
    queue.writeTexture(&.{ .texture = texture }, &.{ .bytes_per_row = width * 4, .rows_per_image = height }, &.{ .width = width, .height = height }, std.mem.asBytes(pixels));
}
