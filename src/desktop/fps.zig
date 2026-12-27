const std = @import("std");
const video = @import("libzaza").video;
const Counter = @This();

start_ns: ?i96 = null,
frames: u32 = 0,
tenths: ?u16 = null,
last_revision: u64 = 0,
last_change_ns: i96 = 0,
period_ns: ?i96 = null,
hitch_until_ns: i96 = 0,
hitch: bool = false,

pub fn observePacing(self: *Counter, now_ns: i96, revision: u64, period_ns: ?i96) void {
    if (period_ns == null or self.period_ns != period_ns) {
        self.period_ns = period_ns;
        self.last_revision = revision;
        self.last_change_ns = now_ns;
        self.hitch_until_ns = now_ns;
    } else {
        const period = period_ns.?;
        // Allow a double-length hold when native game and monitor rates drift apart.
        const long_hold = now_ns - self.last_change_ns >= @divTrunc(period * 5, 2);
        const skipped = revision -% self.last_revision > 1;
        if (long_hold or skipped) self.hitch_until_ns = now_ns + 200 * std.time.ns_per_ms;
        if (revision != self.last_revision) self.last_change_ns = now_ns;
        self.last_revision = revision;
    }
    self.hitch = now_ns < self.hitch_until_ns;
}

// Count distinct game frames submitted for display. Repeated host redraws
// still advance the measuring window, so a stalled producer reads zero.
pub fn tick(self: *Counter, now_ns: i96, new_frame: bool) void {
    const start = self.start_ns orelse {
        self.start_ns = now_ns;
        return;
    };
    self.frames += @intFromBool(new_frame);
    const elapsed = now_ns - start;
    if (elapsed < std.time.ns_per_s) return;
    self.tenths = @intCast(@min(9999, @divTrunc(@as(i96, self.frames) * 10 * std.time.ns_per_s + @divTrunc(elapsed, 2), elapsed)));
    self.start_ns = now_ns;
    self.frames = 0;
}

pub fn draw(self: Counter, pixels: *[video.height][video.width][4]u8) void {
    var buf: [16]u8 = undefined;
    const label = if (self.tenths) |n| std.fmt.bufPrint(&buf, "{d}.{d} FPS", .{ n / 10, n % 10 }) catch unreachable else "--.- FPS";
    const ink: [4]u8 = if (self.hitch) .{ 255, 186, 82, 255 } else .{ 255, 255, 255, 255 };
    drawLabelAt(pixels, label, video.width - 3 - label.len * 4, 2, .{ 0, 0, 0, 255 }, ink);
}

pub fn drawLabel(pixels: *[video.height][video.width][4]u8, label: []const u8, left: usize) void {
    drawLabelAt(pixels, label, left, 2, .{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 });
}

pub fn drawLabelAt(pixels: anytype, label: []const u8, left: usize, top: usize, background: @TypeOf(pixels[0][0]), ink: @TypeOf(pixels[0][0])) void {
    for (pixels[top..][0..7]) |*row| @memset(row[left - 1 .. left + label.len * 4], background);
    for (label, 0..) |c, i| {
        const glyph: u15 = switch (c) {
            '0' => 0b111_101_101_101_111,
            '1' => 0b010_110_010_010_111,
            '2' => 0b111_001_111_100_111,
            '3' => 0b111_001_111_001_111,
            '4' => 0b101_101_111_001_001,
            '5', 'S' => 0b111_100_111_001_111,
            '6' => 0b111_100_111_101_111,
            '7' => 0b111_001_010_010_010,
            '8' => 0b111_101_111_101_111,
            '9' => 0b111_101_111_001_111,
            'x' => 0b000_000_101_010_101,
            's' => 0b000_011_100_010_110,
            'W' => 0b101_101_111_111_101,
            'N' => 0b101_111_111_111_101,
            'A' => 0b010_101_111_101_101,
            'B' => 0b110_101_110_101_110,
            'C' => 0b011_100_100_100_011,
            'D' => 0b110_101_101_101_110,
            'E' => 0b111_100_110_100_111,
            'G' => 0b111_100_101_101_111,
            'M' => 0b101_111_111_101_101,
            'F' => 0b111_100_110_100_100,
            'I' => 0b111_010_010_010_111,
            'K' => 0b101_101_110_101_101,
            'L' => 0b100_100_100_100_111,
            'O' => 0b010_101_101_101_010,
            'P' => 0b110_101_110_100_100,
            'R' => 0b110_101_110_101_101,
            'Q' => 0b010_101_101_111_011,
            'T' => 0b111_010_010_010_010,
            'U' => 0b101_101_101_101_111,
            'V' => 0b101_101_101_101_010,
            'H' => 0b101_101_111_101_101,
            'J' => 0b111_001_001_101_010,
            'X' => 0b101_101_010_101_101,
            'Y' => 0b101_101_010_010_010,
            'Z' => 0b111_001_010_100_111,
            '/' => 0b001_001_010_100_100,
            '%' => 0b101_001_010_100_101,
            '!' => 0b010_010_010_000_010,
            '?' => 0b110_001_010_000_010,
            ':' => 0b000_010_000_010_000,
            '+' => 0b000_010_111_010_000,
            '&' => 0b010_101_010_101_011,
            39 => 0b010_010_000_000_000,
            '.' => 0b000_000_000_000_010,
            '-' => 0b000_000_111_000_000,
            else => 0,
        };
        for (0..15) |bit| {
            if (glyph & (@as(u15, 1) << @intCast(14 - bit)) != 0)
                pixels[top + 1 + bit / 3][left + i * 4 + bit % 3] = ink;
        }
    }
}

