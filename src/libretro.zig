//! Single-console libretro API v1 adapter. The frontend owns pacing and storage.
const std = @import("std");
const builtin = @import("builtin");
const gba = @import("libzaza");
const State = @import("state/state_file.zig");

// The frontend handles storage. Avoid pulling in the threaded I/O backend
// just for guest debug-port messages and panic output in stripped cores.
const compact_diagnostics = builtin.strip_debug_info and (builtin.os.tag == .macos or builtin.os.tag == .linux);
pub const std_options: std.Options = if (compact_diagnostics) .{ .logFn = logStderr } else .{};
pub const panic = std.debug.FullPanic(if (compact_diagnostics) panicStderr else std.debug.defaultPanic);

fn writeStderr(bytes: []const u8) void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = std.posix.system.write(std.posix.STDERR_FILENO, rest.ptr, rest.len);
        switch (std.posix.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return,
        }
        if (n == 0) return;
        rest = rest[@intCast(n)..];
    }
}

fn logStderr(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    // The GBA debug port accepts at most 256 bytes per message.
    var buffer: [512]u8 = undefined;
    const prefix = comptime level.asText() ++ "(" ++ @tagName(scope) ++ "): ";
    var writer = std.Io.Writer.fixed(&buffer);
    writer.print(prefix ++ format ++ "\n", args) catch {};
    writeStderr(writer.buffered());
}

fn panicStderr(message: []const u8, _: ?usize) noreturn {
    writeStderr("panic: ");
    writeStderr(message);
    writeStderr("\n");
    std.process.abort();
}

const allocator = std.heap.page_allocator;
const Game = extern struct { path: ?[*:0]const u8, data: ?[*]const u8, size: usize, meta: ?[*:0]const u8 };
const System = extern struct { name: [*:0]const u8, version: [*:0]const u8, extensions: [*:0]const u8, fullpath: bool, block_extract: bool };
const Geometry = extern struct { width: c_uint, height: c_uint, max_width: c_uint, max_height: c_uint, aspect: f32 };
const Timing = extern struct { fps: f64, sample_rate: f64 };
const AV = extern struct { geometry: Geometry, timing: Timing };
const Environment = *const fn (c_uint, ?*anyopaque) callconv(.c) bool;
const Video = *const fn (?*const anyopaque, c_uint, c_uint, usize) callconv(.c) void;
const Audio = *const fn (i16, i16) callconv(.c) void;
const Batch = *const fn ([*]const i16, usize) callconv(.c) usize;
const Poll = *const fn () callconv(.c) void;
const Input = *const fn (c_uint, c_uint, c_uint, c_uint) callconv(.c) i16;
const LogLevel = enum(c_int) { info = 1, err = 3 };
const LogCallback = extern struct {
    log: ?*const fn (LogLevel, [*:0]const u8, ...) callconv(.c) void = null,
};
var logger: LogCallback = .{};
var frame_number: u32 = 0;
var snapshot_error_logged = false;

fn log(level: LogLevel, comptime format: []const u8, args: anytype) void {
    const callback = logger.log orelse return;
    var buffer: [256]u8 = undefined;
    const message = std.fmt.bufPrintZ(&buffer, "[Zaza] " ++ format ++ "\n", args) catch return;
    callback(level, "%s", message.ptr);
}

fn loadError(comptime format: []const u8, args: anytype) bool {
    log(.err, format, args);
    return false;
}

var environment: ?Environment = null;
var video: ?Video = null;
var audio: ?Audio = null;
var batch: ?Batch = null;
var poll: ?Poll = null;
var input: ?Input = null;
var joypad = true;
var cartridge: ?[]u8 = null;
var emu: gba.Emulator = undefined;
var identity: [32]u8 = undefined;
var frame: gba.video.Frame = undefined;
var pixels: [gba.video.height][gba.video.width]u32 = undefined;

