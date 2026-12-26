//! Apply the saved preference between frames, outside any worker binding.
const std = @import("std");
const Settings = @import("scoped_settings.zig");
const Worker = @import("libzaza").VideoWorker;
const VideoThread = @This();

worker: ?*Worker = null,

pub fn configure(self: *VideoThread, io: std.Io, allocator: std.mem.Allocator, settings: Settings, launch: Settings.Launch) void {
    if (!launch.threaded_video and settings.effective(.threaded_video) == 0) return self.deinit();
    if (self.worker == null) {
        self.worker = Worker.start(io, allocator) catch |err| {
            std.log.warn("Threaded video unavailable, drawing inline ({s})", .{@errorName(err)});
            return;
        };
    }
}

pub fn deinit(self: *VideoThread) void {
    if (self.worker) |worker| worker.stop();
    self.worker = null;
}
