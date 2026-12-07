//! Scheduling policy for a single desktop player.
const std = @import("std");

pub const Redraw = struct {
    was_visible: bool = false,
    next_meter_ns: i96 = 0,

    pub fn needed(self: *Redraw, now: i96, visible: bool, changed: bool, sample_fps: bool) bool {
        const exposed = visible and !self.was_visible;
        self.was_visible = visible;
        if (!visible) return false;
        if (!exposed and !changed and !(sample_fps and now >= self.next_meter_ns)) return false;
        self.next_meter_ns = now + std.time.ns_per_s;
        return true;
    }
};

pub const Audio = struct {
    suspended: bool = false,
    idle_since: ?i96 = null,
    retry_after: i96 = 0,

    pub fn desired(self: *Audio, now: i96, produced: bool) ?bool {
        if (produced) self.idle_since = null else if (self.idle_since == null) {
            self.idle_since = now;
        }
        // Drain queued PCM and avoid cycling the device during brief gaps.
        const should_pause = if (self.idle_since) |start| now - start >= 250 * std.time.ns_per_ms else false;
        if (should_pause == self.suspended or now < self.retry_after) return null;
        return should_pause;
    }
};

test "idle redraw sleeps until exposure, a visible change, or a pending FPS update" {
    var redraw: Redraw = .{};
    const s = std.time.ns_per_s;
    try std.testing.expect(redraw.needed(0, true, false, false));
    try std.testing.expect(!redraw.needed(s / 2, true, false, true));
    try std.testing.expect(redraw.needed(s, true, false, true));
    try std.testing.expect(!redraw.needed(2 * s, true, false, false));
    try std.testing.expect(redraw.needed(2 * s, true, true, false));
    try std.testing.expect(!redraw.needed(3 * s, false, true, true));
    try std.testing.expect(redraw.needed(4 * s, true, false, false));
}

test "idle audio drains then parks once and resumes on the next audio block" {
    var audio: Audio = .{};
    const ms = std.time.ns_per_ms;
    try std.testing.expectEqual(null, audio.desired(0, false));
    try std.testing.expectEqual(null, audio.desired(200 * ms, true));
    try std.testing.expectEqual(null, audio.desired(210 * ms, false));
    try std.testing.expectEqual(true, audio.desired(460 * ms, false).?);
    audio.suspended = true;
    try std.testing.expectEqual(null, audio.desired(900 * ms, false));
    try std.testing.expectEqual(false, audio.desired(901 * ms, true).?);
}