export fn retro_api_version() c_uint {
    return 1;
}
export fn retro_set_environment(cb: ?Environment) void {
    environment = cb;
}
export fn retro_set_video_refresh(cb: ?Video) void {
    video = cb;
}
export fn retro_set_audio_sample(cb: ?Audio) void {
    audio = cb;
}
export fn retro_set_audio_sample_batch(cb: ?Batch) void {
    batch = cb;
}
export fn retro_set_input_poll(cb: ?Poll) void {
    poll = cb;
}
export fn retro_set_input_state(cb: ?Input) void {
    input = cb;
}
export fn retro_set_controller_port_device(port: c_uint, device: c_uint) void {
    if (port == 0) joypad = (device & 255) == 1;
}
export fn retro_init() void {
    joypad = true;
    logger = .{};
    if (environment) |env| {
        if (!env(27, &logger)) logger = .{}; // GET_LOG_INTERFACE
    }
    log(.info, "retro_init {s}-{s}", .{ @tagName(builtin.cpu.arch), @tagName(builtin.abi) });
}
export fn retro_deinit() void {
    defer gba.releaseThreadCache();
    retro_unload_game();
    logger = .{};
}
export fn retro_get_system_info(info: *System) void {
    info.* = .{ .name = "Zaza", .version = "0.0.1", .extensions = "gba", .fullpath = false, .block_extract = false };
}
export fn retro_get_system_av_info(info: *AV) void {
    info.* = .{ .geometry = .{ .width = 240, .height = 160, .max_width = 240, .max_height = 160, .aspect = 1.5 }, .timing = .{ .fps = @as(f64, 16777216) / gba.cycles_per_frame, .sample_rate = gba.sample_rate } };
}
export fn retro_load_game(game: ?*const Game) bool {
    const info = game orelse return loadError("Missing game", .{});
    log(.info, "retro_load_game {d} bytes", .{info.size});
    const data = info.data orelse return loadError("Missing ROM data", .{});
    if (info.size > gba.max_rom_size) return loadError("ROM too large", .{});
    const bytes = data[0..info.size];
    gba.validateRom(bytes) catch |err| return loadError("ROM validation: {s}", .{@errorName(err)});
    var xrgb8888: c_uint = 1;
    const env = environment orelse return false;
    if (!env(10, &xrgb8888)) return loadError("Frontend rejected XRGB8888", .{});
    log(.info, "XRGB8888 accepted, copying ROM", .{});
    const owned = allocator.dupe(u8, bytes) catch |err| return loadError("ROM allocation: {s}", .{@errorName(err)});
    retro_unload_game();
    log(.info, "Initializing emulator", .{});
    emu.init(owned, .{}) catch |err| {
        allocator.free(owned);
        return loadError("Emulator init: {s}", .{@errorName(err)});
    };
    frame_number = 0;
    snapshot_error_logged = false;
    cartridge = owned;
    identity = State.cartridgeIdentity(&emu, emu.saveMemory().kind);
    log(.info, "Game ready", .{});
    return true;
}
export fn retro_unload_game() void {
    if (cartridge) |rom| allocator.free(rom);
    cartridge = null;
}
export fn retro_reset() void {
    const rom = cartridge orelse return;
    const save = emu.saveMemory().*;
    emu.init(rom, .{}) catch unreachable;
    emu.saveMemory().kind = save.kind;
    emu.saveMemory().storage = save.storage;
}

