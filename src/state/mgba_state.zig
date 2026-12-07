//! Import-only adapter for mGBA 0.10.x GBA state revision 7.
//! Offsets follow mGBA 0.10.5 include/mgba/internal/gba/serialize.h.
const std = @import("std");
const gba = @import("libzaza");
const Emulator = gba.Emulator;
const Machine = @FieldType(Emulator, "machine");
const Bus = @FieldType(Machine, "bus");
const size = 0x61000;
pub const max_file_size = 8 * 1024 * 1024;
const max_save = 128 * 1024;
const Parts = struct { state: []const u8, battery: ?[]const u8 = null };

fn get(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn expand(a: std.mem.Allocator, data: []const u8, expected: usize) ![]const u8 {
    if (data.len < 6) return error.InvalidState;
    var input = std.Io.Reader.fixed(data);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    var stream = std.compress.flate.Decompress.init(&input, .zlib, window);
    const out = try a.alloc(u8, expected);
    try stream.reader.readSliceAll(out);
    if (stream.reader.takeByte()) |_| return error.InvalidState else |err| if (err != error.EndOfStream) return err;
    if (std.hash.Adler32.hash(out) != std.mem.readInt(u32, data[data.len - 4 ..][0..4], .big)) return error.InvalidState;
    return out;
}

fn unpack(a: std.mem.Allocator, file: []const u8) !Parts {
    if (!std.mem.startsWith(u8, file, "\x89PNG\r\n\x1a\n")) {
        if (file.len < size) return error.InvalidState;
        var parts = Parts{ .state = file[0..size] };
        var pos: usize = size;
        if (pos == file.len) return parts;
        var first_payload = file.len;
        while (pos <= first_payload and first_payload - pos >= 16) : (pos += 16) {
            const tag = get(u32, file, pos);
            if (tag == 0) return parts;
            const len = get(u32, file, pos + 4);
            const start = get(u64, file, pos + 8);
            if (start < pos + 16 or start > file.len or len > file.len - start) return error.InvalidState;
            first_payload = @min(first_payload, @as(usize, @intCast(start)));
            if (tag == 2) {
                if (parts.battery != null or len > max_save) return error.InvalidState;
                parts.battery = file[@intCast(start)..][0..len];
            }
        }
        return error.InvalidState;
    }
    var state: ?[]const u8 = null;
    var battery: ?[]const u8 = null;
    var pos: usize = 8;
    while (file.len - pos >= 12) {
        const len = std.mem.readInt(u32, file[pos..][0..4], .big);
        if (len > file.len - pos - 12) return error.InvalidState;
        const tag = file[pos + 4 ..][0..4];
        const data = file[pos + 8 ..][0..len];
        if (std.hash.Crc32.hash(file[pos + 4 ..][0 .. 4 + len]) != std.mem.readInt(u32, file[pos + 8 + len ..][0..4], .big)) return error.InvalidState;
        pos += 12 + len;
        if (std.mem.eql(u8, tag, "gbAs")) {
            if (state != null) return error.InvalidState;
            state = try expand(a, data, size);
        } else if (std.mem.eql(u8, tag, "gbAx")) {
            if (len < 8) return error.InvalidState;
            if (get(u32, data, 0) == 2) {
                const n = get(u32, data, 4);
                if (n > max_save or battery != null) return error.InvalidState;
                battery = try expand(a, data[8..], n);
            }
        } else if (std.mem.eql(u8, tag, "IEND")) {
            if (len != 0 or pos != file.len) return error.InvalidState;
            return .{ .state = state orelse return error.MissingMgbaState, .battery = battery };
        }
    }
    return error.InvalidState;
}

/// Builds a separate machine. The caller commits it only after validation and translation.
pub fn decode(gpa: std.mem.Allocator, live: *const Emulator, file: []const u8) !*Emulator {
    if (file.len > max_file_size) return error.InvalidState;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parts = try unpack(arena.allocator(), file);
    const s = parts.state;
    if (get(u32, s, 0) != 0x01000007) return error.UnsupportedMgbaVersion;
    const old = &live.machine.bus;
    if (std.hash.Crc32.hash(old.rom) != get(u32, s, 8)) return error.DifferentCartridge;
    if (old.matrix != null or old.rtc != null or old.tilt != null or old.gyro != null or old.rumble != null or old.solar != null or s[0x2b7] != 0 or get(u32, s, 0x324) != 0 or get(u32, s, 0x31c) & 0xc != 0) return error.UnsupportedMgbaDevice;
    const next = try gpa.create(Emulator);
    errdefer gpa.destroy(next);
    try next.init(old.rom, .{ .bios = old.bios.?, .rtc_enabled = false });
    const m = &next.machine;
    const bus = &m.bus;
    try restoreCpu(m, s);
    bus.bios_fetch_word = get(u32, s, 0x2f4);
    @memcpy(&bus.palette, s[0x800..0xc00]);
    @memcpy(&bus.oam, s[0xc00..0x1000]);
    @memcpy(&bus.vram, s[0x1000..0x19000]);
    @memcpy(&bus.iwram, s[0x19000..0x21000]);
    @memcpy(&bus.ewram, s[0x21000..size]);
    const io = s[0x400..0x800];
    try restoreDisplay(m, s, io);
    bus.irq_enable = get(u16, io, 0x200) & 0x3fff;
    bus.irq_flags = get(u16, io, 0x202) & 0x3fff;
    bus.ime_enabled = get(u16, io, 0x208) & 1 != 0;
    bus.waitcnt = get(u16, io, 0x204) & 0x5fff;
    bus.keypad_control = get(u16, io, 0x132) & 0xc3ff;
    bus.post_boot = get(u32, s, 0x31c) & 2 != 0;
    bus.power_mode = if (get(u32, s, 0x31c) & 1 != 0) .halt else .running;
    const now = get(u32, s, 12) +% get(u32, s, 0x68);
    try restoreTimers(bus, s, io, now);
    try restoreDma(bus, s, io);
    if (get(u16, io, 0x128) & 0x80 != 0) return error.UnsupportedMgbaDevice;
    @memcpy(bus.serial.registers[0..12], io[0x120..0x12c]);
    bus.serial.write(u16, 0x04000134, get(u16, io, 0x134));
    restoreAudio(bus, s, io, now);
    bus.audio.capture = old.audio.capture;
    if (s[0x2e1] != 0 or s[0x2e2] & 0x23 != 0) return error.UnsupportedMgbaDevice;
    const compatible_save = switch (s[0x2e0]) {
        0xff, 0 => true, // mGBA has not detected cartridge storage or it is disabled.
        1 => old.save.kind == .sram,
        2 => old.save.kind == .flash64,
        3 => old.save.kind == .flash128,
        4 => old.save.kind == .eeprom or old.save.kind == .eeprom8k,
        5 => old.save.kind == .eeprom or old.save.kind == .eeprom512,
        else => false,
    };
    if (!compatible_save) return error.DifferentSaveHardware;
    bus.save = old.save;
    bus.save.flash = .{};
    bus.save.eeprom = .{};
    if (parts.battery) |bytes| if (bytes.len != 0) {
        try bus.save.load(bytes);
        bus.save.dirty = old.save.dirty or !std.mem.eql(u8, bytes, old.save.bytes());
    };
    bus.save.flash.bank = @truncate(s[0x2e2] >> 4);
    return next;
}

fn restoreCpu(m: *Machine, s: []const u8) !void {
    const cpu = &m.cpu;
    cpu.cpsr = get(u32, s, 0x60);
    // mGBA keeps the current mode's registers in GPRs. Zaza has permanent
    // physical banks, including while that bank is visible.
    const bank: usize = switch (cpu.cpsr & 31) {
        0x10, 0x1f => 0,
        0x11 => 1,
        0x12 => 2,
        0x13 => 3,
        0x17 => 4,
        0x1b => 5,
        else => return error.InvalidState,
    };
    const stride: u32 = if (cpu.cpsr & 0x20 != 0) 2 else 4;
    const pc = get(u32, s, 0x5c);
    if (pc < stride or pc % stride != 0) return error.InvalidState;
    cpu.instruction_address = pc - stride;
    if (cpu.instruction_address < 0x4000) {
        var sum: u32 = 0;
        for (0..0x1000) |i| sum +%= get(u32, m.bus.bios.?, 4 * i);
        if (sum != get(u32, s, 4)) return error.DifferentBios;
    }
    for (&cpu.registers, 0..) |*r, i| r.* = get(u32, s, 0x20 + 4 * i);
    for (0..5) |i| {
        cpu.banked.fiq[i] = if (bank == 1) cpu.registers[8 + i] else get(u32, s, 0x70 + 28 + (2 + i) * 4);
        if (bank == 1) cpu.registers[8 + i] = get(u32, s, 0x70 + (2 + i) * 4);
    }
    const banks = [_][]u32{ cpu.banked.fiq[5..], &cpu.banked.irq, &cpu.banked.supervisor, &cpu.banked.abort, &cpu.banked.undefined_instruction };
    for (banks, [_]usize{ 0, 3, 1, 2, 4 }, 1..) |regs, psr, b| {
        cpu.spsr[psr] = get(u32, s, if (b == bank) 0x64 else 0x118 + 4 * b);
        for (regs, 0..) |*r, i| r.* = if (b == bank) cpu.registers[13 + i] else get(u32, s, 0x70 + 28 * b + 4 * i);
    }
    if (bank != 0) for (0..2) |i| {
        cpu.registers[13 + i] = get(u32, s, 0x70 + i * 4);
    };
    cpu.pipeline = .{ get(u32, s, 0x2f8), get(u32, s, 0x2fc) };
}

fn restoreDisplay(m: *Machine, s: []const u8, io: []const u8) !void {
    const bus = &m.bus;
    bus.dispcnt = get(u16, io, 0);
    bus.greenswap = get(u16, io, 2) & 1;
    bus.dispstat = get(u16, io, 4);
    const line = get(u16, io, 6);
    if (line >= 228) return error.InvalidState;
    bus.vcount = @intCast(line);
    for (0..0x28) |i| bus.display_registers.write(@intCast(0x04000008 + i * 2), get(u16, io, 8 + i * 2));
    const edge = get(u32, s, 0x1f4);
    const end: u32 = switch (get(u32, s, 0x1f8)) {
        1 => 1232,
        2 => 1008,
        else => return error.InvalidState,
    };
    if (edge > end) return error.InvalidState;
    const dot = (end - edge) % 1232;
    bus.display_phase = @as(u64, line) * 1232 + dot;
    m.elapsed_cycles = @as(u64, get(u32, s, 0x1fc)) * gba.cycles_per_frame + bus.display_phase;
    m.next_display_edge = m.elapsed_cycles + (if (dot < 1006) @as(u64, 1006) else 1232) - dot;
    bus.bg_enable_previous = @truncate(bus.dispcnt >> 8);
    bus.bg_enable_ready = bus.bg_enable_previous;
    m.line_oam = bus.oam;
    for (0..228) |y| m.vertical_windows.beginLine(y, &bus.display_registers);
    for (0..line + 1) |y| m.vertical_windows.beginLine(y, &bus.display_registers);
}

fn restoreTimers(bus: *Bus, s: []const u8, io: []const u8, now: u32) !void {
    bus.timers.divider = @truncate(now);
    for (&bus.timers.channels, 0..) |*timer, i| {
        const off = 0x100 + 4 * i;
        timer.reload = get(u16, s, 0x200 + 20 * i);
        timer.control = io[off + 2] & @as(u8, if (i == 0) 0xc3 else 0xc7);
        timer.counter = get(u16, io, off);
        if (timer.control & 0x84 == 0x80) {
            const period = ([_]u32{ 1, 64, 256, 1024 })[timer.control & 3];
            const left = get(u32, s, 0x208 + i * 20);
            if (left == 0 or left > 65536 * period or (left +% now) % period != 0) return error.UnsupportedMgbaTimer;
            timer.counter = @intCast(65536 - (left + period - 1) / period);
        }
    }
    bus.timers.until_overflow = bus.timers.nextOverflow();
}

fn restoreDma(bus: *Bus, s: []const u8, io: []const u8) !void {
    for (&bus.dma.channels, 0..) |*ch, i| {
        const off = 0xb0 + 12 * i;
        for (0..6) |n| bus.dma.write(u16, @intCast(0x04000000 + off + 2 * n), get(u16, io, off + 2 * n));
        ch.next_source = get(u32, s, 0x250 + 16 * i);
        ch.next_destination = get(u32, s, 0x254 + 16 * i);
        ch.data_latch = get(u32, s, 0x2c8);
        if (ch.control & 0x8000 != 0 and (ch.trigger() == .immediate or get(u32, s, 0x258 + i * 16) != 0)) return error.UnsupportedMgbaDevice;
    }
}

fn restoreAudio(bus: *Bus, s: []const u8, io: []const u8, now: u32) void {
    bus.audio.write(u16, 0x04000084, get(u16, io, 0x84));
    // Re-trigger active PSG voices from their registers. Their oscillator and
    // envelope phases may differ until the game writes a new note.
    for (0..0x12) |i| {
        const off = 0x60 + i * 2;
        var value = get(u16, io, off);
        for ([_]usize{ 0x64, 0x6c, 0x74, 0x7c }, 0..) |trigger, ch| if (off == trigger) {
            value &= 0x7fff;
            if (io[0x84] & (@as(u8, 1) << @intCast(ch)) != 0) value |= 0x8000;
        };
        bus.audio.write(u16, @intCast(0x04000000 + off), value);
    }
    bus.audio.write(u16, 0x04000088, get(u16, io, 0x88));
    @memcpy(std.mem.asBytes(&bus.audio.wave_ram), s[0x154..0x174]);
    const flags = get(u16, s, 0x1da);
    for (&bus.audio.fifos, 0..) |*fifo, i| {
        const shift: u4 = if (i == 0) 5 else 0;
        fifo.count = @as(u8, @intCast((flags >> (shift + 2)) & 7)) * 4;
        fifo.output_bytes = @truncate((flags >> shift) & 3);
        fifo.output_word = get(u32, s, 0x1cc + i * 4);
        @memcpy(&fifo.bytes, s[0x18c + i * 32 ..][0..32]);
        fifo.sample = @bitCast(s[0x370 + i * 16 + (@as(usize, 2) << @intCast(bus.audio.bias >> 14)) - 1]);
    }
    bus.audio.sample_phase = @truncate(now);
}

test "mGBA 0.10.5 import continues timer IRQ ROM with reference RAM and video" {
    const a = std.testing.allocator;
    const live = try a.create(Emulator);
    defer a.destroy(live);
    try live.init(@embedFile("../testdata/mgba/timer.rom"), .{});
    const file = @embedFile("../testdata/mgba/timer.ss1");
    const next = try decode(a, live, file);
    defer a.destroy(next);
    try std.testing.expectEqual(@as(u32, 71), get(u32, &next.machine.bus.ewram, 0));
    for ([_]u32{ 88, 105, 122 }, [_]u32{ 0xfc001063, 0xfc0010ef, 0xfc001873 }) |expected, rgba| {
        try next.runFrame(0);
        try std.testing.expectEqual(expected, get(u32, &next.machine.bus.ewram, 0));
        var image: gba.video.Frame = undefined;
        try next.snapshotFrame(&image);
        const p = image[0][0];
        // The two renderers expand RGB555 to RGB888 slightly differently.
        try std.testing.expectEqual(@as(u8, @truncate(rgba)) >> 3, p.red >> 3);
        try std.testing.expectEqual(@as(u8, @truncate(rgba >> 8)) >> 3, p.green >> 3);
        try std.testing.expectEqual(@as(u8, @truncate(rgba >> 16)) >> 3, p.blue >> 3);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const parts = try unpack(arena.allocator(), file);
    const raw = try arena.allocator().dupe(u8, parts.state);
    const raw_next = try decode(a, live, raw);
    a.destroy(raw_next);
    raw[8] ^= 1;
    try std.testing.expectError(error.DifferentCartridge, decode(a, live, raw));
    raw[0] += 1;
    try std.testing.expectError(error.UnsupportedMgbaVersion, decode(a, live, raw));
    try std.testing.expectError(error.InvalidState, decode(a, live, file[0 .. file.len - 1]));
}

test "mGBA Thumb supervisor state restores stack, embedded SRAM, and independent input" {
    const a = std.testing.allocator;
    const live = try a.create(Emulator);
    defer a.destroy(live);
    try live.init(@embedFile("../testdata/mgba/thumb.rom"), .{});
    const next = try decode(a, live, @embedFile("../testdata/mgba/thumb.ss1"));
    defer a.destroy(next);
    try std.testing.expectEqual(@as(u8, 83), next.saveMemory().bytes()[0]);
    try std.testing.expect(next.saveMemory().dirty);
    try std.testing.expectEqual(@as(u32, 0x03007efc), next.machine.cpu.readRegister(13));
    try next.runFrame(gba.input.Button.a.mask());
    try std.testing.expectEqual(@as(u32, 166), get(u32, &next.machine.bus.ewram, 0));
    try std.testing.expectEqual(@as(u32, 0x03007f00), next.machine.cpu.readRegister(13));
}
