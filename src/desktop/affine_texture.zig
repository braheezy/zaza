//! Presentation texture for the three additional samples captured on affine scanlines.
const std = @import("std");
const mach = @import("mach");
const gpu = mach.gpu;
const video = @import("libzaza").video;
const Texture = @This();
const Image = [2 * video.height][2 * video.width][4]u8;
const size = gpu.Extent3D{ .width = 2 * video.width, .height = 2 * video.height };

texture: *gpu.Texture,
group: *gpu.BindGroup,
staging: *Image,
allocator: std.mem.Allocator,

pub fn init(device: *gpu.Device, layout: *gpu.BindGroupLayout, allocator: std.mem.Allocator) !Texture {
    const metal: *mach.Core.Metal.Device = @ptrCast(@alignCast(device));
    const staging = try allocator.create(Image);
    errdefer allocator.destroy(staging);
    const texture = try metal.createTexture(&.{
        .size = size,
        .format = .rgba8_unorm,
        .usage = .{ .copy_dst = true, .texture_binding = true },
    });
    errdefer texture.manager.release();
    const view = try texture.createView(&.{});
    defer view.manager.release();
    const group = device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
        .layout = layout,
        .entries = &.{gpu.BindGroup.Entry.initTextureView(0, @ptrCast(view))},
    }));
    return .{ .texture = @ptrCast(texture), .group = group, .staging = staging, .allocator = allocator };
}

pub fn deinit(self: Texture) void {
    self.texture.release();
    self.group.release();
    self.allocator.destroy(self.staging);
}

pub fn upload(self: Texture, queue: *mach.Core.Metal.Queue, native: *const video.Frame, samples: *const video.AffineFrame, composed: *const [video.height][video.width][4]u8) !void {
    for (composed, 0..) |*row, y| {
        for (row, 0..) |color, x| {
            const base = [4]u8{ color[0], color[1], color[2], 255 };
            self.staging[y * 2][x * 2] = base;
            for (1..4) |phase| {
                // Overlay drawing sets alpha. Replicate those pixels on the original HUD grid.
                self.staging[y * 2 + phase / 2][x * 2 + phase % 2] = if (color[3] == 0) blk: {
                    const rgb = samples.pixel(x * 2 + phase % 2, y * 2 + phase / 2, native[y][x], .{ .red = color[0], .green = color[1], .blue = color[2] });
                    break :blk .{ rgb.red, rgb.green, rgb.blue, 255 };
                } else base;
            }
        }
    }
    try queue.writeTexture(&.{ .texture = self.texture }, std.mem.asBytes(self.staging).ptr, @sizeOf(Image), &.{
        .bytes_per_row = size.width * 4,
        .rows_per_image = size.height,
    }, &size);
}
