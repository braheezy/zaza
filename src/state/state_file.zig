//! Desktop save states. See agents/input.md for the disk format.
const std = @import("std");
const Emulator = @import("libzaza").Emulator;
const Machine = @TypeOf(@as(Emulator, undefined).machine);
const Bus = @TypeOf(@as(Machine, undefined).bus);
const Audio = @TypeOf(@as(Bus, undefined).audio);
const Store = @This();
const Hash = std.crypto.hash.Blake3;
const magic = "ZAZAST\x00";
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

pub fn cartridgeIdentity(machine: *Emulator, kind: @import("libzaza").SaveMemory.Kind) [32]u8 {
    const bus = &machine.machine.bus;
    return imageIdentity(bus.rom, bus.bios.?, kind);
}

pub fn imageIdentity(rom: []const u8, bios: []const u8, kind: @import("libzaza").SaveMemory.Kind) [32]u8 {
    var hash = Hash.init(.{});
    hash.update(bios);
    hash.update(&.{@intFromEnum(kind)});
    hash.update(rom);
    var id: [32]u8 = undefined;
    hash.final(&id);
    return id;
}

pub fn save(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator) !void {
    return self.saveSlot(gpa, io, slot, machine, .replace);
}

pub const SaveMode = enum { exclusive, replace };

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
    var data: std.Io.Writer.Allocating = .init(gpa);
    defer data.deinit();
    try encode(&data, self.identity, machine);
    var file = try dir.createFileAtomic(io, name, .{ .replace = mode == .replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data.written());
    try file.file.sync(io);
    switch (mode) {
        .exclusive => try file.link(io),
        .replace => try file.replace(io),
    }
}

pub fn encode(data: *std.Io.Writer.Allocating, identity: [32]u8, machine: *Emulator) !void {
    const writer = &data.writer;
    const bus = &machine.machine.bus;
    const Peripheral = @import("libzaza").Peripheral;
    var custom = false;
    inline for (comptime std.meta.tags(Peripheral)) |p| {
        if ((@field(bus, @tagName(p)) != null) != p.detected(bus.rom)) custom = true;
    }
    const raster_origin = !std.meta.eql(bus.display_registers.affine_bias, @as([2][2]i32, @splat(@splat(0))));
    const version: u8 = if (raster_origin) 14 else if (bus.serial.gate) |gate| (if (gate.kind == .original) @as(u8, 12) else 13) else if (bus.gyro != null) 11 else if (custom) 10 else if (bus.rumble != null)
        (if (bus.rtc != null) @as(u8, 9) else 8)
    else if (bus.tilt != null)
        (if (bus.rtc != null) @as(u8, 7) else 6)
    else if (bus.solar != null)
        (if (bus.rtc != null) @as(u8, 5) else 4)
    else if (bus.rtc != null) 3 else if (bus.power_mode == .stop) 2 else 1;
    try writer.writeAll(magic);
    try writer.writeByte(version);
    try writer.writeAll(&identity);
    const digest_offset = writer.end;
    try writer.splatByteAll(0, 32);
    if (version >= 10) {
        const wiring: Wiring = .{
            .gyro = bus.gyro != null,
            .rtc = bus.rtc != null,
            .solar = bus.solar != null,
            .tilt = bus.tilt != null,
            .rumble = bus.rumble != null,
            .gate = version >= 14 and bus.serial.gate != null,
        };
        try writer.writeByte(@bitCast(wiring));
    }
    try transferMachine(writer, &machine.machine);
    if (machine.machine.bus.rtc) |*rtc| try transfer(writer, rtc);
    if (bus.solar) |*solar| try transfer(writer, solar);
    if (bus.tilt) |*tilt| try transfer(writer, tilt);
    if (bus.rumble) |*r| try transfer(writer, r);
    if (bus.gyro) |*g| try transfer(writer, g);
    if (bus.serial.gate) |*gate| {
        if (version >= 13) try transfer(writer, &gate.kind);
        try transfer(writer, gate);
    }
    if (version >= 14) try transfer(writer, &bus.display_registers.affine_bias);
    const bytes = data.written();
    Hash.hash(bytes[digest_offset + 32 ..], bytes[digest_offset..][0..32], .{});
}

pub fn load(self: *Store, gpa: std.mem.Allocator, io: std.Io, slot: usize, machine: *Emulator) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, self.directory, .{});
    defer dir.close(io);
    try self.readState(dir, names[slot], gpa, io, machine);
}

