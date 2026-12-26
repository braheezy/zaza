//! A separate texture drawn before the game, never part of the captured frame.
const std = @import("std");
const mach = @import("mach");
const gpu = mach.gpu;
const Image = @import("background_image.zig");
const Path = @import("background_path.zig");
const Background = @This();

path: Path = .{},
texture: ?Texture = null,

const Texture = struct {
    image: *gpu.Texture,
    group: *gpu.BindGroup,
    aspect: f32,

    fn init(window: anytype, layout: *gpu.BindGroupLayout, io: std.Io, path: *const Path) !Texture {
        const a = std.heap.page_allocator;
        const data = try Image.load(a, io, path);
        defer a.free(data.pixels);
        const desc: gpu.Texture.Descriptor = .{
            .size = .{ .width = data.width, .height = data.height },
            .format = .bgra8_unorm,
            .usage = .{ .copy_dst = true, .texture_binding = true },
        };
        const stride: gpu.Texture.DataLayout = .{ .bytes_per_row = data.width * 4, .rows_per_image = data.height };
        const mac = @import("builtin").os.tag == .macos;
        const image: *gpu.Texture = if (mac) blk: {
            const device: *mach.Core.Metal.Device = @ptrCast(@alignCast(window.device));
            break :blk @ptrCast(try device.createTexture(&desc));
        } else window.device.createTexture(&desc);
        errdefer image.release();
        const view: *gpu.TextureView = if (mac) blk: {
            const texture: *mach.Core.Metal.Texture = @ptrCast(@alignCast(image));
            break :blk @ptrCast(try texture.createView(&.{}));
        } else image.createView(&.{});
        defer view.release();
        if (mac) {
            const queue: *mach.Core.Metal.Queue = @ptrCast(@alignCast(window.queue));
            try queue.writeTexture(&.{ .texture = image }, data.pixels.ptr, data.pixels.len, &stride, &desc.size);
        } else window.queue.writeTexture(&.{ .texture = image }, &stride, &desc.size, data.pixels);
        const group = window.device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
            .layout = layout,
            .entries = &.{gpu.BindGroup.Entry.initTextureView(0, view)},
        }));
        return .{ .image = image, .group = group, .aspect = @as(f32, @floatFromInt(data.width)) / @as(f32, @floatFromInt(data.height)) };
    }
};

pub fn deinit(self: *const Background) void {
    if (self.texture) |texture| {
        texture.group.release();
        texture.image.release();
    }
}

pub fn update(self: *Background, window: anytype, layout: *gpu.BindGroupLayout, io: std.Io, path: *const Path) void {
    if (std.mem.eql(u8, path.slice(), self.path.slice())) return;
    self.deinit();
    self.* = .{ .path = path.* };
    if (path.len == 0) return;
    self.texture = Texture.init(window, layout, io, path) catch |err| {
        std.log.warn("Game background unavailable ({s})", .{@errorName(err)});
        return;
    };
}

pub fn draw(self: *const Background, pass: *gpu.RenderPassEncoder, window: anytype, view: @import("viewport.zig")) void {
    const texture = self.texture orelse return;
    const w: f32 = @floatFromInt(window.framebuffer_width);
    const h: f32 = @floatFromInt(window.framebuffer_height);
    if (w == 0 or h == 0 or (view.width >= w and view.height >= h)) return;
    const crop = @import("viewport.zig").Crop.cover(w, h, texture.aspect);
    pass.setViewport(0, 0, w, h, 0, 1);
    pass.setBindGroup(0, texture.group, &.{});
    pass.draw(3, 1, 0, crop.instance());
}
