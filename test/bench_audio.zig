//! Drive the desktop PCM queue and render callback on a deterministic virtual clock.
const std = @import("std");
const zaza = @import("libzaza");
const Buffer = @import("playback_buffer");

const source_rate = zaza.sample_rate;
const cpu_hz = 1 << 24;
const callback_frames = 256;
const duration_s = 4;
const ns_per_s = std.time.ns_per_s;
const rates = [_]u32{ 44_100, 48_000 };
const Stereo = [4]u8;

pub fn main(init: std.process.Init) !void {
    defer zaza.releaseThreadCache();
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    const two_frame = args.len == 1 and std.mem.eql(u8, args[0], "--two-frame");
    const low = args.len == 1 and std.mem.eql(u8, args[0], "--low");
    const high = args.len == 1 and std.mem.eql(u8, args[0], "--high");
    if (args.len != 0 and !two_frame and !low and !high) {
        std.debug.print("Usage: zig build bench-audio [-- --low|--high|--two-frame]\n", .{});
        return error.InvalidArguments;
    }
    var storage: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &storage);
    const out = &stdout.interface;
    try out.print("Silent desktop playback | {d} Hz source | {d}-frame callbacks | {d} s virtual time\n", .{
        source_rate, callback_frames, duration_s,
    });
    const priming_samples: u32 = if (two_frame)
        2 * zaza.cycles_per_frame * source_rate / cpu_hz
    else if (low)
        Buffer.Latency.low.samples()
    else if (high)
        Buffer.Latency.high.samples()
    else
        Buffer.default_priming_samples;
    try out.print("Startup and recovery threshold: {d} source samples\n", .{priming_samples});
    try out.writeAll("Hz     schedule       first audio ms   queue p50/p95/max ms   gaps   gap ms   source frames dropped\n");
    for (rates) |rate| {
        for (std.enums.values(Schedule)) |schedule| {
            try measureQueue(init.gpa, out, rate, schedule, priming_samples);
        }
    }
    try out.writeAll("\nFundamental gain (dB relative to input, one second per tone)\n");
    try out.writeAll("Output Hz       1 kHz       8 kHz      12 kHz\n");
    for ([_]u32{ source_rate, rates[0], rates[1] }) |rate| {
        try out.print("{d:9}", .{rate});
        for ([_]u32{ 1000, 8000, 12000 }) |frequency| {
            const db = try toneGain(rate, frequency);
            if (!(@abs(db) <= 0.1)) return error.ExcessiveGainError;
            try out.print("  {d:10.3}", .{db});
        }
        try out.writeByte('\n');
    }
    try out.flush();
}

fn buffer(rate: u32) Buffer {
    return .{ .rate = rate, .channels = 2, .volume = .init(100), .muted = .init(false) };
}

const Schedule = enum {
    steady,
    stall_20ms,
    stall_80ms,

    fn publishTime(self: Schedule, frame: u64) u64 {
        const elapsed = frame * zaza.cycles_per_frame * ns_per_s / cpu_hz;
        if (frame < 120) return elapsed;
        const stall_ms: u64 = switch (self) {
            .steady => 0,
            .stall_20ms => 20,
            .stall_80ms => 80,
        };
        return elapsed + stall_ms * std.time.ns_per_ms;
    }
};