// A value snapshot crosses the render boundary. No pointers into rc_client
// survive an upload, cartridge switch or sign-out.
pub const Achievement = struct {
    kind: enum { unlock, progress, challenge, status },
    title: [47]u8 = @splat(0),
    detail: [47]u8 = @splat(0),
    percent: u8 = 0,

    pub fn label(out: *[47]u8, text: []const u8) void {
        var n: usize = 0;
        for (text, 0..) |byte, i| {
            if (byte & 0xc0 == 0x80) continue;
            // The overlay font has a period glyph but no Unicode ellipsis.
            if (n == out.len) {
                @memcpy(out[n - 3 ..], "...");
                break;
            }
            if (std.mem.startsWith(u8, text[i..], "…")) {
                const start = @min(n, out.len - 3);
                @memcpy(out[start..][0..3], "...");
                if (start != n) break;
                n += 3;
                continue;
            }
            out[n] = if (byte < 128) std.ascii.toUpper(byte) else '?';
            n += 1;
        }
    }

    pub fn draw(self: Achievement, pixels: *[video.height][video.width][4]u8, speed: bool, state: bool, fps: bool, capture: Capture) void {
        const title = std.mem.sliceTo(&self.title, 0);
        const detail = std.mem.sliceTo(&self.detail, 0);
        const left = 2;
        const right = left + 20 + 4 * @max(title.len, detail.len);
        var top: usize = if (speed) 11 else 2;
        if (state) top += 11;
        // Long titles can reach the counters in the opposite corner.
        if (right > video.width - 64) {
            var below: usize = if (fps) 11 else 2;
            if (capture.input != .idle) below += 9;
            if (capture.video != .idle) below += 9;
            top = @max(top, below);
        }
        const bg = [4]u8{ 28, 24, 42, 255 };
        const gold = [4]u8{ 255, 209, 104, 255 };
        const accent = if (self.kind == .unlock) gold else [4]u8{ 125, 235, 213, 255 };
        const icon: [9]u9 = switch (self.kind) {
            .unlock => .{ 0x07c, 0x1ff, 0x155, 0x0fe, 0x038, 0x010, 0x010, 0x038, 0x07c },
            .challenge => .{ 0x0fc, 0x0fe, 0x0ff, 0x0fe, 0x0fc, 0x080, 0x080, 0x080, 0x080 },
            .status, .progress => .{ 0x010, 0x038, 0x038, 0x1ff, 0x0fe, 0x07c, 0x07c, 0x0ee, 0x082 },
        };
        for (pixels[top..][0..19], 0..) |*row, y| {
            const inset: usize = if (y == 0 or y == 18) 2 else 0;
            @memset(row[left + inset .. right - inset], bg);
        }
        for (icon, 0..) |bits, y| {
            for (0..9) |x| {
                if (bits & (@as(u9, 256) >> @intCast(x)) != 0) pixels[top + 5 + y][left + 4 + x] = accent;
            }
        }
        drawLabelAt(pixels, detail, left + 16, top + 1, bg, accent);
        drawLabelAt(pixels, title, left + 16, top + 9, bg, .{ 255, 250, 240, 255 });
        if (self.kind == .progress) {
            const bar = pixels[top + 17][left + 16 .. right - 4];
            @memset(bar, .{ 71, 66, 82, 255 });
            @memset(bar[0 .. bar.len * self.percent / 100], accent);
        }
    }
};

