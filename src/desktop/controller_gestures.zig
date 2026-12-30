//! Resolve overlapping player shortcuts once per controller sample.
const std = @import("std");
const Layout = @import("controller_layout.zig");
const Button = @import("libzaza").input.Button;
const Gestures = @This();
const Speedrun = @import("speedrun_controls.zig");

mode: enum { play, rewind, wait_for_release } = .play,
save_hold: union(enum) { idle, waiting_until_ns: i96, fired } = .idle,
library_since: ?i96 = null,
load_down: bool = false,
speedrun_down: Speedrun.Mask = 0,
direction: ?Action = null,
next_repeat_ns: i96 = 0,

pub const Action = enum { none, library, quick_menu, save, load, begin, older, newer, finish };
pub const Output = struct {
    action: Action = .none,
    fast: bool = false,
    capture_input: bool = false,
    speedrun: Speedrun.Mask = 0,
};

pub fn sample(self: *Gestures, state: Layout.State, now_ns: i96) Output {
    const load_pressed = state.load and !self.load_down;
    self.load_down = state.load;
    const speedrun_pressed = state.speedrun & ~self.speedrun_down;
    self.speedrun_down = state.speedrun;
    if (self.mode == .wait_for_release) {
        if (std.meta.eql(state, Layout.State{})) self.* = .{};
        return .{ .capture_input = true };
    }
    if (state.fast and state.save) {
        self.library_since = null;
        self.save_hold = .idle;
        if (self.mode != .rewind) {
            self.mode = .rewind;
            self.direction = null;
            return .{ .action = .begin, .capture_input = true };
        }
        const left = state.buttons & Button.left.mask() != 0;
        const right = state.buttons & Button.right.mask() != 0;
        const direction: ?Action = if (left == right) null else if (left) .older else .newer;
        const changed = direction != self.direction;
        self.direction = direction;
        if (direction) |step| {
            if (changed or now_ns >= self.next_repeat_ns) {
                self.next_repeat_ns = now_ns + @as(i96, if (changed) 320 else 120) * std.time.ns_per_ms;
                return .{ .action = step, .capture_input = true };
            }
        }
        return .{ .capture_input = true };
    }
    if (self.mode == .rewind) {
        self.mode = .wait_for_release;
        return .{ .action = .finish, .capture_input = true };
    }
    if (state.library) {
        self.save_hold = .idle;
        const since = self.library_since orelse now_ns;
        self.library_since = since;
        if (now_ns - since >= 500 * std.time.ns_per_ms) {
            self.mode = .wait_for_release;
            return .{ .action = .quick_menu, .capture_input = true };
        }
        return .{ .capture_input = true };
    }
    if (self.library_since != null) {
        self.library_since = null;
        return .{ .action = .library, .capture_input = true };
    }
    if (state.save) {
        switch (self.save_hold) {
            .idle => self.save_hold = .{ .waiting_until_ns = now_ns + 500 * std.time.ns_per_ms },
            .waiting_until_ns => |deadline| if (now_ns >= deadline) {
                self.save_hold = .fired;
                return .{ .action = .save, .speedrun = speedrun_pressed };
            },
            .fired => {},
        }
    } else {
        self.save_hold = .idle;
    }
    return .{ .action = if (load_pressed and !state.save and !state.fast) .load else .none, .fast = state.fast, .speedrun = speedrun_pressed };
}

