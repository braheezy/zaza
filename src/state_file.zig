//! Desktop save states. See docs/input.md for the disk format.
const std = @import("std");
const Emulator = @import("libzaza").Emulator;
const Machine = @TypeOf(@as(Emulator, undefined).machine);
const Bus = @TypeOf(@as(Machine, undefined).bus);
const Audio = @TypeOf(@as(Bus, undefined).audio);
const Store = @This();
const Hash = std.crypto.hash.Blake3;
const magic = "ZAZAST\x00";
pub const slots = 4; // Quick plus three numbered slots.
const names = [slots][]const u8{ "Quick.state", "1.state", "2.state", "3.state" };

directory: []const u8,
identity: [32]u8,
occupied: [slots]bool,

pub fn init(arena: std.mem.Allocator, io: std.Io, root: []const u8, machine: *Emulator, kind: @import("libzaza").SaveMemory.Kind) !Store {
    const bus = &machine.machine.bus;
    var hash = Hash.init(.{});
    hash.update(bus.bios.?);
    hash.update(&.{@intFromEnum(kind)});
    hash.update(bus.rom);
    var id: [32]u8 = undefined;
    hash.final(&id);
    const directory = try std.fmt.allocPrint(arena, "{s}/{x}", .{ root, &id });
    var store: Store = .{ .directory = directory, .identity = id, .occupied = @splat(false) };
    if (std.Io.Dir.cwd().openDir(io, directory, .{})) |dir| {
        defer dir.close(io);
        for (names, 0..) |name, i| {
            dir.access(io, name, .{}) catch continue;
            store.occupied[i] = true;
        }
    } else |_| {}
    return store;
}

pub fn save(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator) !void {
    var data: std.Io.Writer.Allocating = .init(gpa);
    defer data.deinit();
    try transferMachine(&data.writer, &machine.machine);
    var digest: [32]u8 = undefined;
    Hash.hash(data.written(), &digest, .{});
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.directory, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, names[slot], .{ .replace = true });
    defer file.deinit(io);
    const version: u8 = if (machine.machine.bus.power_mode == .stop) 2 else 1;
    for ([_][]const u8{ magic, &.{version}, &self.identity, &digest, data.written() }) |part| {
        try file.file.writeStreamingAll(io, part);
    }
    try file.file.sync(io);
    try file.replace(io);
    self.occupied[slot] = true;
}

pub fn load(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, self.directory, .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, names[slot], gpa, .limited(2 * 1024 * 1024));
    defer gpa.free(data);
    var reader = std.Io.Reader.fixed(data);
    if (!std.mem.eql(u8, try reader.take(magic.len), magic)) return error.UnsupportedStateVersion;
    const version = try reader.takeByte();
    if (version != 1 and version != 2) return error.UnsupportedStateVersion;
    if (!std.mem.eql(u8, try reader.take(32), &self.identity)) return error.DifferentCartridge;
    const expected = try reader.take(32);
    var digest: [32]u8 = undefined;
    Hash.hash(data[reader.seek..], &digest, .{});
    if (!std.mem.eql(u8, expected, &digest)) return error.DamagedState;
    const next = try gpa.create(Emulator);
    defer gpa.destroy(next);
    next.* = machine.*; // Preserve this process's ROM, BIOS and audio sink.
    try transferMachine(&reader, &next.machine);
    if (version == 1 and next.machine.bus.power_mode == .stop) return error.InvalidState;
    if (reader.seek != data.len) return error.InvalidState;
    const old = machine.saveMemory();
    const restored = next.saveMemory();
    restored.dirty = old.dirty or !std.mem.eql(u8, old.bytes(), restored.bytes());
    machine.* = next.*;
}

pub fn remove(self: *Store, io: std.Io, slot: usize) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, self.directory, .{});
    defer dir.close(io);
    try dir.deleteFile(io, names[slot]);
    self.occupied[slot] = false;
}

fn transferMachine(stream: anytype, machine: *Machine) !void {
    try transfer(stream, machine);
    // Only Matrix cartridges have an extension, so existing states keep their layout.
    if (machine.bus.matrix) |*matrix| {
        try transfer(stream, matrix);
        if (@TypeOf(stream) == *std.Io.Reader and !matrix.validMappings()) return error.InvalidState;
    }
}

