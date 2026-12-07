//! Exercise the player’s Mach device callbacks without opening a window.
const std = @import("std");
const mach = @import("mach");
const gpu = mach.gpu;
const objc = @import("objc");
const Modules = mach.Modules(.{mach.Core});

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var modules: Modules = undefined;
    try modules.init(std.heap.c_allocator, io);
    defer modules.deinit(std.heap.c_allocator);
    const core = &modules.mods.mach_core;
    try core.init(io);
    defer core.deinit() catch unreachable;
    const pool = objc.objc.autoreleasePoolPush();
    defer objc.objc.autoreleasePoolPop(pool);
    const layer = objc.quartz_core.MetalLayer.new();
    defer layer.release();
    const descriptor: gpu.Surface.DescriptorFromMetalLayer = .{ .layer = layer };
    const id = try core.windows.new(.{ .surface_descriptor = .{ .next_in_chain = .{ .from_metal_layer = &descriptor } } });
    try core.initWindow(id);
    const window = core.windows.getValue(id);
    defer window.instance.release();
    defer window.adapter.release();
    defer window.device.release();
    defer window.queue.release();
    defer window.surface.release();
    defer window.swap_chain.release();
    const device: *mach.Core.Metal.Device = @ptrCast(@alignCast(window.device));
    device.lost_cb.?(.destroyed, "normal shutdown", device.lost_cb_userdata);
    if (core.graphics_failed.load(.acquire)) return error.NormalShutdownReportedAsLoss;
    device.lost_cb.?(.undefined, "simulated GPU loss", device.lost_cb_userdata);
    if (!core.graphics_failed.load(.acquire)) return error.DeviceLossIgnored;
    // A stopped render must return before accessing a drawable or a window callback.
    try core.renderFrame(undefined, io);
}
