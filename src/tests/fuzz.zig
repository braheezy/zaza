//! The ordinary test runner replays each corpus plus an empty input.
//! zig build test -Dtest-filter=fuzz --fuzz=1K explores new inputs.
const std = @import("std");
const gba = @import("../lib.zig");
const Bus = @import("../core/bus.zig");
const Cpu = @import("../core/cpu.zig");
const testing = std.testing;
const Smith = testing.Smith;
const allocator = testing.allocator;

// Smith encodes variable-length byte slices with a little-endian u32 length.
fn seedSlice(comptime bytes: []const u8) []const u8 {
    return &std.mem.toBytes(std.mem.nativeToLittle(u32, bytes.len)) ++ bytes;
}

test "fuzz ROM initialization and save chip detection" {
    try testing.fuzz({}, fuzzRom, .{ .corpus = &.{
        seedSlice("SRAM_V1"),
        seedSlice("EEPROM_V"),
        seedSlice("SRAM_F_V FLASH_V EEPROM_V FLASH1M_V"),
        seedSlice("\x00" ** 0xac ++ "RZWEFLASH512_V"),
        seedSlice("\xff" ** 0xaf),
    } });
}

fn fuzzRom(_: void, smith: *Smith) !void {
    var storage: [4096]u8 = undefined;
    const rom = storage[0..smith.slice(&storage)];
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    if (rom.len < 8) return testing.expectError(error.RomTooShort, emu.init(rom, .{}));
    try emu.init(rom, .{});
    for (emu.machine.cpu.pipeline.?, 0..) |word, i|
        try testing.expectEqual(std.mem.readInt(u32, rom[i * 4 ..][0..4], .little), word);

    // Compare the single-pass detector against independent substring searches.
    const expected: gba.SaveMemory.Kind = if (std.mem.indexOf(u8, rom, "FLASH1M_V") != null)
        .flash128
    else if (std.mem.indexOf(u8, rom, "FLASH512_V") != null or std.mem.indexOf(u8, rom, "FLASH_V") != null)
        .flash64
    else if (std.mem.indexOf(u8, rom, "EEPROM_V") != null)
        .eeprom
    else if (std.mem.indexOf(u8, rom, "SRAM_F_V") != null or std.mem.indexOf(u8, rom, "SRAM_V") != null)
        .sram
    else
        .none;
    try testing.expectEqual(expected, emu.saveMemory().kind);
}

test "fuzz ARM and Thumb instruction execution" {
    try testing.fuzz({}, fuzzInstruction, .{
        .corpus = &.{
            "\x10\xff\x2f\xe1\xf8\xff\xff\xff", // BX r0
            "\x01\x00\x90\xe5\xff\xff\xff\xff", // LDR with a wrapping address
            "\x01\xde\x00\xef", // Thumb undefined instruction / ARM SWI
            "\xff" ** 64,
        },
    });
}

fn fuzzInstruction(_: void, smith: *Smith) !void {
    var rom: [12]u8 = @splat(0);
    smith.bytes(rom[0..4]);
    var registers: [15]u32 = undefined;
    smith.bytes(std.mem.asBytes(&registers));
    const flags = smith.value(u4);
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    for ([_]bool{ false, true }) |thumb| {
        try emu.init(&rom, .{});
        const cpu = &emu.machine.cpu;
        cpu.registers = registers;
        cpu.cpsr |= @as(u32, flags) << 28;
        if (thumb) {
            cpu.cpsr |= Cpu.thumb_bit;
            cpu.refillThumbPipeline(&emu.machine.bus);
        }
        const before = emu.machine.elapsed_cycles;
        try emu.stepTimed();
        try testing.expect(emu.machine.elapsed_cycles > before);
        try testing.expect(cpu.pipeline != null);
        try testing.expectEqual(0, cpu.instruction_address & 1);
    }
}

test "fuzz bus accesses and work RAM mirrors" {
    try testing.fuzz({}, fuzzBus, .{ .corpus = &.{
        "\xff\xff\xff\xff\x12\x34\x56\x78",
        "\xff\xff\x03\x02\xaa\xbb\xcc\xdd",
        "\xff\x7f\x00\x03\x01\x02\x03\x04",
        "\xff\xff\x01\x06",
        "\x03\x00\x00\x0e\x11\x22\x33\x44",
    } });
}

