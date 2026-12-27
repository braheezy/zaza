//! Compare four D-pad trials with the same number of idle frames.
const std = @import("std");
const gba = @import("libzaza");
const Background = @import("graphics.zig").Background;
const Movement = @This();

const directions = [_][]const u8{ "none", "Up", "Down", "Left", "Right" };
pub const Request = struct {
    hold: u32,
    release: u32 = 0,

    pub fn parse(words: *std.mem.TokenIterator(u8, .any)) !Request {
        if (!std.mem.eql(u8, words.next() orelse "", "movement")) return error.UnknownProbe;
        const hold = try std.fmt.parseInt(u32, words.next() orelse return error.MissingFrameCount, 10);
        if (hold == 0) return error.InvalidFrameCount;
        var request: Request = .{ .hold = hold };
        if (words.next()) |extra| {
            if (!std.mem.startsWith(u8, extra, "release=")) return error.UnexpectedArgument;
            request.release = try std.fmt.parseInt(u32, extra["release=".len..], 10);
            if (request.release > std.math.maxInt(u32) - hold) return error.InvalidFrameCount;
        }
        if (words.next() != null) return error.UnexpectedArgument;
        return request;
    }

    pub fn sequences(self: Request, out: *std.Io.Writer) !void {
        for (directions, 0..) |name, i| {
            if (i != 0) try out.writeByte('|');
            try out.print("{d} {s}", .{ self.hold, name });
            if (self.release != 0) try out.print(", {d} none", .{self.release});
        }
    }
};

const Track = struct {
    first: u32 = 0,
    last_change: u32 = 0,
    pixels: i32 = 0,
    peak: i32 = 0,

    fn update(self: *Track, frame: u32, delta: i32) void {
        if (delta == self.pixels) return;
        if (self.first == 0) self.first = frame;
        self.last_change = frame;
        self.pixels = delta;
        if (@abs(delta) > @abs(self.peak)) self.peak = delta;
    }
};

const Trial = struct {
    // Positive displacement follows the pressed direction.
    tracks: [132]Track = @splat(.{}),

    fn observe(self: *Trial, index: usize, elapsed: u32, idle: *const gba.Emulator, trial: *const gba.Emulator) void {
        const horizontal = index >= 2;
        const sign: i32 = if (index % 2 == 0) -1 else 1;
        for (0..4) |id| {
            const a = Background.read(&idle.machine, @intCast(id)) orelse continue;
            const b = Background.read(&trial.machine, @intCast(id)) orelse continue;
            if (a.kind != .text or b.kind != .text or a.width_tiles != b.width_tiles or a.height_tiles != b.height_tiles or a.map_base != b.map_base) continue;
            const span: i32 = @intCast((if (horizontal) a.width_tiles else a.height_tiles) * 8);
            const raw = if (horizontal) @as(i32, b.scroll_x.?) - a.scroll_x.? else @as(i32, b.scroll_y.?) - a.scroll_y.?;
            const delta = @mod(raw + @divExact(span, 2), span) - @divExact(span, 2);
            self.tracks[id].update(elapsed, sign * delta);
        }
        if (idle.machine.bus.dispcnt & trial.machine.bus.dispcnt & 0x1000 == 0) return;
        for (0..128) |id| {
            const a = gba.Sprite.read(&idle.machine.bus.oam, id) orelse continue;
            const b = gba.Sprite.read(&trial.machine.bus.oam, id) orelse continue;
            if (a.width != b.width or a.height != b.height) continue;
            self.tracks[4 + id].update(elapsed, sign * (if (horizontal) b.x - a.x else b.y - a.y));
        }
    }
};

trials: [4]Trial = @splat(.{}),

pub fn run(self: *Movement, arena: std.mem.Allocator, results: anytype) !void {
    var elapsed: u32 = 0;
    for (results[0].sequence.steps, 0..) |step, part| {
        for (results) |*result| result.polls = try arena.alloc(u8, step.frames);
        for (0..step.frames) |i| {
            elapsed += 1;
            for (results, 0..) |*result, index| {
                try result.machine.runFrame(result.sequence.steps[part].buttons);
                const polled = result.machine.inputPolled();
                if (!polled) result.lag += 1;
                result.polls[i] = if (polled) '1' else '0';
                result.frame += 1;
                if (index != 0) self.trials[index - 1].observe(index - 1, elapsed, results[0].machine, result.machine);
            }
        }
    }
}

const Coordinate = struct {
    address: [8]u8,
    bytes: usize,
    axis: enum { x, y },
    idle: u16,
    minus: u16,
    plus: u16,

    pub fn jsonStringify(self: Coordinate, json: *std.json.Stringify) !void {
        try json.write(.{ .address = self.address[0..], .bytes = self.bytes, .axis = self.axis, .idle = self.idle, .minus = self.minus, .plus = self.plus });
    }
};

// Reject counters, button masks and values that respond to both axes.
fn coordinates(results: anytype, found: *std.ArrayList(Coordinate)) void {
    for ([_]gba.Emulator.WorkRam{ .ewram, .iwram }) |region| {
        var memory: [5][]const u8 = undefined;
        for (results, &memory) |result, *ram| ram.* = result.machine.workRam(region);
        inline for (.{ u8, u16 }) |T| {
            const size = @sizeOf(T);
            var offset: usize = 0;
            while (offset < memory[0].len) : (offset += size) {
                var values: [5]u16 = undefined;
                for (memory, &values) |ram, *v| v.* = std.mem.readInt(T, ram[offset..][0..size], .little);
                const idle, const up, const down, const left, const right = values;
                const x = up == idle and down == idle and left < idle and right > idle;
                const y = left == idle and right == idle and up < idle and down > idle;
                if (!x and !y) continue;
                const base: usize = if (region == .ewram) 0x02000000 else 0x03000000;
                var address: [8]u8 = undefined;
                _ = std.fmt.bufPrint(&address, "{x:0>8}", .{base + offset}) catch unreachable;
                found.appendAssumeCapacity(.{ .address = address, .bytes = size, .axis = if (x) .x else .y, .idle = idle, .minus = if (x) left else up, .plus = if (x) right else down });
                if (found.items.len == found.capacity) return;
            }
        }
    }
}

pub fn reply(self: *const Movement, out: *std.Io.Writer, frame: u64, results: anytype) !void {
    const Signal = struct { source: enum { scroll, sprite }, id: usize, motion: Track };
    const Report = struct { id: usize, direction: []const u8, signals: []const Signal, possible_block: bool };
    var storage: [4][8]Signal = undefined;
    var reports: [4]Report = undefined;
    for (&self.trials, 0..) |*trial, i| {
        var signals: std.ArrayList(Signal) = .initBuffer(&storage[i]);
        var possible_block = false;
        for (trial.tracks, self.trials[i ^ 1].tracks, 0..) |track, opposite, j| {
            if (track.first == 0 and opposite.pixels > 0) possible_block = true;
            if (track.first == 0 or signals.items.len == signals.capacity) continue;
            signals.appendAssumeCapacity(.{ .source = if (j < 4) .scroll else .sprite, .id = if (j < 4) j else j - 4, .motion = track });
        }
        reports[i] = .{ .id = i + 2, .direction = directions[i + 1], .signals = signals.items, .possible_block = possible_block and signals.items.len == 0 };
    }
    var matches: [16]Coordinate = undefined;
    var found: std.ArrayList(Coordinate) = .initBuffer(&matches);
    coordinates(results, &found);
    try out.print("ok {d} ", .{frame});
    try std.json.Stringify.value(.{ .idle = 1, .elapsed = results[0].frame - frame, .directions = reports, .coordinates = found.items }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}
