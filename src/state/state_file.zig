//! Desktop save states. See agents/input.md for the disk format.
const std = @import("std");
const Emulator = @import("libzaza").Emulator;
const Machine = @TypeOf(@as(Emulator, undefined).machine);
const Bus = @TypeOf(@as(Machine, undefined).bus);
const Store = @This();
const Codec = @import("libzaza").StateCodec;
pub const cartridgeIdentity = Codec.cartridgeIdentity;
pub const imageIdentity = Codec.imageIdentity;
pub const encode = Codec.encode;
pub const decode = Codec.decode;
pub const decodeWithHardware = Codec.decodeWithHardware;
pub const slots = 4; // Quick plus three numbered slots.
pub const names = [slots][]const u8{ "Quick.state", "1.state", "2.state", "3.state" };

directory: []const u8,
identity: [32]u8,
occupied: [slots]bool,
recorded_hardware: bool = false,

pub fn init(arena: std.mem.Allocator, io: std.Io, root: []const u8, machine: *Emulator, kind: @import("libzaza").SaveMemory.Kind) !Store {
    const id = cartridgeIdentity(machine, kind);
    const directory = try std.fmt.allocPrint(arena, "{s}/{x}", .{ root, &id });
    var store: Store = .{ .directory = directory, .identity = id, .occupied = @splat(false) };
    store.refresh(io);
    return store;
}

pub fn refresh(store: *Store, io: std.Io) void {
    store.occupied = @splat(false);
    if (std.Io.Dir.cwd().openDir(io, store.directory, .{})) |dir| {
        defer dir.close(io);
        for (names, 0..) |name, i| {
            dir.access(io, name, .{}) catch continue;
            store.occupied[i] = true;
        }
    } else |_| {}
}

pub fn save(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator) !void {
    return self.saveSlot(gpa, io, slot, machine, .replace);
}

pub const SaveMode = Codec.SaveMode;

pub fn saveSlot(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator, mode: SaveMode) !void {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.directory, .{});
    defer dir.close(io);
    try self.writeAtomic(dir, names[slot], gpa, io, machine, mode);
    self.occupied[slot] = true;
}

pub fn writeState(self: *const Store, dir: std.Io.Dir, name: []const u8, gpa: std.mem.Allocator, io: std.Io, machine: *Emulator) !void {
    return self.writeAtomic(dir, name, gpa, io, machine, .replace);
}

fn writeAtomic(self: *const Store, dir: std.Io.Dir, name: []const u8, gpa: std.mem.Allocator, io: std.Io, machine: *Emulator, mode: SaveMode) !void {
    const codec: Codec = .{ .emulator = machine, .identity = self.identity };
    try codec.writeFile(gpa, io, dir, name, mode);
}

pub fn load(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, self.directory, .{});
    defer dir.close(io);
    try self.readState(dir, names[slot], gpa, io, machine);
}

pub fn readState(self: *const Store, dir: std.Io.Dir, name: []const u8, gpa: std.mem.Allocator, io: std.Io, machine: *Emulator) !void {
    const codec: Codec = .{ .emulator = machine, .identity = self.identity, .recorded_hardware = self.recorded_hardware };
    try codec.readFile(gpa, io, dir, name);
}

pub fn remove(self: *Store, io: std.Io, slot: usize) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, self.directory, .{});
    defer dir.close(io);
    try dir.deleteFile(io, names[slot]);
    self.occupied[slot] = false;
}

test "independent players refresh occupied slots after another player saves and deletes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    var first = try Store.init(a, io, root, &machine, .none);
    defer a.free(first.directory);
    var second = first;
    try first.saveSlot(a, io, 1, &machine, .exclusive);
    try std.testing.expectError(error.PathAlreadyExists, second.saveSlot(a, io, 1, &machine, .exclusive));
    try first.saveSlot(a, io, 1, &machine, .replace);
    try std.testing.expect(!second.occupied[1]);
    second.refresh(io);
    try std.testing.expect(second.occupied[1]);
    try second.remove(io, 1);
    first.refresh(io);
    try std.testing.expect(!first.occupied[1]);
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
        // keys.gba observed clear keypad IF after wake. Preserve the pending VBlank.
        try std.testing.expectEqual(@as(u16, 1), bus.irq_flags);
        try store.load(gpa, io, 0, emu);
        try std.testing.expectEqual(.stop, bus.power_mode);
    }
    bus.writeData(u16, Bus.ie_address, 1);
    try emu.runFrame(chord);
    try std.testing.expectEqual(cycle, emu.machine.elapsed_cycles);
    try std.testing.expectEqual(.stop, bus.power_mode);
    try std.testing.expectEqual(@as(u16, 1), bus.irq_flags);
}

test "RTC cartridge serial calendar, minute IRQ and mid-command state round trip" {
    const Driver = struct {
        const data = Bus.rom_base + 0xc4;
        fn send(bus: *Bus, byte: u8) void {
            for (0..8) |n| {
                const pins: u16 = 4 | ((byte >> @intCast(n)) & 1) << 1;
                bus.writeData(u16, data, pins);
                bus.writeData(u16, data, pins | 1);
            }
        }
        fn command(bus: *Bus, byte: u8) void {
            bus.writeData(u16, data, 1);
            bus.writeData(u16, data + 2, 7);
            bus.writeData(u16, data, 5);
            send(bus, byte);
        }
        fn receive(bus: *Bus) u8 {
            bus.writeData(u16, data + 2, 5);
            var result: u8 = 0;
            for (0..8) |n| {
                bus.writeData(u16, data, 4);
                bus.writeData(u16, data, 5);
                const bit: u8 = @truncate((bus.readData(u16, data) >> 1) & 1);
                result |= bit << @intCast(n);
            }
            return result;
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(path);
    var emulator: Emulator = undefined;
    try emulator.init("SIIRTC_V001", .{});
    const bus = &emulator.machine.bus;
    bus.writeData(u16, Driver.data + 4, 1);
    Driver.command(bus, 0x62);
    Driver.send(bus, 0x48);
    Driver.command(bus, @bitReverse(@as(u8, 0x64)));
    for ([_]u8{ 0x24, 2, 0x28, 3, 0x23, 0x59, 0x59 }) |byte| Driver.send(bus, byte);
    bus.advanceWithinDisplayInterval(1 << 24);
    try std.testing.expect(bus.irq_flags & (1 << 13) != 0);
    Driver.command(bus, 0x65);
    try std.testing.expectEqual(@as(u8, 0x24), Driver.receive(bus));
    var store = try Store.init(allocator, io, path, &emulator, .none);
    defer allocator.free(store.directory);
    try store.save(allocator, io, 0, &emulator);
    Driver.command(bus, 0x60);
    try store.load(allocator, io, 0, &emulator);
    for ([_]u8{ 2, 0x29, 4, 0, 0, 0 }) |byte| try std.testing.expectEqual(byte, Driver.receive(bus));
    Driver.command(bus, 0x62);
    Driver.send(bus, 0);
    Driver.command(bus, 0x66);
    for ([_]u8{ 0x81, 0x12, 0x34 }) |byte| Driver.send(bus, byte);
    Driver.command(bus, 0x67);
    try std.testing.expectEqual(@as(u8, 0x81), Driver.receive(bus));
    Driver.command(bus, 0x62);
    Driver.send(bus, 0x40);
    Driver.command(bus, 0x67);
    try std.testing.expectEqual(@as(u8, 0x93), Driver.receive(bus));
    bus.irq_flags = 0;
    Driver.command(bus, 0x6c);
    try std.testing.expect(bus.irq_flags & (1 << 13) != 0);
}