// Encode fields in declaration order without native padding or host pointers.
// Instantiating this with a Reader or Writer keeps the two layouts identical.
fn transfer(stream: anytype, value: anytype) !void {
    const T = @TypeOf(value.*);
    const reading = @TypeOf(stream) == *std.Io.Reader;
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.fields) |f| {
            if (comptime T == Machine and std.mem.eql(u8, f.name, "scanline_cache")) {
                // The wire format carries the completed RGB rows. Rebuild reuse data on demand.
                if (reading) value.scanline_cache = .{};
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "cartridge_profile")) {
                // The destination already has the profile for this immutable cartridge.
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "irq_access_deadline")) {
                // Recalculate this deadline when an ARM batch starts.
                if (reading) value.irq_access_deadline = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "oam_latch")) {
                if (reading) value.oam_latch = .untracked;
            } else if (comptime T == Bus and (std.mem.eql(u8, f.name, "bg_vram_revision") or
                std.mem.eql(u8, f.name, "obj_vram_revision")))
            {
                if (reading) @field(value.*, f.name) = 0;
            } else if (comptime !(T == Bus and
                (std.mem.eql(u8, f.name, "rom") or std.mem.eql(u8, f.name, "bios") or
                    std.mem.eql(u8, f.name, "matrix"))) and
                !(T == Audio and std.mem.eql(u8, f.name, "capture")))
            {
                try transfer(stream, &@field(value.*, f.name));
            }
        },
        .array => |a| if (a.child == u8) {
            if (reading) try stream.readSliceAll(value) else try stream.writeAll(value);
        } else {
            for (value) |*item| try transfer(stream, item);
        },
        .int => |info| {
            const Wire = @Int(info.signedness, @divTrunc(info.bits + 7, 8) * 8);
            if (reading) {
                value.* = std.math.cast(T, try stream.takeInt(Wire, .little)) orelse return error.InvalidState;
            } else try stream.writeInt(Wire, value.*, .little);
        },
        .bool => if (reading) {
            value.* = switch (try stream.takeByte()) {
                0 => false,
                1 => true,
                else => return error.InvalidState,
            };
        } else try stream.writeByte(@intFromBool(value.*)),
        .@"enum" => {
            var tag: std.meta.Tag(T) = undefined;
            if (!reading) tag = @intFromEnum(value.*);
            try transfer(stream, &tag);
            if (reading) value.* = std.enums.fromInt(T, tag) orelse return error.InvalidState;
        },
        .optional => {
            var present = if (reading) false else value.* != null;
            try transfer(stream, &present);
            if (reading) value.* = if (present) @as(@typeInfo(T).optional.child, undefined) else null;
            if (present) try transfer(stream, &value.*.?);
        },
        else => @compileError("Missing state encoding for " ++ @typeName(T)),
    }
}

