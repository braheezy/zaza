//! PCM handoff from the emulator to the desktop audio callback.
const std = @import("std");
const zaza = @import("libzaza");
const Buffer = @This();

pub const default_priming_samples = 1100;
const capacity = 4096;
const no_cutoff = std.math.maxInt(u64);
const Stereo = [2]i16;
const Cursor = std.atomic.Value(u32);

frames: [capacity]Stereo = undefined,
published: Cursor = Cursor.init(0),
consumed: Cursor = Cursor.init(0),
// Only the audio callback advances consumed. It applies this cutoff after a restore.
discard_before: std.atomic.Value(u64) = .init(no_cutoff),
source_rate: std.atomic.Value(u32) = .init(zaza.sample_rate),
fraction: u32 = 0,
primed: bool = false,
// The silent benchmark can vary the startup and recovery threshold per stream.
priming_samples: u32 = default_priming_samples,
rate: u32,
channels: usize,
volume: std.atomic.Value(u8),
muted: std.atomic.Value(bool),

pub fn publish(self: *Buffer, bytes: []const u8) usize {
    std.debug.assert(bytes.len % 4 == 0);
    const head = self.published.load(.monotonic);
    const tail = self.consumed.load(.acquire);
    const count = @min(bytes.len / 4, capacity - (head -% tail));
    for (0..count) |i| {
        self.frames[(head +% @as(u32, @intCast(i))) % capacity] = .{
            std.mem.readInt(i16, bytes[i * 4 ..][0..2], .little),
            std.mem.readInt(i16, bytes[i * 4 + 2 ..][0..2], .little),
        };
    }
    self.published.store(head +% @as(u32, @intCast(count)), .release);
    return count;
}

pub fn setSourceRate(self: *Buffer, rate: u32) void {
    if (self.source_rate.load(.monotonic) == rate) return;
    self.discardQueued();
    self.source_rate.store(rate, .release);
}

pub fn discardQueued(self: *Buffer) void {
    self.discard_before.store(self.published.load(.acquire), .release);
}

pub fn render(user_data: ?*anyopaque, output: []u8) void {
    const self: *Buffer = @ptrCast(@alignCast(user_data.?));
    @memset(output, 0);
    const cutoff = self.discard_before.swap(no_cutoff, .acq_rel);
    var tail = self.consumed.load(.monotonic);
    if (cutoff != no_cutoff) {
        const cursor: u32 = @intCast(cutoff);
        if (cursor -% tail <= capacity) {
            tail = cursor;
            self.consumed.store(tail, .release);
        }
        self.primed = false;
        self.fraction = 0;
    }
    const source_rate = self.source_rate.load(.acquire);
    if (source_rate == 0) return;
    const head = self.published.load(.acquire);
    // Double speed publishes two emulated frames per producer tick.
    const target = if (source_rate > zaza.sample_rate) 2 * self.priming_samples else self.priming_samples;
    if (!self.primed and head -% tail < target) return;
    self.primed = true;
    // Consume muted audio on schedule so unmuting picks up at the current frame.
    const volume = if (self.muted.load(.monotonic)) 0 else self.volume.load(.monotonic);
    const frame_size = self.channels * 2;
    for (0..output.len / frame_size) |i| {
        const advance = (self.fraction + source_rate) / self.rate;
        if (head -% tail < @max(2, advance)) {
            self.primed = false;
            break;
        }
        const a = self.frames[tail % capacity];
        const b = self.frames[(tail +% 1) % capacity];
        var pair: Stereo = undefined;
        for (&pair, a, b) |*out, first, second| {
            const delta = @as(i64, second) - first;
            const sample = first + @divTrunc(delta * self.fraction, self.rate);
            out.* = @intCast(@divTrunc(sample * volume, 100));
        }
        const offset = i * frame_size;
        if (self.channels == 1) {
            const mono: i16 = @intCast(@divTrunc(@as(i32, pair[0]) + pair[1], 2));
            std.mem.writeInt(i16, output[offset..][0..2], mono, .little);
        } else {
            std.mem.writeInt(i16, output[offset..][0..2], pair[0], .little);
            std.mem.writeInt(i16, output[offset + 2 ..][0..2], pair[1], .little);
        }
        tail +%= advance;
        self.fraction = (self.fraction + source_rate) % self.rate;
    }
    self.consumed.store(tail, .release);
}