pub const Capture = struct {
    input: Status = .idle,
    video: Status = .idle,

    pub const Status = enum { idle, active, saved, failed };
    pub const Indicator = struct {
        status: Status = .idle,
        deadline: ?i96 = null,

        pub fn set(self: *Indicator, status: Status) void {
            self.* = .{ .status = status };
        }

        pub fn visible(self: *Indicator, now: i96) Status {
            if (self.status == .saved or self.status == .failed) {
                const until = self.deadline orelse now + 2 * std.time.ns_per_s;
                if (now >= until) self.set(.idle) else self.deadline = until;
            }
            return self.status;
        }
    };

    pub fn draw(self: Capture, pixels: *[video.height][video.width][4]u8, fps: bool) void {
        var top: usize = if (fps) 11 else 2;
        inline for (.{ "input", "video" }) |kind| {
            const status = @field(self, kind);
            if (status != .idle) {
                const input = comptime std.mem.eql(u8, kind, "input");
                const subject = if (input) "INPUT " else "VIDEO ";
                const label = switch (status) {
                    .active => subject ++ "REC",
                    .saved => subject ++ "SAVED",
                    .failed => subject ++ "FAILED",
                    .idle => unreachable,
                };
                const left = video.width - 3 - label.len * 4;
                const panel = [4]u8{ 27, 24, 36, 255 };
                const ink = if (input) [4]u8{ 122, 238, 225, 255 } else [4]u8{ 255, 160, 154, 255 };
                const icon: [5]u5 = if (input) .{ 4, 4, 31, 4, 4 } else .{ 14, 31, 31, 31, 14 };
                for (pixels[top..][0..7]) |*row| @memset(row[left - 8 .. left], panel);
                drawLabelAt(pixels, label, left, top, panel, ink);
                for (icon, 0..) |bits, y| {
                    for (0..5) |x| {
                        if (bits & (@as(u5, 16) >> @intCast(x)) != 0) pixels[top + y + 1][left - 7 + x] = ink;
                    }
                }
                top += 9;
            }
        }
    }
};

test "capture indicators distinguish concurrent recordings and expire independently" {
    var input: Capture.Indicator = .{};
    var movie: Capture.Indicator = .{};
    input.set(.active);
    movie.set(.active);
    input.set(.saved);
    const second = std.time.ns_per_s;
    try std.testing.expectEqual(.saved, input.visible(5 * second));
    try std.testing.expectEqual(.idle, input.visible(7 * second));
    try std.testing.expectEqual(.active, movie.visible(7 * second));
    movie.set(.failed);
    try std.testing.expectEqual(.failed, movie.visible(9 * second));
    movie.set(.active);
    try std.testing.expectEqual(.active, movie.visible(12 * second));
    var pixels: [video.height][video.width][4]u8 = @splat(@splat(@splat(0)));
    (Capture{ .input = .active, .video = .active }).draw(&pixels, true);
    const left = video.width - 3 - "INPUT REC".len * 4;
    try std.testing.expectEqual([4]u8{ 122, 238, 225, 255 }, pixels[12][left - 5]);
    try std.testing.expectEqual([4]u8{ 255, 160, 154, 255 }, pixels[21][left - 5]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2][left][3]);
}