pub fn readState(self: *const Store, dir: std.Io.Dir, name: []const u8, gpa: std.mem.Allocator, io: std.Io, machine: *Emulator) !void {
    const data = try dir.readFileAlloc(io, name, gpa, .limited(2 * 1024 * 1024));
    defer gpa.free(data);
    try decodeWithHardware(gpa, self.identity, machine, data, self.recorded_hardware);
}

const Wiring = packed struct(u8) {
    rtc: bool,
    solar: bool,
    tilt: bool,
    rumble: bool,
    gyro: bool = false,
    gate: bool = false,
    reserved: u2 = 0,
};

pub fn decode(gpa: std.mem.Allocator, identity: [32]u8, machine: *Emulator, data: []const u8) !void {
    return decodeWithHardware(gpa, identity, machine, data, false);
}

pub fn decodeWithHardware(gpa: std.mem.Allocator, identity: [32]u8, machine: *Emulator, data: []const u8, recorded: bool) !void {
    var reader = std.Io.Reader.fixed(data);
    if (!std.mem.eql(u8, try reader.take(magic.len), magic)) return error.UnsupportedStateVersion;
    const version = try reader.takeByte();
    if (version < 1 or version > 14) return error.UnsupportedStateVersion;
    if (!std.mem.eql(u8, try reader.take(32), &identity)) return error.DifferentCartridge;
    const expected = try reader.take(32);
    var digest: [32]u8 = undefined;
    Hash.hash(data[reader.seek..], &digest, .{});
    if (!std.mem.eql(u8, expected, &digest)) return error.DamagedState;
    const next = try gpa.create(Emulator);
    defer gpa.destroy(next);
    next.* = machine.*; // Preserve this process's ROM, BIOS and audio sink.
    const wiring: Wiring = if (version >= 10) @bitCast(try reader.takeByte()) else .{
        .rtc = version == 3 or version == 5 or version == 7 or version == 9,
        .solar = version == 4 or version == 5,
        .tilt = version == 6 or version == 7,
        .rumble = version == 8 or version == 9,
    };
    if (wiring.reserved != 0 or (version < 14 and wiring.gate) or
        (version < 12 and wiring.gyro != (version == 11))) return error.InvalidState;
    const bus = &next.machine.bus;
    if (recorded) {
        inline for (comptime std.meta.tags(@import("libzaza").Peripheral)) |p| {
            @field(bus, @tagName(p)) = if (@field(wiring, @tagName(p))) .{} else null;
        }
    }
    try transfer(&reader, &next.machine);
    if (version <= 3 and reader.bufferedLen() != 0) {
        // Some v1–v3 builds serialized the IRQ cache before the mapper and RTC.
        // Probe a copy so cache-free states keep their hardware extensions intact.
        var probe = reader;
        var discarded: @FieldType(Machine, "irq_cache") = undefined;
        if (transfer(&probe, &discarded)) |_| reader = probe else |_| {}
    }
    try transferMapper(&reader, &next.machine);
    if (wiring.rtc) {
        next.machine.bus.rtc = .{ .host_driven = if (machine.machine.bus.rtc) |rtc| rtc.host_driven else false };
        const rtc = &next.machine.bus.rtc.?;
        try transfer(&reader, rtc);
        if (rtc.index >= 7 or rtc.battery.weekday_adjust >= 7) return error.InvalidState;
        const len: u3 = switch (rtc.command & 0xfe) {
            0x62 => 1,
            0x64 => 7,
            0x66 => 3,
            else => 0,
        };
        if ((rtc.mode == .read or rtc.mode == .write) and rtc.index >= len) return error.InvalidState;
    } else if (recorded or version >= 4) {
        next.machine.bus.rtc = null;
    } else if (next.machine.bus.rtc) |*rtc| {
        // Older states predate GPIO. Keep the cartridge battery, reset the serial bus.
        rtc.* = .{ .seconds = rtc.seconds, .battery = rtc.battery, .host_driven = rtc.host_driven };
    }
    if (wiring.solar) {
        var solar: @import("libzaza").Solar = .{};
        try transfer(&reader, &solar);
        if (solar.level > 100) return error.InvalidState;
        if (bus.solar != null) bus.solar = solar;
    } else if (bus.solar) |*solar| {
        solar.* = .{ .level = solar.level };
        if (bus.rtc) |rtc| {
            solar.direction = rtc.direction;
            solar.latch = rtc.latch;
            solar.readable = rtc.readable;
        }
    }
    if (wiring.tilt) {
        var tilt: @import("libzaza").Tilt = .{};
        try transfer(&reader, &tilt);
        if (@abs(tilt.input.x) > 100 or @abs(tilt.input.y) > 100) return error.InvalidState;
        if (bus.tilt != null) bus.tilt = tilt;
    } else if (bus.tilt != null) bus.tilt = .{};
    if (wiring.rumble) {
        var rumble: @TypeOf(bus.rumble.?) = .{};
        try transfer(&reader, &rumble);
        if (bus.rumble != null) bus.rumble = rumble;
    } else if (bus.rumble != null) bus.rumble = .{};
    if (wiring.gyro) {
        var gyro: @import("libzaza").Gyro = .{};
        try transfer(&reader, &gyro);
        if (@abs(gyro.rate) > 100) return error.InvalidState;
        if (bus.gyro != null) bus.gyro = gyro;
    } else if (bus.gyro != null) bus.gyro = .{};
    if (wiring.gate or version == 12 or version == 13) {
        bus.serial.gate = .{};
        if (version >= 13) try transfer(&reader, &bus.serial.gate.?.kind);
        try transfer(&reader, &bus.serial.gate.?);
    }
    if (version >= 14) {
        try transfer(&reader, &bus.display_registers.affine_bias);
        for (bus.display_registers.affine_bias) |layer| {
            for (layer) |axis| {
                if (@abs(axis) > 0x0100_0000) return error.InvalidState;
            }
        }
    }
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
    try transferMapper(stream, machine);
}

