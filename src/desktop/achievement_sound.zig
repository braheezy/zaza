//! Notification audio is mixed only at the output device, after game capture.
const std = @import("std");
const Sound = @This();
const a = std.heap.page_allocator;
const Path = @import("background_path.zig");
const Stereo = [2]i16;
const Clip = struct {
    samples: []Stereo,
    rate: u32,

    fn deinit(self: Clip) void {
        a.free(self.samples);
    }
};

pub const Mode = enum(u8) { off, chime, custom };
pub const Settings = struct {
    mode: Mode = .chime,
    volume: u8 = 75,
    path: Path = .{},

    pub fn load() Settings {
        const prefs = @import("preferences.zig").user;
        var self: Settings = .{};
        self.mode = std.enums.fromInt(Mode, prefs.number(null, "achievement_sound") orelse 1) orelse .chime;
        self.volume = @min(100, prefs.number(null, "achievement_volume") orelse 75);
        if (prefs.get(null, "achievement_wav")) |hex| {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = std.fmt.hexToBytes(&buf, hex) catch return self;
            self.path = Path.init(path) catch .{};
        }
        return self;
    }

    pub fn choose(path: []const u8) !void {
        const Prefs = @import("preferences.zig");
        const checked = try Path.init(path);
        const clip = try loadWav(checked.slice());
        defer clip.deinit();
        const hex = try std.fmt.allocPrint(a, "{x}", .{path});
        defer a.free(hex);
        try Prefs.user.save(&.{
            .{ .rom = null, .key = "achievement_wav", .value = hex },
            .{ .rom = null, .key = "achievement_sound", .value = "2" },
        });
    }
};

lock: std.atomic.Mutex = .unlocked,
active: std.atomic.Value(bool) = .init(false),
clip: ?Clip = null,
key: ?u64 = null,
position: u64 = 0,
volume: u8 = 0,

pub fn deinit(self: *Sound) void {
    if (self.clip) |clip| clip.deinit();
}

pub fn invalidate(self: *Sound) void {
    self.key = null;
    self.stop();
}

pub fn stop(self: *Sound) void {
    self.active.store(false, .release);
}

// Only the UI thread replaces samples. The callback never waits or allocates.
pub fn play(self: *Sound, settings: *const Settings, reload: bool) !void {
    if (settings.mode == .off) return self.stop();
    const key = std.hash.Wyhash.hash(@intFromEnum(settings.mode), settings.path.slice());
    const next = if (reload or self.clip == null or self.key != key)
        if (settings.mode == .custom) try loadWav(settings.path.slice()) else try chime()
    else
        null;
    const old = self.clip;
    while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    if (next) |clip| self.clip = clip;
    self.key = key;
    self.volume = settings.volume;
    self.position = 0;
    self.active.store(true, .release);
    self.lock.unlock();
    if (next != null) if (old) |clip| clip.deinit();
}

pub fn mix(self: *Sound, output: []u8, rate: u32, channels: usize, volume: u8) void {
    if (!self.active.load(.acquire) or !self.lock.tryLock()) return;
    defer self.lock.unlock();
    const clip = self.clip orelse return;
    const end = clip.samples.len * @as(u64, rate);
    for (0..output.len / (2 * channels)) |frame| {
        const index: usize = @intCast(self.position / rate);
        const first = clip.samples[index];
        const second = clip.samples[@min(index + 1, clip.samples.len - 1)];
        const fraction: i64 = @intCast(self.position % rate);
        var pair: [2]i32 = undefined;
        for (&pair, first, second) |*out, x, y| {
            out.* = @intCast(x + @divTrunc((@as(i64, y) - x) * fraction, rate));
        }
        if (channels == 1) pair[0] = @divTrunc(pair[0] + pair[1], 2);
        for (0..@min(2, channels)) |ch| {
            const dst = output[(frame * channels + ch) * 2 ..][0..2];
            const level: i16 = @intCast(@divTrunc(pair[ch] * @min(100, volume) * self.volume, 10000));
            std.mem.writeInt(i16, dst, std.mem.readInt(i16, dst, .little) +| level, .little);
        }
        self.position += clip.rate;
        if (self.position >= end) return self.stop();
    }
}

fn chime() !Clip {
    const rate = 24000;
    const samples = try a.alloc(Stereo, rate / 2);
    for (samples, 0..) |*frame, i| {
        var sum: f32 = 0;
        for ([_]f32{ 659.25, 987.77, 1318.51 }, 0..) |hz, j| {
            const t = @as(f32, @floatFromInt(i)) / rate - 0.075 * @as(f32, @floatFromInt(j));
            if (t < 0) continue;
            const phase = 2 * std.math.pi * hz * t;
            sum += (@sin(phase) + 0.16 * @sin(2 * phase)) * @min(1, t * 250) * @exp(-17 * t);
        }
        frame.* = @splat(@intFromFloat(sum * 11500));
    }
    return .{ .samples = samples, .rate = rate };
}

