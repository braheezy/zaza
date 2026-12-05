//! Resolve overlapping player shortcuts once per controller sample.
const std = @import("std");
const Layout = @import("controller_layout.zig");
const Button = @import("libzaza").input.Button;
const Gestures = @This();

mode: enum { play, rewind, wait_for_release } = .play,
save_started_ns: ?i96 = null,
load_down: bool = false,
direction: ?Action = null,
next_repeat_ns: i96 = 0,

pub const Action = enum { none, save, load, begin, older, newer, finish };
pub const Output = struct {
    action: Action = .none,
    fast: bool = false,
    capture_input: bool = false,
};

pub fn sample(self: *Gestures, state: Layout.State, now_ns: i96) Output {
    const load_pressed = state.load and !self.load_down;
    self.load_down = state.load;
    if (self.mode == .wait_for_release) {
        if (std.meta.eql(state, Layout.State{})) self.* = .{};
        return .{ .capture_input = true };
    }
    if (state.fast and state.save) {
        self.save_started_ns = null;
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
    if (state.save) {
        if (self.save_started_ns == null) self.save_started_ns = now_ns;
    } else if (self.save_started_ns) |started| {
        self.save_started_ns = null;
        if (now_ns - started >= 500 * std.time.ns_per_ms) return .{ .action = .save, .fast = state.fast };
    }
    return .{ .action = if (load_pressed and !state.save and !state.fast) .load else .none, .fast = state.fast };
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
    try std.testing.expectEqual(Action.none, gestures.sample(save, 1000 * ms).action);
    try std.testing.expectEqual(Action.save, gestures.sample(.{}, 1010 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(.{}, 1020 * ms).action);
    const load = layout.map(Layout.face(12));
    try std.testing.expectEqual(Action.load, gestures.sample(load, 1030 * ms).action);
    try std.testing.expectEqual(Action.none, gestures.sample(load, 1040 * ms).action);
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