pub const StateNotice = struct {
    kind: enum { saved, loaded, deleted, diagnostic, stopped },
    // Zero is the quick slot. Named and imported states have no slot number.
    slot: ?usize = null,

    pub fn draw(self: StateNotice, pixels: *[video.height][video.width][4]u8, top: usize) void {
        var buf: [40]u8 = undefined;
        const verb = switch (self.kind) {
            .saved, .diagnostic => "SAVED",
            .loaded => "LOADED",
            .deleted => "DELETED",
            .stopped => "STOPPED",
        };
        var slot_buf: [25]u8 = undefined;
        const subject = if (self.slot) |slot| switch (slot) {
            0 => "QUICK",
            else => std.fmt.bufPrint(&slot_buf, "SLOT {d}", .{slot}) catch unreachable,
        } else if (self.kind == .diagnostic) "REPORT" else if (self.kind == .stopped) "GAME" else "STATE";
        const label = std.fmt.bufPrint(&buf, "{s} {s}", .{ subject, verb }) catch unreachable;
        const panel = [4]u8{ 35, 28, 48, 255 };
        const ink = [4]u8{ 255, 247, 229, 255 };
        const accent: [4]u8 = switch (self.kind) {
            .saved, .diagnostic => .{ 121, 238, 190, 255 },
            .loaded => .{ 255, 205, 114, 255 },
            .deleted, .stopped => .{ 251, 157, 186, 255 },
        };
        const icon: [5]u5 = switch (self.kind) {
            .saved, .diagnostic => .{ 0b00100, 0b00100, 0b10101, 0b01110, 0b00100 },
            .loaded => .{ 0b00100, 0b01110, 0b10101, 0b00100, 0b00100 },
            .stopped => .{ 14, 31, 27, 31, 14 },
            .deleted => .{ 0, 0, 0b11111, 0, 0 },
        };
        const text_left = 12;
        for (pixels[top..][0..9]) |*row| @memset(row[2 .. text_left + label.len * 4 + 1], panel);
        drawLabelAt(pixels, label, text_left, top + 1, panel, ink);
        for (icon, 0..) |bits, y| {
            for (0..5) |x| {
                if (bits & (@as(u5, 16) >> @intCast(x)) != 0) pixels[top + 2 + y][4 + x] = accent;
            }
        }
    }

    pub const Timer = struct {
        notice: ?StateNotice = null,
        until_ns: ?i96 = null,

        pub fn show(self: *Timer, notice: StateNotice) void {
            self.* = .{ .notice = notice };
        }

        pub fn visible(self: *Timer, now_ns: i96) ?StateNotice {
            const notice = self.notice orelse return null;
            // Start on the first player frame after any modal state manager closes.
            const deadline = self.until_ns orelse now_ns + 2 * std.time.ns_per_s;
            if (now_ns >= deadline) {
                self.* = .{};
                return null;
            }
            self.until_ns = deadline;
            return notice;
        }
    };
};

test "state notice replaces previous feedback and expires on the player clock" {
    var timer: StateNotice.Timer = .{};
    const saved: StateNotice = .{ .kind = .saved, .slot = 0 };
    const loaded: StateNotice = .{ .kind = .loaded, .slot = 3 };
    const second = std.time.ns_per_s;
    try std.testing.expect(timer.visible(0) == null);
    timer.show(saved);
    try std.testing.expectEqual(saved, timer.visible(10 * second).?);
    timer.show(loaded);
    try std.testing.expectEqual(loaded, timer.visible(11 * second).?);
    try std.testing.expectEqual(loaded, timer.visible(13 * second - 1).?);
    try std.testing.expect(timer.visible(13 * second) == null);
}

test "state notice keeps every glyph legible over light and dark game frames" {
    const black = [4]u8{ 0, 0, 0, 255 };
    const white = [4]u8{ 255, 255, 255, 255 };
    const ink = [4]u8{ 255, 247, 229, 255 };
    for ([_]StateNotice{
        .{ .kind = .saved, .slot = 0 }, .{ .kind = .loaded, .slot = 3 }, .{ .kind = .deleted },
    }, [_][]const u8{ "QUICK SAVED", "SLOT 3 LOADED", "STATE DELETED" }) |notice, label| {
        var dark: [video.height][video.width][4]u8 = @splat(@splat(black));
        var light: @TypeOf(dark) = @splat(@splat(white));
        notice.draw(&dark, 2);
        notice.draw(&light, 2);
        const right = 13 + label.len * 4;
        for (2..11) |y| {
            try std.testing.expectEqualSlices([4]u8, dark[y][2..right], light[y][2..right]);
            try std.testing.expectEqual(black, dark[y][right]);
        }
        for (label, 0..) |c, i| {
            const left = 12 + i * 4;
            var has_ink = false;
            for (dark[4..9]) |row| {
                for (row[left..][0..3]) |pixel| has_ink = has_ink or std.meta.eql(ink, pixel);
            }
            try std.testing.expectEqual(c != ' ', has_ink);
        }
    }
}