fn transferMapper(stream: anytype, machine: *Machine) !void {
    // Only Matrix cartridges have an extension, so existing states keep their layout.
    if (machine.bus.matrix) |*matrix| {
        try transfer(stream, matrix);
        if (@TypeOf(stream) == *std.Io.Reader and !matrix.validMappings()) return error.InvalidState;
    }
}

// Encode fields in declaration order without native padding or host pointers.
// Instantiating this with a Reader or Writer keeps the two layouts identical.
fn transfer(stream: anytype, value: anytype) !void {
    @setEvalBranchQuota(2000);
    const T = @TypeOf(value.*);
    const reading = @TypeOf(stream) == *std.Io.Reader;
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.fields) |f| {
            if (comptime T == @FieldType(Bus, "serial") and std.mem.eql(u8, f.name, "link")) {
                if (reading) value.link = null;
            } else if (comptime T == @FieldType(Bus, "serial") and std.mem.eql(u8, f.name, "gate")) {
                if (reading) value.gate = null; // Version 12 appends the gate after cartridge hardware.
            } else if (comptime T == @import("libzaza").BattleChipGate and std.mem.eql(u8, f.name, "kind")) {
                // v13 writes the Gate type explicitly. v12 always uses the original Gate.
            } else if (comptime T == @import("libzaza").Rtc and std.mem.eql(u8, f.name, "host_driven")) {
                // A headless replay always advances the restored clock from emulated cycles.
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "affine_output")) {
                if (reading) value.affine_output = null;
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "irq_cache")) {
                if (reading) value.irq_cache = .{};
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "scanline_cache")) {
                // The wire format carries the completed RGB rows. Rebuild reuse data on demand.
                if (reading) value.scanline_cache = .{};
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "cartridge_profile")) {
                // The destination already has the profile for this immutable cartridge.
            } else if (comptime T == @FieldType(Bus, "display_registers") and std.mem.eql(u8, f.name, "affine_bias")) {
                if (reading) value.affine_bias = @splat(@splat(0)); // Version 14 appends the live origins.
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "observed_read")) {
                // The scheduler installs this observation for one batch.
                if (reading) value.observed_read = null;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "irq_access_deadline")) {
                // Recalculate this deadline when an ARM batch starts.
                if (reading) value.irq_access_deadline = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "bg_palette_dirty")) {
                if (reading) value.bg_palette_dirty = true;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "oam_latch")) {
                if (reading) value.oam_latch = .untracked;
            } else if (comptime T == Bus and (std.mem.eql(u8, f.name, "bg_vram_revision") or
                std.mem.eql(u8, f.name, "obj_vram_revision")))
            {
                if (reading) @field(value.*, f.name) = 0;
            } else if (comptime !(T == Bus and
                (std.mem.eql(u8, f.name, "rom") or std.mem.eql(u8, f.name, "bios") or
                    std.mem.eql(u8, f.name, "gyro") or std.mem.eql(u8, f.name, "rumble") or std.mem.eql(u8, f.name, "tilt") or std.mem.eql(u8, f.name, "solar") or std.mem.eql(u8, f.name, "matrix") or std.mem.eql(u8, f.name, "rtc"))) and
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

test "desktop state data excludes runtime caches and the cartridge execution profile" {
    var emulator: Emulator = undefined;
    try emulator.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    var original: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer original.deinit();
    try transfer(&original.writer, &emulator.machine);

    emulator.machine.cartridge_profile = .advance_wars_2_usa;
    emulator.machine.scanline_cache.valid.set(0);
    emulator.machine.scanline_cache.forced_blank.set(1);
    emulator.machine.scanline_cache.tiled.frame_snapshot_ready = true;
    emulator.machine.scanline_cache.tiled.valid.set(2);
    emulator.machine.irq_cache.last_return = 0x08001234;
    emulator.machine.bus.bg_vram_revision = 42;
    emulator.machine.bus.obj_vram_revision = 43;
    emulator.machine.bus.irq_access_deadline = 100;
    emulator.machine.bus.observed_read = Bus.keyinput_address;
    var cached: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer cached.deinit();
    try transfer(&cached.writer, &emulator.machine);
    try std.testing.expectEqualSlices(u8, original.written(), cached.written());

    var reader = std.Io.Reader.fixed(original.written());
    try transfer(&reader, &emulator.machine);
    try std.testing.expectEqual(original.written().len, reader.seek);
    try std.testing.expectEqual(.advance_wars_2_usa, emulator.machine.cartridge_profile);
    try std.testing.expect(!emulator.machine.scanline_cache.valid.isSet(0));
    try std.testing.expect(!emulator.machine.scanline_cache.forced_blank.isSet(1));
    try std.testing.expect(!emulator.machine.scanline_cache.tiled.frame_snapshot_ready);
    try std.testing.expect(!emulator.machine.scanline_cache.tiled.valid.isSet(2));
    try std.testing.expectEqual(null, emulator.machine.irq_cache.last_return);
    try std.testing.expectEqual(@as(u64, 0), emulator.machine.bus.bg_vram_revision);
    try std.testing.expectEqual(@as(u64, 0), emulator.machine.bus.obj_vram_revision);
    try std.testing.expectEqual(@as(u64, 0), emulator.machine.bus.irq_access_deadline);
    try std.testing.expectEqual(null, emulator.machine.bus.observed_read);
}

test "affine raster state preserves live origins and optional Gate wiring" {
    const a = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const identity = cartridgeIdentity(&machine, .none);
    var data: std.Io.Writer.Allocating = .init(a);
    defer data.deinit();
    try encode(&data, identity, &machine);
    try std.testing.expectEqual(1, data.written()[magic.len]);
    bus.display_registers.affine_bias = .{ .{ -256, 512 }, .{ 0, -128 } };
    try decode(a, identity, &machine, data.written());
    try std.testing.expectEqualDeep(@as([2][2]i32, @splat(@splat(0))), bus.display_registers.affine_bias);
    for ([_]bool{ false, true }) |with_gate| {
        const bias: [2][2]i32 = .{ .{ -256, 512 }, .{ 0, -128 } };
        bus.display_registers.affine_bias = bias;
        bus.serial.gate = if (with_gate) .{} else null;
        data.writer.end = 0;
        try encode(&data, identity, &machine);
        try std.testing.expectEqual(14, data.written()[magic.len]);
        bus.display_registers.affine_bias = @splat(@splat(0));
        bus.serial.gate = null;
        try decode(a, identity, &machine, data.written());
        try std.testing.expectEqualDeep(bias, bus.display_registers.affine_bias);
        try std.testing.expectEqual(with_gate, bus.serial.gate != null);
    }
}

test "version 3 restores the RTC after an older IRQ cache and rebuilds the cache" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    try emu.init("SIIRTC_V", .{});
    emu.machine.bus.rtc.?.seconds += 12345;
    const seconds = emu.machine.bus.rtc.?.seconds;
    const id = cartridgeIdentity(emu, .none);
    var data: std.Io.Writer.Allocating = .init(a);
    defer data.deinit();
    try data.writer.writeAll(magic ++ "\x03");
    try data.writer.writeAll(&id);
    const digest_offset = data.writer.end;
    try data.writer.splatByteAll(0, 32);
    try transfer(&data.writer, &emu.machine);
    var cache = std.mem.zeroes(@FieldType(Machine, "irq_cache"));
    cache.last_return = 0x08001234;
    try transfer(&data.writer, &cache);
    try transfer(&data.writer, &emu.machine.bus.rtc.?);
    const bytes = data.written();
    Hash.hash(bytes[digest_offset + 32 ..], bytes[digest_offset..][0..32], .{});

    emu.machine.bus.rtc.?.seconds = 0;
    emu.machine.irq_cache.last_return = 0x08005678;
    try decode(a, id, emu, bytes);
    try std.testing.expectEqual(seconds, emu.machine.bus.rtc.?.seconds);
    try std.testing.expectEqual(null, emu.machine.irq_cache.last_return);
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

test "solar GPIO latches light per measurement and restores midway through a conversion" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    var rom = [_]u8{0} ** 256;
    const id = [_]u8{0} ** 32;
    try emu.init(&rom, .{});
    const bus = &emu.machine.bus;
    try std.testing.expect(bus.solar == null);
    @memcpy(rom[0xac..0xb0], "U32E");
    const data = 0x080000c4;
    for ([_]bool{ true, false }) |rtc| {
        try emu.init(&rom, .{ .rtc_enabled = rtc });
        bus.writeData(u16, data + 4, 1);
        bus.writeData(u16, data + 2, 7);
        bus.solar.?.level = 100;
        bus.writeData(u16, data, 2);
        bus.writeData(u16, data, 0);
        bus.solar.?.level = 0;
        for (0..49) |_| {
            bus.writeData(u16, data, 1);
            bus.writeData(u16, data, 0);
        }
        var bytes: std.Io.Writer.Allocating = .init(a);
        defer bytes.deinit();
        try encode(&bytes, id, emu);
        for (0..2) |_| {
            try std.testing.expectEqual(0, bus.readData(u16, data) & 8);
            bus.writeData(u16, data, 1);
            try std.testing.expectEqual(8, bus.readData(u16, data) & 8);
            bus.writeData(u16, data, 2);
            try std.testing.expectEqual(233, bus.solar.?.threshold);
            bus.writeData(u16, data, 4);
            bus.writeData(u16, data, 5);
            try std.testing.expectEqual(0, bus.solar.?.count);
            try decode(a, id, emu, bytes.written());
        }
        if (rtc) {
            // A pre-solar Boktai state retains the shared GPIO register values.
            bus.solar = null;
            bus.writeData(u16, data, 4);
            var legacy: std.Io.Writer.Allocating = .init(a);
            defer legacy.deinit();
            try encode(&legacy, id, emu);
            bus.solar = .{};
            try decode(a, id, emu, legacy.written());
            try std.testing.expectEqual(4, bus.readData(u16, data));
            try std.testing.expectEqual(7, bus.readData(u16, data + 2));
        }
    }
}

