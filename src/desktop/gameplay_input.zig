//! Combine keyboard and controller input once per emulated frame.
const std = @import("std");
const input = @import("libzaza").input;
const GameplayInput = @This();

/// The main thread publishes one coherent controller sample to the emulation thread.
pub const Pad = packed struct(u16) {
    buttons: input.Buttons = 0,
    turbo: u2 = 0,
    cheat_button: bool = false,
    padding: u3 = 0,
};

buttons: input.LiveKeys = .{},
turbo_keys: input.LiveKeys = .{},
gyro_left: bool = false,
gyro_right: bool = false,
cheat_held: bool = false,
cheat_pending: bool = false,
phase: [2]u8 = .{ 0, 0 },

/// Map a normalized stick axis to the cartridge sensor range.
pub fn stickAxis(value: f32) i8 {
    const magnitude = @min(@abs(value), 1);
    if (!(magnitude > 0.12)) return 0;
    const percent: i8 = @intFromFloat(@round((magnitude - 0.12) * (100.0 / 0.88)));
    return if (value < 0) -percent else percent;
}

pub fn discardPending(self: *GameplayInput) void {
    self.cheat_pending = false;
    self.buttons.pressed_since_sample = 0;
    self.turbo_keys.pressed_since_sample = 0;
}

pub fn sampleCheatButton(self: *GameplayInput, pad: Pad) bool {
    const pressed = self.cheat_held or self.cheat_pending or pad.cheat_button;
    self.cheat_pending = false;
    return pressed;
}

pub fn turboActive(self: *const GameplayInput, pad: Pad) bool {
    return (self.turbo_keys.held | self.turbo_keys.pressed_since_sample | pad.turbo) != 0;
}

pub fn sample(self: *GameplayInput, pad: Pad) input.Buttons {
    var buttons = self.buttons.sample() | pad.buttons;
    const turbo = self.turbo_keys.sample() | pad.turbo;
    // Three frames down and three up give ten presses per second at normal speed.
    for ([_]input.Button{ .a, .b }, &self.phase) |button, *phase| {
        if (turbo & button.mask() == 0) {
            phase.* = 0;
            continue;
        }
        if (phase.* < 3) buttons |= button.mask();
        phase.* = (phase.* + 1) % 6;
    }
    return buttons;
}

test "turbo samples keyboard and controller per frame with independent phases and ordinary holds" {
    var keys: GameplayInput = .{};
    keys.turbo_keys.press(.a);
    try std.testing.expectEqual(1, keys.sample(.{}));
    for ([_]u10{ 3, 3, 2, 0, 0, 1, 3 }) |expected| {
        try std.testing.expectEqual(expected, keys.sample(.{ .turbo = 2 }));
    }
    keys.turbo_keys.release(.a);
    for (0..9) |_| {
        try std.testing.expectEqual(3, keys.sample(.{ .buttons = 3, .turbo = 2 }));
    }
    try std.testing.expectEqual(0, keys.sample(.{}));
    keys.turbo_keys.press(.a);
    keys.turbo_keys.release(.a);
    try std.testing.expectEqual(1, keys.sample(.{}));
    try std.testing.expectEqual(0, keys.sample(.{}));
    try std.testing.expectEqual(2, keys.sample(.{ .turbo = 2 }));
}

test "cheat button samples taps and overlapping keyboard and controller holds" {
    var keys: GameplayInput = .{ .cheat_pending = true };
    try std.testing.expect(keys.sampleCheatButton(.{}));
    try std.testing.expect(!keys.sampleCheatButton(.{}));
    keys.cheat_held = true;
    try std.testing.expect(keys.sampleCheatButton(.{}));
    keys.cheat_held = false;
    try std.testing.expect(keys.sampleCheatButton(.{ .cheat_button = true }));
    try std.testing.expect(!keys.sampleCheatButton(.{}));
}