test "FPS counts game frames across repeated display refreshes" {
    var counter: Counter = .{};
    for (0..121) |i| counter.tick(@intCast(i * std.time.ns_per_s / 120), i % 2 == 0);
    try std.testing.expectEqual(@as(u16, 600), counter.tenths.?);
    counter.tick(2 * std.time.ns_per_s, false);
    try std.testing.expectEqual(@as(u16, 0), counter.tenths.?);
}

test "overlay draws the label in the top right of the presentation buffer" {
    const color = [4]u8{ 10, 20, 30, 255 };
    var pixels: [video.height][video.width][4]u8 = @splat(@splat(color));
    const counter: Counter = .{ .tenths = 597 };
    counter.draw(&pixels);
    const left = video.width - 3 - "59.7 FPS".len * 4;
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, pixels[2][left]);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, pixels[3][left]);
    try std.testing.expectEqual(color, pixels[9][left]);
    try std.testing.expectEqual(color, pixels[2][0]);
}

test "speed overlay draws each cycle label independently of FPS" {
    const Speed = @import("desktop_config.zig").Speed;
    const background = [4]u8{ 10, 20, 30, 255 };
    const white = [4]u8{ 255, 255, 255, 255 };
    for ([_]Speed{ .double, .fast, .normal }, [_][]const u8{ "2x", "4x", "1x" }) |speed, expected| {
        var pixels: [video.height][video.width][4]u8 = @splat(@splat(background));
        try std.testing.expectEqualStrings(expected, speed.label());
        drawLabel(&pixels, speed.label(), 3);
        try std.testing.expectEqual(white, pixels[5][7]); // Left stroke of the x.
        try std.testing.expectEqual(background, pixels[5][11]);
    }
}

pub const Meters = struct {
    peaks: [6]u8,
    muted: u6,

    pub fn draw(self: Meters, pixels: *[video.height][video.width][4]u8) void {
        const bg = [4]u8{ 18, 21, 27, 255 };
        const top = video.height - 13;
        for (pixels[top..][0..11]) |*row| @memset(row[2..100], bg);
        for ([_][]const u8{ "S1", "S2", "W", "N", "A", "B" }, 0..) |label, i| {
            const left = 4 + i * 16;
            const muted = self.muted & (@as(u6, 1) << @intCast(i)) != 0;
            const ink = if (muted) [4]u8{ 153, 153, 153, 255 } else [4]u8{ 98, 230, 167, 255 };
            drawLabelAt(pixels, label, left, top, bg, ink);
            const width = (@as(usize, self.peaks[i]) * 14 + 254) / 255;
            for (pixels[top + 7 ..][0..2]) |*row| {
                @memset(row[left..][0..14], .{ 53, 60, 66, 255 });
                @memset(row[left..][0..width], ink);
            }
        }
    }
};

test "FPS hitch cue tolerates ordinary repeats and resets on pause and speed changes" {
    var fps: Counter = .{};
    const ms = std.time.ns_per_ms;
    const period = @import("libzaza").frame_period_ns;
    fps.observePacing(0, 1, period);
    fps.observePacing(8 * ms, 1, period);
    fps.observePacing(33 * ms, 2, period);
    try std.testing.expect(!fps.hitch);
    fps.observePacing(50 * ms, 4, period);
    try std.testing.expect(fps.hitch);
    for (1..14) |i| fps.observePacing(@intCast((50 + 16 * i) * ms), i + 4, period);
    try std.testing.expect(!fps.hitch);
    fps.observePacing(310 * ms, 17, period);
    try std.testing.expect(fps.hitch);
    fps.observePacing(320 * ms, 17, null);
    fps.observePacing(900 * ms, 18, 2 * period);
    fps.observePacing(961 * ms, 19, 2 * period);
    try std.testing.expect(!fps.hitch);
}
