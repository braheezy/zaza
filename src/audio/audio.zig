const std = @import("std");
const Audio = @This();

pub const base: u32 = 0x0400_0060;
const end: u32 = 0x0400_00B0;
const wave_start = 0x30;
const fifo_start = 0x40;
const fifo_end = 0x48;
const master_enable = 0x80;

psg: @import("psg.zig") = .{},
master_enabled: bool = false,
direct_control: u16 = 0,
bias: u16 = 0x0200,
wave_ram: [2][16]u8 = @splat(@splat(0)),
fifos: [2]Fifo = @splat(.{}),

// Tracks the sample clock even when no host is collecting PCM.
sample_phase: u9 = 0,
capture: ?*Capture = null,
pub const sample_period = 512;
pub const sample_rate = (1 << 24) / sample_period;

pub const Capture = struct {
    writer: *std.Io.Writer,
    // Playback preference: square 1, square 2, wave, noise, FIFO A, FIFO B.
    muted_channels: u6 = 0,
    // Enabled by the desktop overlay for one presentation interval at a time.
    peaks: ?[6]u8 = null,
    bytes: u32 = 0,
    failure: ?error{ WriteFailed, WavTooLarge } = null,

    pub fn sample(self: *Capture, audio: *const Audio) void {
        if (self.failure != null) return;
        if (self.bytes > std.math.maxInt(u32) - 40) {
            self.failure = error.WavTooLarge;
            return;
        }
        const levels = audio.mixStereo(self.muted_channels, if (self.peaks) |*peaks| peaks else null);
        var pcm: [4]u8 = undefined;
        std.mem.writeInt(i16, pcm[0..2], levels[0], .little);
        std.mem.writeInt(i16, pcm[2..4], levels[1], .little);
        self.writer.writeAll(&pcm) catch {
            self.failure = error.WriteFailed;
            return;
        };
        self.bytes += 4;
    }
};

/// Mix left and right PCM from one snapshot of the PSG and Direct Sound channels.
fn mixStereo(self: *const Audio, muted: u6, peaks: ?*[6]u8) [2]i16 {
    if (!self.master_enabled or (muted == 0x3f and peaks == null)) return .{ 0, 0 };
    var levels = self.psg.mixStereo(@truncate(self.direct_control), &self.wave_ram, @truncate(~muted), peaks);
    for (self.fifos, 0..) |fifo, i| {
        const routes = (self.direct_control >> @intCast(8 + 4 * i)) & 3;
        if (routes == 0) continue;
        const full = self.direct_control & (@as(u16, 4) << @intCast(i)) != 0;
        const level = @as(i16, fifo.sample) * @as(i16, if (full) 2 else 1);
        if (peaks) |meters| {
            const amplitude = @abs(level) * 255 / 256;
            meters[4 + i] = @max(meters[4 + i], @as(u8, @intCast(amplitude)));
        }
        if (muted & (@as(u6, 16) << @intCast(i)) != 0) continue;
        if (routes & 2 != 0) levels[0] += level;
        if (routes & 1 != 0) levels[1] += level;
    }
    if (muted == 0x3f) return .{ 0, 0 };
    const bias: i16 = @intCast(self.bias & 0x3ff);
    for (&levels) |*level| level.* = (std.math.clamp(level.* + bias, 0, 1023) - 512) * 64;
    return levels;
}

const refill_threshold = 3 * @sizeOf(u32);

/// Number of overflows each timer can deliver before its routed FIFOs request DMA.
pub fn clocksBeforeRefill(self: *const Audio) [2]u8 {
    var clocks: [2]u8 = @splat(std.math.maxInt(u8));
    if (!self.master_enabled) return clocks;
    for (self.fifos, 0..) |fifo, i| {
        const control = self.direct_control >> @intCast(8 + i * 4);
        if (control & 3 == 0) continue;
        const timer: u1 = @truncate(control >> 2);
        // The output stage drains one byte per tick and takes four queued bytes at once.
        const remaining = if (fifo.count <= refill_threshold)
            0
        else
            @as(u8, fifo.output_bytes) + 1 + (fifo.count - refill_threshold - 1) / 4 * 4;
        clocks[timer] = @min(clocks[timer], remaining);
    }
    return clocks;
}

