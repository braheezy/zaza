//! Assistance used since cartridge boot and during a timed attempt.
const std = @import("std");
const Monitor = @This();

pub const Assist = enum(u4) {
    state_load,
    rewind,
    speed,
    turbo,
    cheats,
    run_ahead,
    frame_advance,
    emulator_pause,

    pub fn mask(self: Assist) u16 {
        return @as(u16, 1) << @intFromEnum(self);
    }
};

enabled: std.atomic.Value(bool) = .init(false),
boot_flags: std.atomic.Value(u16) = .init(0),
attempt_flags: std.atomic.Value(u16) = .init(0),

pub fn note(self: *Monitor, assist: Assist) void {
    _ = self.boot_flags.fetchOr(assist.mask(), .acq_rel);
    _ = self.attempt_flags.fetchOr(assist.mask(), .acq_rel);
}

pub fn boot(self: *Monitor) void {
    self.boot_flags.store(0, .monotonic);
}

pub fn begin(self: *Monitor) void {
    self.attempt_flags.store(0, .release);
    _ = self.attempt_flags.fetchOr(self.boot_flags.load(.acquire), .acq_rel);
}

pub fn flags(self: *const Monitor, idle: bool) u16 {
    return if (idle) self.boot_flags.load(.monotonic) else self.attempt_flags.load(.monotonic);
}

pub fn clear(self: *Monitor) void {
    self.enabled.store(false, .release);
    self.boot();
    self.begin();
}

test "speedrun monitor keeps prior assists across an in-attempt restart and resets on retry" {
    var monitor: Monitor = .{};
    monitor.note(.state_load);
    monitor.begin();
    monitor.note(.turbo);
    monitor.boot();
    monitor.note(.speed);
    try std.testing.expectEqual(Assist.state_load.mask() | Assist.turbo.mask() | Assist.speed.mask(), monitor.flags(false));
    try std.testing.expectEqual(Assist.speed.mask(), monitor.flags(true));
    monitor.boot();
    monitor.begin();
    try std.testing.expectEqual(@as(u16, 0), monitor.flags(false));
}