fn measureQueue(a: std.mem.Allocator, out: *std.Io.Writer, rate: u32, schedule: Schedule, priming_samples: u32) !void {
    var playback = buffer(rate);
    playback.priming_samples.store(priming_samples, .monotonic);
    const marker: Stereo = .{ 0x20, 0x4e, 0xe0, 0xb1 }; // +20000 left, -20000 right.
    const max_batch = (source_rate * zaza.cycles_per_frame + cpu_hz - 1) / cpu_hz;
    const input = [_]Stereo{marker} ** max_batch;
    var output: [callback_frames]Stereo = undefined;

    // Indexed by the real ring's absolute cursor. Replace each publication time
    // with its residence time when the callback retires that source frame.
    const ages = try a.alloc(u64, source_rate * duration_s);
    defer a.free(ages);
    var frame: u64 = 1;
    var generated: u64 = 0;
    var dropped: usize = 0;
    var first_audio_ns: ?u64 = null;
    var gaps: u32 = 0;
    var gap_frames: u32 = 0;
    var in_gap = false;
    var output_index: u64 = 0;
    while (output_index < rate * duration_s) {
        const now = output_index * ns_per_s / rate;
        while (schedule.publishTime(frame) <= now) : (frame += 1) {
            const total = frame * zaza.cycles_per_frame * source_rate / cpu_hz;
            const count: usize = @intCast(total - generated);
            generated = total;
            const head = playback.published.load(.monotonic);
            const accepted = playback.publish(std.mem.sliceAsBytes(input[0..count]));
            @memset(ages[head..][0..accepted], schedule.publishTime(frame));
            dropped += count - accepted;
        }

        const count: usize = @intCast(@min(callback_frames, rate * duration_s - output_index));
        const tail = playback.consumed.load(.monotonic);
        Buffer.render(&playback, std.mem.sliceAsBytes(output[0..count]));
        for (ages[tail..playback.consumed.load(.monotonic)]) |*stamp| stamp.* = now - stamp.*;
        for (output[0..count], 0..) |pair, i| {
            if (std.mem.eql(u8, &pair, &marker)) {
                if (first_audio_ns == null) first_audio_ns = (output_index + i) * ns_per_s / rate;
                in_gap = false;
            } else if (std.mem.eql(u8, &pair, &.{ 0, 0, 0, 0 })) {
                if (first_audio_ns == null) continue;
                if (!in_gap) gaps += 1;
                in_gap = true;
                gap_frames += 1;
            } else return error.UnexpectedStereoOutput;
        }
        output_index += count;
    }

    const measured = ages[0..playback.consumed.load(.monotonic)];
    if (first_audio_ns == null or measured.len == 0) return error.NoAudioRendered;
    std.mem.sort(u64, measured, {}, std.sort.asc(u64));
    try out.print("{d:5}  {s:12}  {d:8.2}      {d:6.2}/{d:5.2}/{d:5.2}    {d:3}  {d:7.2}   {d}\n", .{
        rate,
        @tagName(schedule),
        ms(first_audio_ns.?),
        ms(measured[(measured.len - 1) / 2]),
        ms(measured[(measured.len * 95 - 1) / 100]),
        ms(measured[measured.len - 1]),
        gaps,
        ms(@as(u64, gap_frames) * ns_per_s / rate),
        dropped,
    });
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn angle(index: u32, frequency: u32, rate: u32) f64 {
    const phase = @as(u64, index) * frequency % rate;
    return std.math.tau * @as(f64, @floatFromInt(phase)) / @as(f64, @floatFromInt(rate));
}

fn toneGain(rate: u32, frequency: u32) !f64 {
    const amplitude = 24576;
    var playback = buffer(rate);
    var source_index: u32 = 0;
    var output_index: u32 = 0;
    var sine: f64 = 0;
    var cosine: f64 = 0;
    while (output_index < rate) {
        // Keep enough real PCM queued to isolate the filter from startup and underruns.
        if (source_index - playback.consumed.load(.monotonic) < 2048) {
            var input: [2048]Stereo = undefined;
            for (&input) |*pair| {
                const sample: i16 = @intFromFloat(@round(amplitude * @sin(angle(source_index, frequency, source_rate))));
                std.mem.writeInt(i16, pair[0..2], sample, .little);
                std.mem.writeInt(i16, pair[2..4], -sample, .little);
                source_index += 1;
            }
            if (playback.publish(std.mem.asBytes(&input)) != input.len) return error.ToneQueueFull;
        }

        var output: [callback_frames]Stereo = undefined;
        const count = @min(output.len, rate - output_index);
        Buffer.render(&playback, std.mem.sliceAsBytes(output[0..count]));
        if (!playback.primed) return error.ToneUnderrun;
        for (output[0..count]) |pair| {
            const left = std.mem.readInt(i16, pair[0..2], .little);
            if (left != -std.mem.readInt(i16, pair[2..4], .little)) return error.UnexpectedStereoOutput;
            const phase = angle(output_index, frequency, rate);
            sine += @as(f64, @floatFromInt(left)) * @sin(phase);
            cosine += @as(f64, @floatFromInt(left)) * @cos(phase);
            output_index += 1;
        }
    }
    const gain = 2 * @sqrt(sine * sine + cosine * cosine) / (@as(f64, @floatFromInt(rate)) * amplitude);
    return 20 * @log10(gain);
}