// Each selected timer clocks one signed PCM byte, independently of its IRQ enable.
pub fn clockFifos(self: *Audio, overflowed: u4) u2 {
    if (!self.master_enabled) return 0;
    var requests: u2 = 0;
    for (&self.fifos, 0..) |*fifo, i| {
        const control = self.direct_control >> @intCast(8 + i * 4);
        if (control & 3 == 0) continue;
        const timer: u1 = @truncate(control >> 2);
        if (overflowed & (@as(u4, 1) << timer) == 0) continue;
        // The refill decision sees queued words before the output stage takes one.
        if (fifo.count <= refill_threshold) requests |= @as(u2, 1) << @intCast(i);
        fifo.clock();
    }
    return requests;
}

const Fifo = struct {
    head: u5 = 0,
    sample: i8 = 0,
    bytes: [32]u8 = @splat(0),
    count: u8 = 0,

    output_word: u32 = 0,
    output_bytes: u3 = 0,

    fn clock(self: *Fifo) void {
        if (self.output_bytes == 0) {
            self.output_bytes = @intCast(@min(self.count, @sizeOf(u32)));
            for (0..self.output_bytes) |i| {
                self.output_word |= @as(u32, self.bytes[self.head]) << @intCast(i * 8);
                self.head +%= 1;
            }
            self.count -= self.output_bytes;
        }
        if (self.output_bytes != 0) {
            self.sample = @bitCast(@as(u8, @truncate(self.output_word)));
            self.output_word >>= 8;
            self.output_bytes -= 1;
        }
    }

    fn push(self: *Fifo, comptime T: type, offset: u2, value: T) void {
        std.debug.assert(@as(usize, offset) + @sizeOf(T) <= @sizeOf(u32));
        const tail = self.head +% @as(u5, @truncate(self.count));
        // Every register write advances a word, even if only some lanes
        // change. Unwritten lanes retain the contents of this ring slot.
        for (0..@sizeOf(T)) |lane| {
            self.bytes[tail +% @as(u5, @intCast(@as(usize, offset) + lane))] = @truncate(value >> @intCast(lane * 8));
        }
        self.count += @sizeOf(u32);
        // The eight-slot ring has seven usable words. When the write pointer
        // catches the read pointer, the queue becomes empty. The separately
        // playing word continues to drain.
        if (self.count >= self.bytes.len) {
            self.head = tail +% @sizeOf(u32);
            self.count = 0;
        }
    }
};

pub fn contains(address: u32) bool {
    return address >= base and address < end;
}

pub fn read(self: *const Audio, comptime T: type, address: u32) T {
    std.debug.assert(contains(address));
    std.debug.assert(address + @sizeOf(T) <= end);
    var result: T = 0;
    for (0..@sizeOf(T)) |index| {
        const offset = address - base + @as(u32, @intCast(index));
        const byte = self.readByte(offset);
        result |= @as(T, byte) << @intCast(index * 8);
    }
    return result;
}

fn readByte(self: *const Audio, offset: u32) u8 {
    const halfword: u16 = switch (offset) {
        0...0x21 => self.psg.read(offset),
        0x22...0x23 => self.direct_control,
        0x24...0x25 => if (self.master_enabled) master_enable | @as(u16, self.psg.active) else 0,
        0x28...0x29 => self.bias,
        wave_start...fifo_start - 1 => return self.wave_ram[self.cpuWaveBank()][offset - wave_start],
        fifo_start...fifo_end - 1 => @panic("sound FIFO read needs open bus"),
        else => 0, // Open-bus behavior for unused I/O is not modeled.
    };
    return @truncate(halfword >> @intCast((offset & 1) * 8));
}

pub fn write(self: *Audio, comptime T: type, address: u32, value: T) void {
    std.debug.assert(contains(address));
    std.debug.assert(address + @sizeOf(T) <= end);
    const start = address - base;
    if (start >= fifo_start and start < fifo_end) {
        self.fifos[(start - fifo_start) / 4].push(T, @truncate(start), value);
        return;
    }
    for (0..@sizeOf(T)) |index| {
        const offset = start + @as(u32, @intCast(index));
        self.writeByte(offset, @truncate(value >> @intCast(index * 8)));
    }
}