export fn retro_run() void {
    if (cartridge == null) return;
    frame_number +|= 1;
    if (frame_number == 1) log(.info, "First retro_run", .{});
    if (poll) |cb| cb();
    var buttons: gba.input.Buttons = 0;
    // libretro joypad IDs in gba.input.Button order.
    const ids = [_]c_uint{ 8, 0, 2, 3, 7, 6, 4, 5, 11, 10 };
    if (joypad) if (input) |cb| {
        inline for (ids, 0..) |id, bit| if (cb(0, 1, 0, id) != 0) {
            buttons |= @as(gba.input.Buttons, 1) << bit;
        };
    };
    var pcm: [2048]i16 = undefined;
    var writer = std.Io.Writer.fixed(std.mem.asBytes(&pcm));
    var capture: gba.AudioCapture = .{ .writer = &writer };
    emu.setAudioCapture(&capture);
    defer emu.setAudioCapture(null);
    emu.runFrame(buttons) catch |err| {
        log(.err, "Frame {d} failed: {s}", .{ frame_number, @errorName(err) });
        if (environment) |env| _ = env(7, null); // SHUTDOWN
        return;
    };
    const count = capture.bytes / 2;
    if (frame_number == 1) log(.info, "First frame emulated, {d} stereo samples", .{count / 2});
    if (builtin.cpu.arch.endian() == .big) for (pcm[0..count]) |*v| {
        v.* = @byteSwap(v.*);
    };
    if (batch) |cb| {
        _ = cb(&pcm, count / 2);
    } else if (audio) |cb| {
        for (0..count / 2) |i| cb(pcm[2 * i], pcm[2 * i + 1]);
    }
    if (video) |cb| {
        emu.snapshotFrame(&frame) catch |err| {
            if (!snapshot_error_logged) log(.err, "Snapshot failed: {s}", .{@errorName(err)});
            snapshot_error_logged = true;
            return;
        };
        for (&frame, &pixels) |*src, *dst| for (src, dst) |p, *out| {
            out.* = @as(u32, p.red) << 16 | @as(u32, p.green) << 8 | p.blue;
        };
        const diagnostic = logger.log != null and (frame_number == 1 or frame_number == 60 or frame_number == 120);
        if (diagnostic) {
            var lit: usize = 0;
            for (&pixels) |*row| {
                for (row) |pixel| lit += @intFromBool(pixel != 0);
            }
            log(.info, "Frame {d}: {d}/38400 nonblack pixels, PC={X:0>8}", .{ frame_number, lit, emu.instructionAddress() });
        }
        cb(&pixels, 240, 160, @sizeOf(@TypeOf(pixels[0])));
        if (diagnostic) log(.info, "Video callback returned for frame {d}", .{frame_number});
    } else if (frame_number == 1) log(.err, "Missing video callback", .{});
}

export fn retro_get_memory_size(id: c_uint) usize {
    if (cartridge == null or id != 0) return 0;
    return switch (emu.saveMemory().kind) {
        // The frontend can restore this buffer before the first EEPROM command.
        .eeprom, .eeprom512, .eeprom8k => 8192,
        else => |kind| kind.size(),
    };
}
export fn retro_get_memory_data(id: c_uint) ?*anyopaque {
    return if (retro_get_memory_size(id) > 0) &emu.saveMemory().storage else null;
}
// The native payload varies with optional hardware fields. Libretro needs a
// stable size across frames, so store its actual length in a fixed envelope.
const state_capacity = 2 * 1024 * 1024;
export fn retro_serialize_size() usize {
    return if (cartridge != null) state_capacity else 0;
}
export fn retro_serialize(data: ?[*]u8, size: usize) bool {
    const ptr = data orelse return false;
    if (cartridge == null or size < state_capacity) return false;
    var state: std.Io.Writer.Allocating = .init(allocator);
    defer state.deinit();
    State.encode(&state, identity, &emu) catch return false;
    const bytes = state.written();
    if (bytes.len > state_capacity - 4) return false;
    std.mem.writeInt(u32, ptr[0..4], @intCast(bytes.len), .little);
    @memcpy(ptr[4..][0..bytes.len], bytes);
    @memset(ptr[4 + bytes.len .. state_capacity], 0);
    return true;
}
export fn retro_unserialize(data: ?[*]const u8, size: usize) bool {
    const ptr = data orelse return false;
    if (cartridge == null or size < 4) return false;
    const n = std.mem.readInt(u32, ptr[0..4], .little);
    if (n > @min(size, state_capacity) - 4) return false;
    State.decode(allocator, identity, &emu, ptr[4..][0..n]) catch return false;
    return true;
}
export fn retro_get_region() c_uint {
    return 0;
}
export fn retro_load_game_special(_: c_uint, _: ?[*]const Game, _: usize) bool {
    return false;
}
export fn retro_cheat_reset() void {}
export fn retro_cheat_set(_: c_uint, _: bool, _: ?[*:0]const u8) void {}