test "controller speedrun actions fire once per press without capturing gameplay" {
    var gestures: Gestures = .{};
    const split = Speedrun.Action.split.mask();
    const reset = Speedrun.Action.reset.mask();
    const first = gestures.sample(.{ .buttons = Button.a.mask(), .speedrun = split }, 0);
    try std.testing.expectEqual(split, first.speedrun);
    try std.testing.expect(!first.capture_input);
    try std.testing.expectEqual(@as(Speedrun.Mask, 0), gestures.sample(.{ .speedrun = split }, 1).speedrun);
    try std.testing.expectEqual(reset, gestures.sample(.{ .speedrun = split | reset }, 2).speedrun);
    _ = gestures.sample(.{}, 3);
    try std.testing.expectEqual(split, gestures.sample(.{ .speedrun = split }, 4).speedrun);
    gestures = .{ .mode = .wait_for_release };
    try std.testing.expectEqual(@as(Speedrun.Mask, 0), gestures.sample(.{ .speedrun = split }, 5).speedrun);
    _ = gestures.sample(.{}, 6);
    try std.testing.expectEqual(split, gestures.sample(.{ .speedrun = split }, 7).speedrun);
    const retry = Speedrun.Action.retry.mask();
    try std.testing.expectEqual(retry, gestures.sample(.{ .speedrun = retry }, 8).speedrun);
    try std.testing.expectEqual(@as(Speedrun.Mask, 0), gestures.sample(.{ .speedrun = retry }, 9).speedrun);
}

test "controller gestures distinguish quick save, quick load, and held fast-forward" {
    var gestures: Gestures = .{};
    const ms = std.time.ns_per_ms;
    const layout: Layout = .{};
    try std.testing.expect(gestures.sample(layout.map(Layout.face(7)), 0).fast);
    try std.testing.expect(!gestures.sample(layout.map(0), ms).fast);
    const save = layout.map(Layout.face(8));
    try std.testing.expectEqual(Action.none, gestures.sample(save, 10 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(.{}, 499 * ms).action);
    _ = gestures.sample(save, 500 * ms);
    try std.testing.expectEqual(Action.none, gestures.sample(save, 999 * ms).action);
    try std.testing.expectEqual(Action.save, gestures.sample(save, 1000 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(save, 2000 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(.{}, 2010 * ms).action);
    _ = gestures.sample(save, 2020 * ms);
    try std.testing.expectEqual(Action.save, gestures.sample(save, 2530 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(.{}, 2540 * ms).action);
    const load = layout.map(Layout.face(12));
    try std.testing.expectEqual(Action.load, gestures.sample(load, 2550 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(load, 2560 * ms).action);
}

test "controller rewind chord owns both triggers and navigation until released" {
    const ms = std.time.ns_per_ms;
    const layout: Layout = .{};
    const both = Layout.face(7) | Layout.face(8);
    for ([_]u32{ Layout.face(7), Layout.face(8) }) |first| {
        var gestures: Gestures = .{};
        _ = gestures.sample(layout.map(first), 0);
        try std.testing.expectEqual(Action.begin, gestures.sample(layout.map(both), 950 * ms).action);
        const left = layout.map(both | Layout.directionBits(Button.left.mask(), false));
        try std.testing.expectEqual(Action.older, gestures.sample(left, 1000 * ms).action);
        try std.testing.expectEqual(Action.none, gestures.sample(left, 1100 * ms).action);
        try std.testing.expectEqual(Action.older, gestures.sample(left, 1350 * ms).action);
        const right = layout.map(both | Layout.directionBits(Button.right.mask(), true));
        try std.testing.expectEqual(Action.newer, gestures.sample(right, 1360 * ms).action);
        try std.testing.expectEqual(Action.finish, gestures.sample(layout.map(first), 1400 * ms).action);
        const held = gestures.sample(layout.map(first | Layout.face(12)), 2300 * ms);
        try std.testing.expect(held.capture_input and !held.fast and held.action == .none);
        try std.testing.expectEqual(Action.none, gestures.sample(.{}, 2400 * ms).action);
        try std.testing.expect(gestures.sample(layout.map(Layout.face(7)), 2500 * ms).fast);
    }
}

test "controller library tap and quick menu hold trigger once and consume gameplay input" {
    var gestures: Gestures = .{};
    const ms = std.time.ns_per_ms;
    const held: Layout.State = .{ .library = true };
    try std.testing.expect(gestures.sample(held, 0).capture_input);
    try std.testing.expectEqual(Action.library, gestures.sample(.{}, 200 * ms).action);
    _ = gestures.sample(held, 300 * ms);
    try std.testing.expectEqual(Action.none, gestures.sample(held, 799 * ms).action);
    try std.testing.expectEqual(Action.quick_menu, gestures.sample(held, 800 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(held, 1500 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(.{}, 1600 * ms).action);
}