fn writeByte(self: *Audio, offset: u32, byte: u8) void {
    switch (offset) {
        0...0x21 => if (self.master_enabled) self.psg.write(offset, byte),
        0x22...0x23 => {
            if (offset == 0x23) {
                if (byte & 0x08 != 0) self.fifos[0] = .{};
                if (byte & 0x80 != 0) self.fifos[1] = .{};
            }
            self.direct_control = mergeByte(self.direct_control, offset, byte) & 0x770F;
        },
        0x24 => {
            self.master_enabled = byte & master_enable != 0;
            if (!self.master_enabled) {
                self.psg = .{};
            }
        },
        0x28...0x29 => self.bias = mergeByte(self.bias, offset, byte) & 0xC3FE,
        wave_start...fifo_start - 1 => self.wave_ram[self.cpuWaveBank()][offset - wave_start] = byte,
        else => {}, // The BIOS clears unused lanes with word stores.
    }
}

fn cpuWaveBank(self: *const Audio) usize {
    // The CPU accesses the bank opposite the one selected for playback.
    return self.psg.waveBank() ^ 1;
}

fn mergeByte(previous: u16, offset: u32, byte: u8) u16 {
    const shift: u4 = @intCast((offset & 1) * 8);
    return (previous & ~(@as(u16, 0xFF) << shift)) | (@as(u16, byte) << shift);
}

test "PSG trigger and master reset respect register read and write masks" {
    var audio: Audio = .{};
    audio.write(u16, base + 2, 0xF0FF);
    audio.write(u8, base + 0x24, 0xFF);
    try std.testing.expectEqual(@as(u16, 0), audio.read(u16, base + 2));
    audio.write(u32, base, 0xF0FF_FFFF);
    try std.testing.expectEqual(@as(u32, 0xF0C0_007F), audio.read(u32, base));
    audio.write(u16, base + 4, 0xFFFF);
    try std.testing.expectEqual(@as(u16, 0x4000), audio.read(u16, base + 4));
    try std.testing.expectEqual(@as(u8, 0x81), audio.read(u8, base + 0x24));
    audio.write(u8, base + 3, 0);
    try std.testing.expectEqual(@as(u8, 0x80), audio.read(u8, base + 0x24));

    audio.write(u32, base + 0x20, 0x770F_FFFF);
    audio.write(u16, base + 0x28, 0xFFFF);
    audio.write(u8, base + 0x24, 0);
    try std.testing.expectEqual(@as(u32, 0x770F_0000), audio.read(u32, base + 0x20));
    try std.testing.expectEqual(@as(u16, 0xC3FE), audio.read(u16, base + 0x28));
}