fn loadWav(path: []const u8) !Clip {
    if (path.len == 0) return error.NoWav;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(@import("preferences.zig").user.io, path, a, .limited(8 * 1024 * 1024));
    defer a.free(bytes);
    return decode(bytes);
}

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn decode(bytes: []const u8) !Clip {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidWav;
    const end = @as(usize, read(u32, bytes, 4)) + 8;
    if (end > bytes.len) return error.InvalidWav;
    var format: []const u8 = &.{};
    var data: []const u8 = &.{};
    var pos: usize = 12;
    while (pos + 8 <= end) {
        const id = bytes[pos..][0..4];
        const size = read(u32, bytes, pos + 4);
        pos += 8;
        if (size > end - pos) return error.InvalidWav;
        if (std.mem.eql(u8, id, "fmt ")) format = bytes[pos..][0..size];
        if (std.mem.eql(u8, id, "data")) data = bytes[pos..][0..size];
        pos += @as(usize, size) + (size & 1);
    }
    if (format.len < 16 or data.len == 0) return error.InvalidWav;
    const encoding = read(u16, format, 0);
    const channels = read(u16, format, 2);
    const rate = read(u32, format, 4);
    const bits = read(u16, format, 14);
    if (channels < 1 or channels > 2 or rate < 8000 or rate > 192000 or
        (encoding != 1 and !(encoding == 3 and bits == 32)) or
        (bits != 8 and bits != 16 and bits != 24 and bits != 32)) return error.UnsupportedWav;
    const width = bits / 8;
    const stride = width * channels;
    if (read(u16, format, 12) != stride or data.len % stride != 0) return error.InvalidWav;
    if (data.len / stride > rate * 5) return error.TooLong;
    const samples = try a.alloc(Stereo, data.len / stride);
    errdefer a.free(samples);
    for (samples, 0..) |*frame, i| {
        for (0..channels) |ch| {
            const offset = i * stride + ch * width;
            frame[ch] = switch (bits) {
                8 => (@as(i16, data[offset]) - 128) * 256,
                16 => read(i16, data, offset),
                24 => read(i16, data, offset + 1),
                32 => if (encoding == 1) read(i16, data, offset + 2) else blk: {
                    const sample: f32 = @bitCast(read(u32, data, offset));
                    if (!std.math.isFinite(sample)) return error.InvalidWav;
                    break :blk @intFromFloat(std.math.clamp(sample, -1, 1) * 32767);
                },
                else => unreachable,
            };
        }
        if (channels == 1) frame[1] = frame[0];
    }
    return .{ .samples = samples, .rate = rate };
}

test "RetroAchievements WAV validates chunks, resamples stereo and saturates the mix" {
    var bytes = @import("../media/wav.zig").header(8) ++ [_]u8{ 0xff, 0x7f, 0, 0x80, 0, 0, 0, 0 };
    var sound: Sound = .{ .clip = try decode(&bytes), .volume = 100 };
    defer sound.deinit();
    sound.active.store(true, .release);
    var output: [16]u8 = @splat(0);
    std.mem.writeInt(i16, output[0..2], 1000, .little);
    sound.mix(&output, sound.clip.?.rate * 2, 2, 100);
    try std.testing.expectEqual(32767, read(i16, &output, 0));
    try std.testing.expectEqual(-32768, read(i16, &output, 2));
    try std.testing.expectEqual(16384, read(i16, &output, 4));
    try std.testing.expect(!sound.active.load(.acquire));
    try std.testing.expectError(error.InvalidWav, decode(bytes[0..47]));
    bytes[22] = 3;
    try std.testing.expectError(error.UnsupportedWav, decode(&bytes));
    bytes[22] = 1;
    bytes[32] = 1;
    bytes[34] = 8;
    const mono = try decode(&bytes);
    defer mono.deinit();
    try std.testing.expectEqual(Stereo{ 32512, 32512 }, mono.samples[0]);
    std.mem.writeInt(u32, bytes[40..44], 0xffffffff, .little);
    try std.testing.expectError(error.InvalidWav, decode(&bytes));
}

test "RetroAchievements custom WAV survives preference reload and invalid replacements" {
    const Prefs = @import("preferences.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    Prefs.user = .{ .io = io, .allocator = alloc, .path = try std.fs.path.join(alloc, &.{ root, "zaza.ini" }) };
    defer Prefs.user = undefined;
    const name = "level #1; win.wav";
    const path = try std.fs.path.join(alloc, &.{ root, name });
    const wav = @import("../media/wav.zig").header(4) ++ [_]u8{ 1, 2, 3, 4 };
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = &wav });
    try Settings.choose(path);
    try Prefs.saveNumber(null, "achievement_volume", 50);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.wav", .data = "invalid" });
    try std.testing.expectError(error.InvalidWav, Settings.choose(try std.fs.path.join(alloc, &.{ root, "bad.wav" })));
    try Prefs.user.reload();
    const prefs = Settings.load();
    try std.testing.expectEqual(Mode.custom, prefs.mode);
    try std.testing.expectEqual(50, prefs.volume);
    try std.testing.expectEqualStrings(path, prefs.path.slice());
    var sound: Sound = .{};
    defer sound.deinit();
    try sound.play(&prefs, false);
    var out: [4]u8 = @splat(0);
    sound.mix(&out, 48000, 2, 100);
    try std.testing.expectEqual(256, read(i16, &out, 0));
}