test "desktop state data excludes runtime caches and the cartridge execution profile" {
    var emulator: Emulator = undefined;
    try emulator.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    var original: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer original.deinit();
    try transfer(&original.writer, &emulator.machine);

    emulator.machine.cartridge_profile = .advance_wars_2_usa;
    emulator.machine.scanline_cache.valid.set(0);
    emulator.machine.bus.bg_vram_revision = 42;
    emulator.machine.bus.obj_vram_revision = 43;
    emulator.machine.bus.irq_access_deadline = 100;
    var cached: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer cached.deinit();
    try transfer(&cached.writer, &emulator.machine);
    try std.testing.expectEqualSlices(u8, original.written(), cached.written());

    var reader = std.Io.Reader.fixed(original.written());
    try transfer(&reader, &emulator.machine);
    try std.testing.expectEqual(original.written().len, reader.seek);
    try std.testing.expectEqual(.advance_wars_2_usa, emulator.machine.cartridge_profile);
    try std.testing.expect(!emulator.machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(@as(u64, 0), emulator.machine.bus.bg_vram_revision);
    try std.testing.expectEqual(@as(u64, 0), emulator.machine.bus.obj_vram_revision);
    try std.testing.expectEqual(@as(u64, 0), emulator.machine.bus.irq_access_deadline);
}

test "Matrix states restore ROM mappings and pending register writes" {
    const allocator = std.testing.allocator;
    const rom = try allocator.alloc(u8, @import("libzaza").max_rom_size);
    defer allocator.free(rom);
    @memset(rom, 0);
    const emulator = try allocator.create(Emulator);
    defer allocator.destroy(emulator);
    try std.testing.expectError(error.RomTooLarge, emulator.init(rom, .{}));

    const high_sector = 0x0200_0000;
    rom[0xAC..][0..4].* = "MSKE".*;
    rom[0x200..][0..4].* = .{ 0x11, 0x22, 0x33, 0x44 };
    rom[high_sector..][0..4].* = .{ 0x55, 0x66, 0x77, 0x88 };
    try emulator.init(rom, .{});
    const bus = &emulator.machine.bus;
    const mapped_address = Bus.rom_base + 0x1000;
    const registers = 0x0880_0180;
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.readData(u32, mapped_address));
    bus.writeData(u32, registers + 4, high_sector);
    bus.writeData(u32, registers + 8, mapped_address);
    bus.writeData(u16, registers + 12, 1);
    bus.writeData(u16, registers, 0x11);
    try std.testing.expectEqual(@as(u32, 0x8877_6655), bus.readData(u32, mapped_address));
    try std.testing.expectEqual(
        [2]u32{ 0x6655, 0x8877 },
        bus.fetchThumbPair(mapped_address),
    );

    // A save can occur after a register write and before the next mapping command.
    bus.writeData(u32, registers + 4, 0x200);
    var data: std.Io.Writer.Allocating = .init(allocator);
    defer data.deinit();
    try transferMachine(&data.writer, &emulator.machine);

    bus.writeData(u32, registers, 1);
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.readData(u32, mapped_address));
    bus.writeData(u32, registers + 4, 0);
    var reader = std.Io.Reader.fixed(data.written());
    try transferMachine(&reader, &emulator.machine);
    try std.testing.expectEqual(data.written().len, reader.seek);
    try std.testing.expectEqual(@as(u32, 0x8877_6655), bus.readData(u32, mapped_address));
    bus.writeData(u32, registers, 1);
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.readData(u32, mapped_address));
}

test "STOP preserves suspended clocks across input and a disk round trip" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{temp.sub_path});
    defer gpa.free(root);
    const emu = try gpa.create(Emulator);
    defer gpa.destroy(emu);
    // ARM SWI 3, MOV r4, #42, B . (the marker executes after the BIOS returns).
    const rom = [_]u8{ 0, 0, 3, 0xEF, 42, 0x40, 0xA0, 0xE3, 0xFE, 0xFF, 0xFF, 0xEA };
    try emu.init(&rom, .{});
    const bus = &emu.machine.bus;
    const keypad = 1 << 12;
    const shoulders = (1 << 8) | (1 << 9);
    const chord = shoulders | (1 << 2);
    bus.writeData(u16, Bus.keycnt_address, 0xC000 | chord);
    bus.writeData(u16, Bus.ie_address, keypad | 1);
    bus.writeData(u32, 0x0400_0100, 0x0080_0000); // Free-running timer.
    bus.requestInterrupt(1); // Pending, enabled VBlank cannot wake STOP.
    try emu.runFrame(0);
    try std.testing.expectEqual(.stop, bus.power_mode);
    const cycle = emu.machine.elapsed_cycles;
    const timer = bus.readData(u16, 0x0400_0100);
    const phase = bus.audio.sample_phase;
    const pc = emu.instructionAddress();

    var store = try Store.init(gpa, io, root, emu, .none);
    defer gpa.free(store.directory);
    try store.save(gpa, io, 0, emu);
    for (0..2) |_| {
        try emu.runFrame(shoulders);
        try emu.stepTimed();
        try std.testing.expectEqual(cycle, emu.machine.elapsed_cycles);
        try std.testing.expectEqual(timer, bus.readData(u16, 0x0400_0100));
        try std.testing.expectEqual(phase, bus.audio.sample_phase);
        try std.testing.expectEqual(pc, emu.instructionAddress());

        try emu.runFrame(chord);
        try std.testing.expectEqual(.running, bus.power_mode);
        try std.testing.expectEqual(@as(u32, 42), emu.machine.cpu.registers[4]);
        try std.testing.expect(bus.irq_flags & keypad != 0); // IME is off, so IF remains visible.
        try store.load(gpa, io, 0, emu);
        try std.testing.expectEqual(.stop, bus.power_mode);
    }
    bus.writeData(u16, Bus.ie_address, 1);
    try emu.runFrame(chord);
    try std.testing.expectEqual(cycle, emu.machine.elapsed_cycles);
    try std.testing.expectEqual(.stop, bus.power_mode);
}
