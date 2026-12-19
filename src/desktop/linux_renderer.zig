const std = @import("std");
const gpu = @import("mach").gpu;
const video = @import("libzaza").video;
const Viewport = @import("viewport.zig");
const Renderer = @This();
const size = gpu.Extent3D{ .width = video.width, .height = video.height };
texture: *gpu.Texture,
bind_group: *gpu.BindGroup,
pipeline: *gpu.RenderPipeline,

pub fn init(device: *gpu.Device, format: gpu.Texture.Format) Renderer {
    const texture = device.createTexture(&.{
        .size = size,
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
    defer bind_layout.release();
    const bind_group = device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
        .layout = bind_layout,
        .entries = &.{gpu.BindGroup.Entry.initTextureView(0, view)},
    }));

    const layout = device.createPipelineLayout(&gpu.PipelineLayout.Descriptor.init(.{
        .bind_group_layouts = &.{bind_layout},
    }));
    defer layout.release();
    const shader = device.createShaderModuleWGSL("linux.wgsl", @embedFile("linux.wgsl"));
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

    return .{ .pipeline = pipeline, .texture = texture, .bind_group = bind_group };
}

pub fn deinit(self: Renderer) void {
    self.pipeline.release();
    self.bind_group.release();
    self.texture.release();
}

pub fn draw(self: Renderer, window: anytype, frame: *const video.Frame, fractional: bool) void {
    const target = window.swap_chain.getCurrentTextureView() orelse return;
    defer target.release();
    var pixels: [video.height][video.width][4]u8 = undefined;
    for (&pixels, frame) |*row, *source| {
        for (row, source) |*dst, rgb| dst.* = .{ rgb.red, rgb.green, rgb.blue, 255 };
    }
    window.queue.writeTexture(&.{ .texture = self.texture }, &.{ .bytes_per_row = video.width * 4, .rows_per_image = video.height }, &size, std.mem.asBytes(&pixels));
    const encoder = window.device.createCommandEncoder(null);
    defer encoder.release();
    const pass = encoder.beginRenderPass(&gpu.RenderPassDescriptor.init(.{
        .color_attachments = &.{.{ .view = target, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 }, .load_op = .clear, .store_op = .store }},
    }));
    defer pass.release();
    const view = Viewport.fit(window.framebuffer_width, window.framebuffer_height, fractional);
    pass.setViewport(view.x, view.y, view.width, view.height, 0, 1);
    pass.setPipeline(self.pipeline);
    pass.setBindGroup(0, self.bind_group, &.{});
    pass.draw(3, 1, 0, 0);
    pass.end();
    const command = encoder.finish(null);
    defer command.release();
    window.queue.submit(&.{command});
}
