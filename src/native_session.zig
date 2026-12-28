//! In-place storage shared by the C and libretro adapters. Keep the address
//! stable after load because the codec points into this session.
const std = @import("std");
const gba = @import("libzaza");
const Session = @This();
const allocator = std.heap.page_allocator;

rom: ?[]u8 = null,
emu: gba.Emulator = undefined,
codec: gba.StateCodec = undefined,
frame: gba.video.Frame = undefined,
audio: gba.AudioBuffer align(@alignOf(i16)) = undefined,

pub fn load(self: *Session, bytes: []const u8) !void {
    try gba.validateRom(bytes);
    const copy = try allocator.dupe(u8, bytes);
    errdefer allocator.free(copy);
    try self.emu.init(copy, .{});
    self.unload();
    self.rom = copy;
    self.codec = .init(&self.emu);
}

pub fn unload(self: *Session) void {
    if (self.rom) |rom| allocator.free(rom);
    self.rom = null;
}

pub fn reset(self: *Session) void {
    const rom = self.rom orelse return;
    const save = self.emu.saveMemory().*;
    self.emu.init(rom, .{}) catch unreachable;
    self.emu.saveMemory().kind = save.kind;
    self.emu.saveMemory().storage = save.storage;
}

pub fn run(self: *Session, buttons: gba.input.Buttons) ![]const i16 {
    const bytes = try self.emu.runFrameWithAudio(buttons, &self.audio);
    const pcm = std.mem.bytesAsSlice(i16, self.audio[0..bytes.len]);
    if (@import("builtin").cpu.arch.endian() == .big) {
        for (pcm) |*sample| sample.* = @byteSwap(sample.*);
    }
    return pcm;
}

pub fn battery(self: *Session) []u8 {
    const save = self.emu.saveMemory();
    // Hosts may restore EEPROM before the first command reveals its size.
    const size = switch (save.kind) {
        .eeprom, .eeprom512, .eeprom8k => 8192,
        else => |kind| kind.size(),
    };
    return save.storage[0..size];
}

pub fn saveState(self: *Session, output: []u8) !usize {
    var state: std.Io.Writer.Allocating = .init(allocator);
    defer state.deinit();
    try gba.StateCodec.encode(&state, self.codec.identity, &self.emu);
    const bytes = state.written();
    if (bytes.len > output.len) return error.BufferTooSmall;
    @memcpy(output[0..bytes.len], bytes);
    return bytes.len;
}

pub fn loadState(self: *Session, bytes: []const u8) !void {
    try self.codec.load(allocator, bytes);
}