test "tilt cartridge samples both axes together and restores a pending conversion" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    var rom = [_]u8{0} ** 256;
    @memcpy(rom[0xac..0xb0], "KYGE");
    try emu.init(&rom, .{});
    const bus = &emu.machine.bus;
    const base = 0x0e008000;
    bus.tilt.?.input = .{ .x = 100, .y = -100 };
    bus.writeData(u8, base, 0x55);
    const id = [_]u8{0} ** 32;
    var encoded: std.Io.Writer.Allocating = .init(a);
    defer encoded.deinit();
    try encode(&encoded, id, emu);
    for (0..2) |_| {
        bus.writeData(u8, base + 0x100, 0xaa);
        bus.tilt.?.input = .{};
        bus.writeData(u8, base + 0x100, 0xaa); // A second write alone cannot resample.
        try std.testing.expectEqual(0xc0, bus.readData(u8, base + 0x200));
        try std.testing.expectEqual(0x82, bus.readData(u8, base + 0x300));
        try std.testing.expectEqual(0x80, bus.readData(u8, base + 0x400));
        try std.testing.expectEqual(0x04, bus.readData(u8, base + 0x500));
        try decode(a, id, emu, encoded.written());
    }
}

test "cartridge rumble observes a short in-game pulse and restores GPIO" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    var rom = [_]u8{0} ** 256;
    const data = 0x080000c4;
    for ([_]u32{
        0xe59f0014, // ldr r0, [pc, #20] (GPIO data address)
        0xe3a01008, // mov r1, #8
        0xe1c010b2, // strh r1, [r0, #2] (pin 3 is an output)
        0xe1c010b0, // strh r1, [r0] (motor on)
        0xe3a01000, // mov r1, #0
        0xe1c010b0, // strh r1, [r0] (motor off)
        0xeafffffe, // b .
        data,
    }, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
    try emu.init(&rom, .{});
    const bus = &emu.machine.bus;
    try std.testing.expect(bus.rumble == null);
    @memcpy(rom[0xac..0xb0], "V49E");
    for ([_]bool{ false, true }) |rtc| {
        try emu.init(&rom, .{ .rtc_enabled = rtc });
        try emu.runFrame(0);
        try std.testing.expectEqual(1, bus.rumble.?.starts);
        try std.testing.expect(!bus.rumble.?.active());
        bus.writeData(u16, data + 4, 1);
        bus.writeData(u16, data, 8);
        try std.testing.expectEqual(8, bus.readData(u16, data) & 8);
        var bytes: std.Io.Writer.Allocating = .init(a);
        defer bytes.deinit();
        const id = [_]u8{0} ** 32;
        try encode(&bytes, id, emu);
        bus.writeData(u16, data + 2, 0);
        try std.testing.expect(!bus.rumble.?.active());
        try decode(a, id, emu, bytes.written());
        try std.testing.expect(bus.rumble.?.active());
        try std.testing.expectEqual(2, bus.rumble.?.starts);
    }
}