test "wave bank selection and FIFO reset affect only their own storage" {
    var audio: Audio = .{};
    audio.write(u32, base + wave_start, 0x4433_2211);
    audio.write(u8, base + 0x24, master_enable);
    audio.write(u8, base + 0x10, 0x40);
    audio.write(u16, base + wave_start + 2, 0xAABB);
    try std.testing.expectEqual(@as(u32, 0xAABB_0000), audio.read(u32, base + wave_start));
    audio.write(u8, base + 0x24, 0);
    try std.testing.expectEqual(@as(u32, 0x4433_2211), audio.read(u32, base + wave_start));

    audio.write(u32, base + fifo_start, 0x1234_5678);
    audio.write(u32, base + fifo_start + 4, 0x89AB_CDEF);
    audio.write(u8, base + 0x23, 0x08);
    try std.testing.expectEqual(@as(u8, 0), audio.fifos[0].count);
    try std.testing.expectEqual(@as(u8, 4), audio.fifos[1].count);
    try std.testing.expectEqual(@as(u32, 0x89AB_CDEF), std.mem.readInt(u32, audio.fifos[1].bytes[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0), audio.read(u8, base + 0x23));
}

test "square duty cycles and PSG stereo gains are independent" {
    for ([_]u8{ 1, 2, 4, 6 }, 0..) |high_steps, duty| {
        var audio: Audio = .{};
        audio.write(u8, base + 0x24, 0x80);
        audio.write(u16, base + 0x20, 0x1273); // Square 1 left, square 2 right.
        audio.write(u16, base + 0x22, 2);
        audio.write(u16, base + 2, 0xF000 | @as(u16, @intCast(duty << 6)));
        audio.write(u16, base + 4, 0x87FF);
        audio.write(u16, base + 8, 0x7080);
        audio.write(u16, base + 12, 0x87FF);
        var left_high: u8 = 0;
        var right_high: u8 = 0;
        for (0..8) |_| {
            const left, const right = audio.mixStereo(0, null);
            try std.testing.expect(left == 0 or left == 15 * 8 * 64);
            try std.testing.expect(right == 0 or right == 7 * 4 * 64);
            left_high += @intFromBool(left != 0);
            right_high += @intFromBool(right != 0);
            audio.psg.advance(16);
        }
        try std.testing.expectEqual(high_steps, left_high);
        try std.testing.expectEqual(@as(u8, 4), right_high);
    }
}

test "PSG frame sequencer clocks length, sweep overflow and envelopes" {
    var audio: Audio = .{};
    audio.write(u8, base + 0x24, 0x80);
    audio.write(u16, base, 0x11); // Add half the shadow frequency every sweep tick.
    audio.write(u16, base + 2, 0xF080);
    audio.write(u16, base + 4, 0x8400); // 1024 -> 1536 -> next calculation overflows.
    audio.write(u16, base + 8, 0xF13F); // One length tick.
    audio.write(u16, base + 12, 0xC000);
    audio.write(u16, base + 24, 0x2900); // Noise envelope starts at 2 and rises.
    audio.write(u16, base + 28, 0x8000);

    audio.psg.advance(32767);
    try std.testing.expectEqual(@as(u8, 0x8B), audio.read(u8, base + 0x24));
    audio.psg.advance(1);
    try std.testing.expectEqual(@as(u8, 0x89), audio.read(u8, base + 0x24));
    audio.psg.advance(2 * 32768);
    try std.testing.expectEqual(@as(u16, 1536), audio.psg.sweep_shadow);
    try std.testing.expectEqual(@as(u8, 0x88), audio.read(u8, base + 0x24));
    audio.psg.advance(5 * 32768 - 1);
    try std.testing.expectEqual(@as(u4, 2), audio.psg.volume[3]);
    audio.psg.advance(1);
    try std.testing.expectEqual(@as(u4, 3), audio.psg.volume[3]);
}

test "wave RAM plays high nibble first and exchanges CPU and playback banks in 64-sample mode" {
    var audio: Audio = .{};
    audio.write(u8, base + 0x24, 0x80);
    audio.write(u8, base + 0x30, 0x62); // Bank 1
    audio.write(u8, base + 0x10, 0x40);
    audio.write(u8, base + 0x30, 0xC4); // Bank 0
    audio.write(u8, base + 0x10, 0xA0);
    audio.write(u16, base + 0x12, 0x2000);
    audio.write(u16, base + 0x14, 0x87FF);
    audio.write(u16, base + 0x20, 0x4000);
    audio.write(u8, base + 0x22, 2);
    try std.testing.expectEqual(@as(i16, 12 * 64), audio.mixStereo(0, null)[0]);
    audio.psg.advance(8);
    try std.testing.expectEqual(@as(i16, 4 * 64), audio.mixStereo(0, null)[0]);
    audio.psg.advance(31 * 8);
    try std.testing.expectEqual(@as(u8, 0xC4), audio.read(u8, base + 0x30));
    try std.testing.expectEqual(@as(i16, 6 * 64), audio.mixStereo(0, null)[0]);
    audio.write(u8, base + 0x13, 0x80); // Forced 75% volume.
    try std.testing.expectEqual(@as(i16, 4 * 64), audio.mixStereo(0, null)[0]);
    audio.write(u8, base + 0x10, 0);
    try std.testing.expectEqual(@as(i16, 0), audio.mixStereo(0, null)[0]);
}

test "noise feedback repeats at 127 or 32767 clocks and retrigger reseeds it" {
    for ([_]u8{ 0, 8 }, [_]usize{ 32767, 127 }) |width, period| {
        var audio: Audio = .{};
        audio.write(u8, base + 0x24, 0x80);
        audio.write(u16, base + 24, 0xF000);
        audio.write(u16, base + 28, 0x8000 | @as(u16, width));
        const mask: u15 = if (width == 0) 0x7FFF else 0x7F;
        for (1..period) |_| {
            audio.psg.advance(32);
            try std.testing.expect(audio.psg.lfsr & mask != mask);
        }
        audio.psg.advance(32);
        try std.testing.expectEqual(mask, audio.psg.lfsr & mask);
        audio.psg.advance(96);
        audio.write(u8, base + 29, 0x80);
        try std.testing.expectEqual(@as(u15, 0x7FFF), audio.psg.lfsr);
    }
}

test "noise batches retain every feedback bit across width changes" {
    var audio: Audio = .{};
    audio.write(u8, base + 0x24, 0x80);
    audio.write(u16, base + 24, 0xF000);
    audio.write(u16, base + 28, 0x8000);
    var expected: u15 = 0x7FFF;
    for ([_]u8{ 0, 8, 0 }) |width| {
        audio.write(u8, base + 28, width);
        for ([_]u32{ 1, 13, 14, 15, 27, 28, 29, 32, 1025 }) |clocks| {
            for (0..clocks) |_| {
                const feedback = (expected ^ (expected >> 1)) & 1;
                expected = (expected >> 1) | (feedback << 14);
                if (width == 8) expected = (expected & ~@as(u15, 64)) | (feedback << 6);
            }
            audio.psg.advance(32 * clocks - 1);
            audio.psg.advance(1);
            try std.testing.expectEqual(expected, audio.psg.lfsr);
        }
    }
}

test "Direct Sound requests DMA before fetching the next output word" {
    var audio: Audio = .{ .master_enabled = true, .direct_control = 0x0300 };
    const fifo_address = base + fifo_start;
    for (0..35) |tick| {
        const request = audio.clockFifos(1);
        const refill = tick == 0 or tick == 2 or tick == 18 or tick == 34;
        try std.testing.expectEqual(@intFromBool(refill), request);
        if (refill) {
            const start: u8 = switch (tick) {
                0 => 1,
                2 => 17,
                18 => 33,
                34 => 49,
                else => unreachable,
            };
            for (0..4) |word| {
                var value: u32 = 0;
                for (0..4) |lane| {
                    const sample = start + @as(u8, @intCast(word * 4 + lane));
                    value |= @as(u32, sample) << @intCast(lane * 8);
                }
                audio.write(u32, fifo_address, value);
            }
        }
        try std.testing.expectEqual(@as(i8, @intCast(tick)), audio.fifos[0].sample);
    }
}

test "Direct Sound partial register writes reuse lanes in successive ring slots" {
    const address = base + fifo_start;
    for (0..2) |channel| {
        const fifo_address = address + @as(u32, @intCast(channel * 4));
        var audio: Audio = .{ .master_enabled = true, .direct_control = if (channel == 0) 0x0300 else 0x3000 };
        const fifo = &audio.fifos[channel];
        // Cycle through all eight physical slots without overflowing the queue.
        for (0..8) |_| {
            audio.write(u32, fifo_address, 0x4433_2211);
            for (0..4) |_| _ = audio.clockFifos(1);
        }
        audio.write(u8, fifo_address, 0x55);
        audio.write(u8, fifo_address + 1, 0x66);
        audio.write(u8, fifo_address + 2, 0x77);
        audio.write(u8, fifo_address + 3, 0x08);
        audio.write(u16, fifo_address, 0x0a09);
        audio.write(u16, fifo_address + 2, 0x0c0b);
        audio.write(u32, fifo_address, 0x100f_0e0d);
        try std.testing.expectEqual(@as(u8, 28), fifo.count);
        const expected = [_]u8{
            0x55, 0x22, 0x33, 0x44,
            0x11, 0x66, 0x33, 0x44,
            0x11, 0x22, 0x77, 0x44,
            0x11, 0x22, 0x33, 0x08,
            0x09, 0x0a, 0x33, 0x44,
            0x11, 0x22, 0x0b, 0x0c,
            0x0d, 0x0e, 0x0f, 0x10,
        };
        for (expected, 0..) |sample, tick| {
            const request = audio.clockFifos(1);
            try std.testing.expectEqual(if (tick >= 13) @as(u2, 1) << @intCast(channel) else 0, request);
            try std.testing.expectEqual(@as(i8, @bitCast(sample)), fifo.sample);
        }
        try std.testing.expectEqual(@as(u8, 0), fifo.count);
    }
}

test "Direct Sound overflow empties queued words while the output word drains" {
    const address = base + fifo_start;
    var audio: Audio = .{ .master_enabled = true, .direct_control = 0x0300 };
    audio.write(u32, address, 0x0403_0201);
    _ = audio.clockFifos(1);
    for (0..7) |_| audio.write(u32, address, 0x8877_6655);
    try std.testing.expectEqual(@as(u8, 28), audio.fifos[0].count);
    audio.write(u16, address + 2, 0x1234);
    try std.testing.expectEqual(@as(u8, 0), audio.fifos[0].count);
    try std.testing.expectEqual(@as(u8, 3), audio.fifos[0].output_bytes);
    for (2..5) |sample| {
        try std.testing.expectEqual(@as(u2, 1), audio.clockFifos(1));
        try std.testing.expectEqual(@as(i8, @intCast(sample)), audio.fifos[0].sample);
    }
    // The next write wraps to the first discarded slot, preserving its lanes.
    audio.write(u8, address, 0x09);
    for ([_]u8{ 0x09, 0x66, 0x77, 0x88 }) |sample| {
        _ = audio.clockFifos(1);
        try std.testing.expectEqual(@as(i8, @bitCast(sample)), audio.fifos[0].sample);
    }
}

test "channel muting removes only the selected contribution from captured stereo PCM" {
    var audio: Audio = .{ .master_enabled = true, .direct_control = 0x3302 };
    audio.psg.active = 15;
    audio.psg.regs[16] = 0xff00;
    audio.psg.square_phase = .{ 7, 7 };
    audio.psg.volume = .{ 1, 2, 0, 4 };
    audio.psg.regs[9] = 1 << 13;
    audio.wave_ram[0][0] = 0x30;
    audio.psg.lfsr = 0;
    audio.fifos[0].sample = 5;
    audio.fifos[1].sample = -6;
    const original = audio;
    var buffer: [4]u8 = undefined;
    for (0..64) |mask| {
        var writer = std.Io.Writer.fixed(&buffer);
        var capture: Capture = .{ .writer = &writer, .muted_channels = @intCast(mask) };
        capture.sample(&audio);
        var expected: i16 = 0;
        for ([_]i16{ 1, 2, 3, 4, 5, -6 }, 0..) |level, i| {
            if (mask & (@as(usize, 1) << @intCast(i)) == 0) expected += level * 64;
        }
        try std.testing.expectEqual(expected, std.mem.readInt(i16, buffer[0..2], .little));
        try std.testing.expectEqual(expected, std.mem.readInt(i16, buffer[2..4], .little));
    }
    try std.testing.expectEqualDeep(original, audio);
}

test "channel meters retain routed pre-mute peaks without changing captured audio" {
    var audio: Audio = .{ .master_enabled = true, .direct_control = 0x2106 };
    audio.psg.active = 15;
    audio.psg.regs[16] = 0xf070;
    audio.psg.square_phase = .{ 7, 7 };
    audio.psg.volume = .{ 15, 5, 0, 10 };
    audio.psg.regs[9] = 1 << 13;
    audio.wave_ram[0][0] = 0x30;
    audio.psg.lfsr = 0;
    audio.fifos[0].sample = -128;
    audio.fifos[1].sample = 64;
    var buf: [8]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var capture: Capture = .{ .writer = &writer, .muted_channels = 63, .peaks = @splat(0) };
    capture.sample(&audio);
    try std.testing.expectEqual([6]u8{ 255, 85, 51, 170, 255, 63 }, capture.peaks.?);
    audio.direct_control = 0;
    audio.psg.regs[16] = 0;
    capture.sample(&audio);
    try std.testing.expectEqual([6]u8{ 255, 85, 51, 170, 255, 63 }, capture.peaks.?);
    try std.testing.expectEqual([_]u8{0} ** 8, buf);
    capture.peaks = @splat(0);
    _ = audio.mixStereo(0, &capture.peaks.?);
    try std.testing.expectEqual([_]u8{0} ** 6, capture.peaks.?);
}

test "predicted quiet FIFO clocks end immediately before the first refill request" {
    for (0..33) |queued| {
        for (0..4) |output| {
            for (0..2) |timer| {
                const select: u16 = @intCast(timer << 10);
                const overflow: u4 = @as(u4, 1) << @intCast(timer);
                var audio: Audio = .{ .master_enabled = true, .direct_control = 0x0100 | select };
                audio.fifos[0].count = @intCast(queued);
                audio.fifos[0].output_bytes = @intCast(output);
                const quiet = audio.clocksBeforeRefill();
                try std.testing.expectEqual(std.math.maxInt(u8), quiet[1 - timer]);
                for (0..quiet[timer]) |_| try std.testing.expectEqual(0, audio.clockFifos(overflow));
                try std.testing.expectEqual(1, audio.clockFifos(overflow));
            }
        }
    }
}
