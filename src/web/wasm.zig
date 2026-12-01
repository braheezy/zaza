const std = @import("std");
const gba = @import("libzaza");

pub const std_options: std.Options = .{ .logFn = log };

fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = .{ level, scope, format, args };
}

var emulator: gba.Emulator = undefined;
var rom: ?[]u8 = null;
var loaded = false;
var frame: gba.video.Frame = undefined;
var rgba: [gba.video.height][gba.video.width][4]u8 = undefined;
var pcm: [4096]u8 align(2) = undefined;
var pcm_size: usize = 0;
var save_input: [128 * 1024]u8 = undefined;

export fn zaza_rom_allocate(size: usize) usize {
    if (rom != null) return 0;
    if (size < 8 or size > gba.max_rom_size) return 0;
    const bytes = std.heap.wasm_allocator.alloc(u8, size) catch return 0;
    rom = bytes;
    return @intFromPtr(bytes.ptr);
}

export fn zaza_boot() bool {
    if (loaded) return false;
    const bytes = rom orelse return false;
    emulator.init(bytes, .{}) catch return false;
    loaded = true;
    return true;
}

export fn zaza_step(buttons: u32) bool {
    if (!loaded) return false;
    pcm_size = 0;
    var writer = std.Io.Writer.fixed(&pcm);
    var capture: gba.AudioCapture = .{ .writer = &writer };
    emulator.setAudioCapture(&capture);
    defer emulator.setAudioCapture(null);
    emulator.runFrame(@truncate(buttons)) catch return false;
    emulator.snapshotFrame(&frame) catch return false;
    for (frame, &rgba) |row, *output| {
        for (row, output) |pixel, *color| {
            color.* = .{ pixel.red, pixel.green, pixel.blue, 255 };
        }
    }
    pcm_size = writer.buffered().len;
    return true;
}

export fn zaza_video() usize {
    return @intFromPtr(&rgba);
}

export fn zaza_audio() usize {
    return @intFromPtr(&pcm);
}

export fn zaza_audio_size() usize {
    return pcm_size;
}

export fn zaza_audio_rate() u32 {
    return gba.sample_rate;
}

export fn zaza_frame_period_ns() u32 {
    return gba.frame_period_ns;
}

export fn zaza_save_size() usize {
    if (!loaded) return 0;
    return emulator.saveMemory().bytes().len;
}

export fn zaza_save_data() usize {
    if (!loaded) return 0;
    return @intFromPtr(emulator.saveMemory().bytes().ptr);
}

export fn zaza_save_input() usize {
    return @intFromPtr(&save_input);
}

export fn zaza_save_load(size: usize) bool {
    if (!loaded or size > save_input.len) return false;
    emulator.saveMemory().load(save_input[0..size]) catch return false;
    return true;
}