test "gyro cartridge clocks a latched rate alongside rumble and resumes mid-read" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    var rom = [_]u8{0} ** 256;
    @memcpy(rom[0xac..0xb0], "RZWE");
    try emu.init(&rom, .{});
    const bus = &emu.machine.bus;
    const data = 0x080000c4;
    const id = [_]u8{0} ** 32;
    bus.writeData(u16, data + 4, 1);
    bus.writeData(u16, data + 2, 0xb);
    for ([_]i8{ -100, 0, 100 }, [_]u16{ 0x380, 0x6c0, 0xa00 }) |rate, expected| {
        bus.gyro.?.rate = rate;
        bus.writeData(u16, data, 11); // start + clock + rumble
        bus.writeData(u16, data, 10);
        bus.gyro.?.rate = -rate;
        var word: u16 = 0;
        for (0..16) |bit| {
            if (bit == 7) {
                var bytes: std.Io.Writer.Allocating = .init(a);
                defer bytes.deinit();
                try encode(&bytes, id, emu);
                bus.gyro = null;
                try decodeWithHardware(a, id, emu, bytes.written(), true);
            }
            word = (word << 1) | (bus.readData(u16, data) >> 2 & 1);
            bus.writeData(u16, data, 8);
            bus.writeData(u16, data, 10);
        }
        try std.testing.expectEqual(expected, word);
        try std.testing.expect(bus.rumble.?.active());
    }
    bus.writeData(u16, data, 0);
    try std.testing.expect(!bus.rumble.?.active());
}