fn fuzzBus(_: void, smith: *Smith) !void {
    var input: [8]u8 = undefined;
    smith.bytes(&input);
    const address = std.mem.readInt(u32, input[0..4], .little);
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    try emu.init("SRAM_V00", .{});
    const bus = &emu.machine.bus;
    inline for (.{ u8, u16, u32 }) |T| {
        const value = std.mem.readInt(T, input[4..][0..@sizeOf(T)], .little);
        bus.writeData(T, address, value);
        _ = bus.readData(T, address);
        inline for (.{ Bus.ewram_base, Bus.iwram_base }, .{ bus.ewram.len, bus.iwram.len }) |base, size| {
            const alias = base | (address & 0x00ff_ffff);
            bus.writeData(T, alias, value);
            const offset = std.mem.alignBackward(u32, address % @as(u32, size), @sizeOf(T));
            try testing.expectEqual(value, bus.readData(T, base + offset));
        }
    }
}

test "fuzz save state decoding and rejected load isolation" {
    try testing.fuzz({}, fuzzState, .{
        .corpus = &.{
            "\x00\x07", // Truncate the header.
            "\x01\x00\x00\x00\x00\xff", // Damaged payload.
            "\x02\x00\x00\x00\x00\xff", // Valid digest, changed register.
            "\x02\x7c\x00\x00\x00\xff", // Invalid pipeline presence tag.
            "\x03\xff\x00\x00\x00", // Truncated payload with valid digest.
        },
    });
}

fn fuzzState(_: void, smith: *Smith) !void {
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    try emu.init("EEPROM_V", .{});
    const codec = gba.StateCodec.init(emu);
    const state = try codec.saveAlloc(allocator);
    defer allocator.free(state);

    // Keep the destination distinct so a partial restore is observable.
    emu.machine.cpu.registers[0] = 0x12345678;
    const before = try codec.saveAlloc(allocator);
    defer allocator.free(before);

    var input: [5]u8 = undefined;
    smith.bytes(&input);
    const mode = input[0] & 3;
    const index = std.mem.readInt(u32, input[1..5], .little);
    // Seven magic bytes, version, cartridge identity and payload digest.
    const payload = state[72..];
    var data = state;
    switch (mode) {
        0 => data = state[0 .. index % 72],
        1, 2 => {
            const offset = index % payload.len;
            const bytes = payload[offset..][0..@min(16, payload.len - offset)];
            const first = bytes[0];
            smith.bytes(bytes);
            if (first == bytes[0]) bytes[0] ^= 1;
        },
        3 => data = state[0 .. 72 + index % payload.len],
        else => unreachable,
    }
    if (mode >= 2) std.crypto.hash.Blake3.hash(data[72..], state[40..72], .{});

    if (codec.load(allocator, data)) |_| {
        try testing.expectEqual(2, mode);
        const round_trip = try codec.saveAlloc(allocator);
        defer allocator.free(round_trip);
        try codec.load(allocator, round_trip);
    } else |err| {
        switch (err) {
            error.InvalidState, error.EndOfStream, error.DamagedState => {},
            else => return err,
        }
        if (mode == 1) try testing.expectEqual(error.DamagedState, err);
        const after = try codec.saveAlloc(allocator);
        defer allocator.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
}

test "fuzz cartridge EEPROM command lengths and block writes" {
    try testing.fuzz({}, fuzzEeprom, .{
        .corpus = &.{
            "\x49\xbf\x01\x02\x03\x04\x05\x06\x07\x08\x00", // 73 bits, last 512-byte chip block
            "\x51\x83\xff\x01\x02\x03\x04\x05\x06\x07\x08\x00", // 81 bits, last 8 KiB chip block
            "\x51\x80\x00" ++ "\xff" ** 9, // Invalid stop bit
            "\x09\xc0\x00",
            "\x11\xff\xff\x80",
            "\xff" ** 17,
        },
    });
}

fn fuzzEeprom(_: void, smith: *Smith) !void {
    var input: [17]u8 = undefined;
    smith.bytes(&input);
    const count = input[0];
    const command = input[1..];
    var save: gba.SaveMemory = .{ .kind = .eeprom };
    save.beginEepromCommand();
    for (0..count) |i| {
        const byte = command[(i / 8) % command.len];
        save.shiftEepromCommand(byte >> @intCast(7 - i % 8));
    }
    save.finishEepromCommand(count, 0);

    // A write must contain a 10 prefix, a complete address, eight data
    // bytes and a zero stop bit. Invalid commands must leave the chip erased.
    const start: usize = if (count == 73) 1 else 2;
    if ((count == 73 or count == 81) and command[0] >> 6 == 2 and command[start + 8] & 0x80 == 0) {
        const blocks: usize = if (count == 73) 64 else 1024;
        const address = if (count == 73) command[0] else std.mem.readInt(u16, command[0..2], .big);
        const offset = (address % blocks) * 8;
        try testing.expectEqual(blocks * 8, save.bytes().len);
        try testing.expectEqualSlices(u8, command[start..][0..8], save.bytes()[offset..][0..8]);
    } else {
        try testing.expect(!save.dirty);
        try testing.expect(std.mem.allEqual(u8, &save.storage, 0xff));
    }
}