test "BattleChip Gate resumes a transfer from disk and older states disconnect it" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    try emu.init(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 }, .{});
    var old: std.Io.Writer.Allocating = .init(a);
    defer old.deinit();
    const identity = [_]u8{0} ** 32;
    try encode(&old, identity, emu);
    const bus = &emu.machine.bus;
    for (std.enums.values(@import("libzaza").BattleChipGate.Kind)) |kind| {
        bus.serial.selectGate(.{ .kind = kind, .id = 296 });
        bus.writeData(u16, 0x04000134, 0);
        bus.writeData(u16, 0x0400012a, 0x8fff);
        bus.writeData(u16, 0x04000128, 0x6083);
        _ = bus.serial.advance(4000);
        var saved: std.Io.Writer.Allocating = .init(a);
        defer saved.deinit();
        try encode(&saved, identity, emu);
        bus.serial.setChip(null);
        try decode(a, identity, emu, saved.written());
        try std.testing.expectEqual(@as(?u16, 296), bus.serial.chip());
        try std.testing.expectEqual(1 << 7, bus.serial.advance(1755));
        try std.testing.expectEqual((@as(u32, @intFromEnum(kind)) << 16) | 0x8fff, bus.readData(u32, 0x04000120));
        try std.testing.expectEqual(.header, bus.serial.gate.?.phase);
        try decode(a, identity, emu, old.written());
        try std.testing.expectEqual(null, bus.serial.chip());
    }
}
