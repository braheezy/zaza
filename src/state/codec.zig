//! Portable save-state bytes. See agents/input.md for the wire format.
const gba = @import("../lib.zig");
const std = @import("std");
const Emulator = gba.Emulator;
const Machine = @TypeOf(@as(Emulator, undefined).machine);
const Bus = @TypeOf(@as(Machine, undefined).bus);
const Audio = @TypeOf(@as(Bus, undefined).audio);
const Hash = std.crypto.hash.Blake3;
const magic = "ZAZAST\x00";

const StateCodec = @This();
pub const max_size = 2 * 1024 * 1024;

emulator: *Emulator,
identity: [32]u8,
/// Replay hosts can opt into the peripheral configuration stored in the state.
recorded_hardware: bool = false,

/// Bind once after cartridge initialization, before loading battery data can
/// refine the detected EEPROM size. Recreate after replacing the cartridge.
pub fn init(emu: *Emulator) StateCodec {
    return .{ .emulator = emu, .identity = cartridgeIdentity(emu, emu.saveMemory().kind) };
}

/// The caller owns the returned bytes and frees them with allocator.free.
pub fn saveAlloc(self: StateCodec, allocator: std.mem.Allocator) ![]u8 {
    var data: std.Io.Writer.Allocating = .init(allocator);
    defer data.deinit();
    try encode(&data, self.identity, self.emulator);
    return data.toOwnedSlice();
}

/// Validate before replacing live state. Keeps the destination audio sink.
pub fn load(self: StateCodec, allocator: std.mem.Allocator, bytes: []const u8) !void {
    try decodeWithHardware(allocator, self.identity, self.emulator, bytes, self.recorded_hardware);
}

pub const SaveMode = enum { exclusive, replace };

/// Atomically publish a state at a host-selected path.
pub fn writeFile(self: StateCodec, gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, mode: SaveMode) !void {
    var data: std.Io.Writer.Allocating = .init(gpa);
    defer data.deinit();
    try encode(&data, self.identity, self.emulator);
    var file = try dir.createFileAtomic(io, name, .{ .replace = mode == .replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data.written());
    try file.file.sync(io);
    switch (mode) {
        .exclusive => try file.link(io),
        .replace => try file.replace(io),
    }
}

pub fn readFile(self: StateCodec, gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
    const data = try dir.readFileAlloc(io, name, gpa, .limited(max_size));
    defer gpa.free(data);
    try self.load(gpa, data);
}

pub fn cartridgeIdentity(machine: *Emulator, kind: gba.SaveMemory.Kind) [32]u8 {
    const bus = &machine.machine.bus;
    return imageIdentity(bus.rom, bus.bios.?, kind);
}

pub fn imageIdentity(rom: []const u8, bios: []const u8, kind: gba.SaveMemory.Kind) [32]u8 {
    var hash = Hash.init(.{});
    hash.update(bios);
    hash.update(&.{@intFromEnum(kind)});
    hash.update(rom);
    var id: [32]u8 = undefined;
    hash.final(&id);
    return id;
}

pub fn encode(data: *std.Io.Writer.Allocating, identity: [32]u8, machine: *Emulator) !void {
    const writer = &data.writer;
    const bus = &machine.machine.bus;
    const Peripheral = gba.Peripheral;
    var custom = false;
    inline for (comptime std.meta.tags(Peripheral)) |p| {
        if ((@field(bus, @tagName(p)) != null) != p.detected(bus.rom)) custom = true;
    }
    const raster_origin = !std.meta.eql(bus.display_registers.affine_bias, @as([2][2]i32, @splat(@splat(0))));
    const prefetch_flags = prefetchFlags(bus);
    // Older versions infer an active stream from occupancy, while v20
    // requires a nonzero flag byte. V21 also represents an unstarted stream
    // with a partly or fully buffered initial halfword and zero flags.
    const initial_prefetch = bus.cartridge_prefetch.progress != 0 and !bus.cartridge_prefetch.started;
    const version: u8 = if (bus.dma_grant != null or machine.machine.dma_instruction != null) 25 else if (bus.timers.hasStartupOverflow()) 24 else if (bus.sprite_timing.history) 23 else if (bus.dma_irq_pending != 0) 22 else if (bus.iwram_bus_word != 0 or bus.cpu_data_latch != null or initial_prefetch) 21 else if (prefetch_flags != 0) 20 else if (bus.irq_release_mask != 0) 19 else if (bus.display_dma_requests != 0) 18 else if (bus.irq_assert_delay != 0) 17 else if (bus.video_dma_armed) 16 else if (bus.e_reader != null) 15 else if (raster_origin) 14 else if (bus.serial.gate) |gate| (if (gate.kind == .original) @as(u8, 12) else 13) else if (bus.gyro != null) 11 else if (custom) 10 else if (bus.rumble != null)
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
            .scanner = version >= 16 and bus.e_reader != null,
            .video_capture = version >= 17 and bus.video_dma_armed,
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
    if (bus.e_reader) |*scanner| try transfer(writer, scanner);
    if (version >= 17) try writer.writeByte(bus.irq_assert_delay);
    if (version >= 18) try writer.writeByte(bus.display_dma_requests);
    if (version >= 19) try writer.writeByte(bus.irq_release_mask);
    if (version >= 20) try writer.writeByte(prefetch_flags);
    if (version >= 21) {
        try transfer(writer, &bus.iwram_bus_word);
        try transfer(writer, &bus.cpu_data_latch);
    }
    if (version >= 22) try writer.writeByte(bus.dma_irq_pending);
    if (version >= 23) {
        // A v24 state can have a pending timer pulse without sprite history.
        var evaluation = if (bus.sprite_timing.history) bus.sprite_timing else @as(@TypeOf(bus.sprite_timing), .{});
        try transfer(writer, &evaluation);
    }
    if (version >= 25) {
        try transfer(writer, &bus.dma_grant);
        try transfer(writer, &machine.machine.dma_instruction);
    }
    const bytes = data.written();
    Hash.hash(bytes[digest_offset + 32 ..], bytes[digest_offset..][0..32], .{});
}

const Wiring = packed struct(u8) {
    rtc: bool,
    solar: bool,
    tilt: bool,
    rumble: bool,
    gyro: bool = false,
    gate: bool = false,
    scanner: bool = false,
    video_capture: bool = false,
};

pub fn decode(gpa: std.mem.Allocator, identity: [32]u8, machine: *Emulator, data: []const u8) !void {
    return decodeWithHardware(gpa, identity, machine, data, false);
}

pub fn decodeWithHardware(gpa: std.mem.Allocator, identity: [32]u8, machine: *Emulator, data: []const u8, recorded: bool) !void {
    var reader = std.Io.Reader.fixed(data);
    if (!std.mem.eql(u8, try reader.take(magic.len), magic)) return error.UnsupportedStateVersion;
    const version = try reader.takeByte();
    if (version < 1 or version > 25) return error.UnsupportedStateVersion;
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
    if ((version < 17 and wiring.video_capture) or (version < 16 and wiring.scanner) or (version < 14 and wiring.gate) or
        (version < 12 and wiring.gyro != (version == 11))) return error.InvalidState;
    const bus = &next.machine.bus;
    if (recorded) {
        inline for (comptime std.meta.tags(gba.Peripheral)) |p| {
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
        var solar: gba.Solar = .{};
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
        var tilt: gba.Tilt = .{};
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
        var gyro: gba.Gyro = .{};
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
    if (version == 15 or wiring.scanner) {
        const scanner = if (bus.e_reader) |*s| s else return error.InvalidState;
        try transfer(&reader, scanner);
        if (!scanner.valid()) return error.InvalidState;
    } else if (bus.e_reader) |*scanner| scanner.* = .{};
    bus.video_dma_armed = version == 16 or wiring.video_capture;
    if (bus.video_dma_armed and !bus.videoDmaEnabled()) return error.InvalidState;
    if (version >= 17) {
        const delay = try reader.takeByte();
        if (delay > 2 or (version == 17 and delay == 0)) return error.InvalidState;
        if (delay != 0) {
            if (!bus.ime_enabled) return error.InvalidState;
            bus.irq_assert_delay = @intCast(delay);
        }
    }
    if (version >= 18) {
        const mask = try reader.takeByte();
        if (mask > 15 or (version == 18 and mask == 0)) return error.InvalidState;
        if (mask != 0) {
            const deadline = bus.immediate_dma_at orelse return error.InvalidState;
            for (bus.dma.channels, 0..) |channel, index| {
                if (mask & (@as(u8, 1) << @intCast(index)) == 0) continue;
                if (!bus.displayDmaChannel(index) or channel.ready_at < deadline) return error.InvalidState;
            }
        }
        bus.display_dma_requests = @intCast(mask);
    }
    if (version >= 19) {
        const mask = try reader.takeByte();
        if (mask > 7 or (version == 19 and mask == 0)) return error.InvalidState;
        bus.irq_release_mask = @intCast(mask);
    }
    const prefetch = &bus.cartridge_prefetch;
    if (version >= 20) {
        const flags = try reader.takeByte();
        if (flags > 3 or (version == 20 and flags == 0) or
            (flags != 0 and (prefetch.next_address == null or prefetch.halfword_cycles == 0))) return error.InvalidState;
        prefetch.paused = flags & 1 != 0;
        prefetch.started = flags & 2 != 0;
        if (prefetch.paused and prefetch.progress % prefetch.halfword_cycles != 0) return error.InvalidState;
    } else if (prefetch.next_address != null and prefetch.halfword_cycles != 0) {
        // Older versions record occupancy but cannot distinguish an empty
        // paused FIFO from an empty active one.
        prefetch.paused = prefetch.progress == @as(u16, prefetch.halfword_cycles) * 8;
        prefetch.started = prefetch.progress != 0;
    }
    if (version >= 21) {
        try transfer(&reader, &bus.iwram_bus_word);
        try transfer(&reader, &bus.cpu_data_latch);
    }
    if (version >= 22) {
        const pending = try reader.takeByte();
        if ((version == 22 and pending == 0) or pending > 15) return error.InvalidState;
        bus.dma_irq_pending = @intCast(pending);
    }
    if (version >= 23) {
        try transfer(&reader, &bus.sprite_timing);
        if (bus.sprite_timing.history) {
            if (!bus.sprite_timing.valid()) return error.InvalidState;
        } else if (version == 23 or !std.meta.eql(bus.sprite_timing, @as(@TypeOf(bus.sprite_timing), .{}))) {
            return error.InvalidState;
        }
    }
    if (version < 25 and bus.timers.hasStartupOverflow() != (version == 24)) return error.InvalidState;
    if (bus.timers.hasStartupOverflow() and (bus.timers.pending_cycles != 0 or bus.timers.cyclesUntilOverflow() != 1)) return error.InvalidState;
    if (version >= 25) {
        try transfer(&reader, &bus.dma_grant);
        try transfer(&reader, &next.machine.dma_instruction);
        if (bus.dma_grant == null and next.machine.dma_instruction == null) return error.InvalidState;
        if (!bus.validDmaGrant()) return error.InvalidState;
        if (next.machine.dma_instruction) |replay| if (!replay.valid()) return error.InvalidState;
    }
    if (version == 1 and next.machine.bus.power_mode == .stop) return error.InvalidState;
    if (reader.seek != data.len) return error.InvalidState;
    const old = machine.saveMemory();
    const restored = next.saveMemory();
    restored.dirty = old.dirty or !std.mem.eql(u8, old.bytes(), restored.bytes());
    machine.* = next.*;
}

/// Canonical cable state for two peers with matching immutable images.
/// Standalone state files omit the live serial ports and cable timeline.
pub fn linkDigest(allocator: std.mem.Allocator, cable: *gba.LinkCable) ![32]u8 {
    if (cable.count != 2 or cable.wireless != null) return error.InvalidCable;
    var data: std.Io.Writer.Allocating = .init(allocator);
    defer data.deinit();
    const writer = &data.writer;
    try transfer(writer, &cable.target);
    try transfer(writer, &cable.clocks);
    try transfer(writer, &cable.transfer);
    for (cable.players[0..2]) |player| {
        const bus = &player.machine.bus;
        try transferMachine(writer, &player.machine);
        try transfer(writer, &bus.serial.link);
        try transfer(writer, &bus.video_dma_armed);
        try writer.writeByte(bus.display_dma_requests);
        try writer.writeByte(bus.irq_assert_delay);
        try writer.writeByte(bus.irq_release_mask);
        try writer.writeByte(prefetchFlags(bus));
        try transfer(writer, &bus.iwram_bus_word);
        try transfer(writer, &bus.cpu_data_latch);
        try transfer(writer, &bus.display_registers.affine_bias);
        inline for (.{ "rtc", "solar", "tilt", "rumble", "gyro", "e_reader" }) |name| {
            try transfer(writer, &@field(bus, name));
        }
    }
    // Preserve the previous digest when neither player has a DMA completion
    // in flight. The packed mask distinguishes the two players otherwise.
    const dma_irqs = @as(u8, cable.players[0].machine.bus.dma_irq_pending) |
        @as(u8, cable.players[1].machine.bus.dma_irq_pending) << 4;
    const first = &cable.players[0].machine.bus.sprite_timing;
    const second = &cable.players[1].machine.bus.sprite_timing;
    if (dma_irqs != 0 or first.history or second.history) try writer.writeByte(dma_irqs);
    if (first.history or second.history) {
        for ([_]*@TypeOf(first.*){ first, second }) |eval| {
            try writer.writeByte(@intFromBool(eval.history));
            if (eval.history) try transfer(writer, eval);
        }
    }
    const has_dma = for (cable.players[0..2]) |player| {
        if (player.machine.bus.dma_grant != null or player.machine.dma_instruction != null) break true;
    } else false;
    if (has_dma) {
        for (cable.players[0..2]) |player| {
            try transfer(writer, &player.machine.bus.dma_grant);
            try transfer(writer, &player.machine.dma_instruction);
        }
    }
    var digest: [32]u8 = undefined;
    Hash.hash(data.written(), &digest, .{});
    return digest;
}

fn prefetchFlags(bus: *const Bus) u8 {
    const prefetch = &bus.cartridge_prefetch;
    return @as(u8, @intFromBool(prefetch.paused)) | @as(u8, @intFromBool(prefetch.started)) << 1;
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
    @setEvalBranchQuota(3000);
    const T = @TypeOf(value.*);
    const reading = @TypeOf(stream) == *std.Io.Reader;
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.fields) |f| {
            if (comptime T == @FieldType(Bus, "serial") and std.mem.eql(u8, f.name, "link")) {
                if (reading) value.link = null;
            } else if (comptime T == @FieldType(Bus, "serial") and std.mem.eql(u8, f.name, "gate")) {
                if (reading) value.gate = null; // Version 12 appends the gate after cartridge hardware.
            } else if (comptime T == gba.BattleChipGate and std.mem.eql(u8, f.name, "kind")) {
                // v13 writes the Gate type explicitly. v12 always uses the original Gate.
            } else if (comptime T == gba.Rtc and std.mem.eql(u8, f.name, "host_driven")) {
                // A headless replay always advances the restored clock from emulated cycles.
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "affine_output")) {
                if (reading) value.affine_output = null;
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "irq_cache")) {
                if (reading) value.irq_cache = .{};
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "frame_deadline")) {
                if (reading) value.frame_deadline = std.math.maxInt(u64);
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "dma_instruction")) {
                if (reading) value.dma_instruction = null; // Version 25 appends a suspended CPU access.
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "scanline_cache")) {
                // The wire format carries the completed RGB rows. Rebuild reuse data on demand.
                if (reading) value.scanline_cache = .{};
            } else if (comptime T == Machine and std.mem.eql(u8, f.name, "cartridge_profile")) {
                // The destination already has the profile for this immutable cartridge.
            } else if (comptime T == @FieldType(Bus, "display_registers") and std.mem.eql(u8, f.name, "affine_bias")) {
                if (reading) value.affine_bias = @splat(@splat(0)); // Version 14 appends the live origins.
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "irq_assert_delay")) {
                // Version 17 appends the remaining assertion delay.
                if (reading) value.irq_assert_delay = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "irq_release_mask")) {
                // Version 19 appends the remaining CPU IRQ line pulse.
                if (reading) value.irq_release_mask = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "sprite_timing")) {
                // Version 23 appends the evaluation state when earlier slots cannot be reconstructed.
                if (reading) value.sprite_timing = .{};
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "dma_irq_pending")) {
                // Version 22 appends the DMA completion request stage.
                if (reading) value.dma_irq_pending = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "dma_grant")) {
                if (reading) value.dma_grant = null; // Version 25 appends the live DMA grant.
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "dma_stop_at")) {
                if (reading) value.dma_stop_at = std.math.maxInt(u64);
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "iwram_bus_word")) {
                if (reading) value.iwram_bus_word = 0; // Version 21 appends the bus latches.
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "cpu_data_latch")) {
                if (reading) value.cpu_data_latch = null;
            } else if (comptime T == @FieldType(Bus, "cartridge_prefetch") and
                (std.mem.eql(u8, f.name, "paused") or std.mem.eql(u8, f.name, "started")))
            {
                // Version 20 appends both prefetch flags.
                if (reading) @field(value.*, f.name) = false;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "video_dma_armed")) {
                // Version 16 implies an armed capture. Version 17 uses the wiring bit.
                if (reading) value.video_dma_armed = false;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "display_dma_requests")) {
                // Version 18 appends pending display requests.
                if (reading) value.display_dma_requests = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "dma_cpu_idle_until")) {
                // The DMA grant and its overlapped internal clocks retire together.
                if (reading) value.dma_cpu_idle_until = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "dma_halt_overlap")) {
                // A grant is atomic at a checkpoint; its entry mode is transient.
                if (reading) value.dma_halt_overlap = false;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "dma_display_sync")) {
                if (reading) value.dma_display_sync = null;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "display_dma_elapsed")) {
                if (reading) value.display_dma_elapsed = 0;
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "display_edge_at")) {
                if (reading) value.display_edge_at = std.math.maxInt(u64);
            } else if (comptime T == Bus and std.mem.eql(u8, f.name, "input_polled")) {
                if (reading) value.input_polled = false;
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
                    std.mem.eql(u8, f.name, "e_reader") or std.mem.eql(u8, f.name, "gyro") or std.mem.eql(u8, f.name, "rumble") or std.mem.eql(u8, f.name, "tilt") or std.mem.eql(u8, f.name, "solar") or std.mem.eql(u8, f.name, "matrix") or std.mem.eql(u8, f.name, "rtc"))) and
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
    emulator.machine.scanline_cache.forced_blank.set(1);
    emulator.machine.scanline_cache.tiled.frame_snapshot_ready = true;
    emulator.machine.scanline_cache.tiled.valid.set(2);
    emulator.machine.irq_cache.last_return = 0x08001234;
    emulator.machine.bus.bg_vram_revision = 42;
    emulator.machine.bus.obj_vram_revision = 43;
    emulator.machine.bus.irq_access_deadline = 100;
    emulator.machine.bus.input_polled = true;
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
    try std.testing.expect(!emulator.machine.bus.input_polled);
    try std.testing.expectEqual(null, emulator.machine.bus.observed_read);
}

test "long DMA advances one video frame at a time and resumes a portable checkpoint" {
    const a = std.testing.allocator;
    // DMA3: 65,536 words from fixed IWRAM to EWRAM, then branch to self.
    const code = [_]u32{
        0xe59f0018, 0xe59f1018, 0xe5801000, 0xe59f1014,
        0xe5801004, 0xe59f1010, 0xe5801008, 0xeafffffe,
        0x040000d4, 0x03000000, 0x02000000, 0xc5000000,
    };
    const rom = std.mem.asBytes(&code);
    const player = try a.create(Emulator);
    defer a.destroy(player);
    const restored = try a.create(Emulator);
    defer a.destroy(restored);
    try player.init(rom, .{});
    try restored.init(rom, .{});
    const bus = &player.machine.bus;
    std.mem.writeInt(u32, bus.iwram[0..4], 0x12345678, .little);
    std.mem.writeInt(u32, bus.iwram[4..8], 0xfeedbeef, .little);
    // A higher-priority VBlank DMA becomes ready while DMA3 is paused.
    bus.writeData(u32, 0x040000b0, 0x03000004);
    bus.writeData(u32, 0x040000b4, 0x03000008);
    bus.writeData(u32, 0x040000b8, 0xd4000001);
    @memset(&bus.ewram, 0xa5);

    try player.runFrame(0);
    try std.testing.expect(player.machine.elapsed_cycles >= 197120 and player.machine.elapsed_cycles < 197120 + 36);
    const first = bus.dma_grant.?.progress[3].?.remaining;
    try std.testing.expect(first > 0 and first < 65536);
    const boundary = (65536 - first) * 4;
    try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, bus.ewram[boundary - 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xa5a5a5a5), std.mem.readInt(u32, bus.ewram[boundary..][0..4], .little));
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags & 0x0800);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bus.iwram[8..12], .little));
    const saved = try StateCodec.init(player).saveAlloc(a);
    defer a.free(saved);
    try std.testing.expectEqual(@as(u8, 25), saved[magic.len]);
    try StateCodec.init(restored).load(a, saved);

    try player.runFrame(0);
    try restored.runFrame(0);
    try std.testing.expect(player.machine.elapsed_cycles >= 478016 and player.machine.elapsed_cycles < 478016 + 36);
    try std.testing.expect(bus.dma_grant.?.progress[3].?.remaining < first);
    try std.testing.expectEqual(@as(u32, 0xfeedbeef), std.mem.readInt(u32, bus.iwram[8..12], .little));
    try std.testing.expectEqual(@as(u16, 0x0100), bus.irq_flags & 0x0100);
    try std.testing.expectEqualSlices(u8, &bus.ewram, &restored.machine.bus.ewram);
    try std.testing.expectEqualDeep(bus.dma_grant, restored.machine.bus.dma_grant);

    try player.runFrame(0);
    try restored.runFrame(0);
    try std.testing.expect(player.machine.elapsed_cycles >= 758912 and player.machine.elapsed_cycles < 758912 + 36);
    try std.testing.expectEqual(null, bus.dma_grant);
    try std.testing.expectEqual(null, player.machine.dma_instruction);
    try std.testing.expectEqual(@as(u16, 0x0800), bus.irq_flags & 0x0800);
    for (0..65536) |index| try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, bus.ewram[index * 4 ..][0..4], .little));
    const final = try StateCodec.init(player).saveAlloc(a);
    defer a.free(final);
    const replayed = try StateCodec.init(restored).saveAlloc(a);
    defer a.free(replayed);
    try std.testing.expectEqualSlices(u8, final, replayed);
}

test "long DMA samples fresh keypad input when the next frame resumes" {
    const code = [_]u32{
        0xe59f0018, 0xe59f1018, 0xe5801000, 0xe59f1014,
        0xe5801004, 0xe59f1010, 0xe5801008, 0xeafffffe,
        0x040000d4, 0x04000130, 0x02000000, 0x81000000,
    };
    var player: Emulator = undefined;
    try player.init(std.mem.asBytes(&code), .{});
    try player.runFrame(1);
    const bus = &player.machine.bus;
    const remaining = bus.dma_grant.?.progress[3].?.remaining;
    try std.testing.expect(remaining > 0 and remaining < 65536);
    const boundary = (65536 - remaining) * 2;
    try std.testing.expectEqual(@as(u16, 0x03fe), std.mem.readInt(u16, bus.ewram[boundary - 2 ..][0..2], .little));
    try std.testing.expect(player.inputPolled());
    try player.runFrame(2);
    try std.testing.expectEqual(@as(u16, 0x03fd), std.mem.readInt(u16, bus.ewram[boundary..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0x03fe), std.mem.readInt(u16, bus.ewram[boundary - 2 ..][0..2], .little));
    try std.testing.expect(player.inputPolled());
}

test "IME activation delay survives portable states with optional video capture" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);
    for ([_]bool{ false, true }) |video_capture| {
        try codec.load(allocator, old);
        if (video_capture) {
            bus.writeData(u32, 0x0400_00DC, 0xB200_0001);
            bus.advanceDevices(0, 163 * @import("../core/timing.zig").cycles_per_line);
        }
        bus.writeData(u16, Bus.ie_address, 1 << 3);
        bus.requestInterrupt(1 << 3);
        bus.instruction_bus_origin = bus.bus_cycles;
        bus.writeData(u16, Bus.ime_address, 1);
        bus.instruction_bus_origin = null;
        bus.advanceWithinDisplayInterval(1); // Retire the already sampled write beat.
        bus.cpu_internal_cycles += 1;
        bus.advanceWithinDisplayInterval(1);
        const pending = try codec.saveAlloc(allocator);
        defer allocator.free(pending);
        try std.testing.expectEqual(17, pending[magic.len]);
        try codec.load(allocator, old);
        try std.testing.expect(!bus.irqControlPending());
        try codec.load(allocator, pending);
        try std.testing.expectEqual(video_capture, bus.video_dma_armed);
        try std.testing.expectEqual(@as(u2, 1), bus.irq_assert_delay);
        try std.testing.expect(!bus.irqLine());
        bus.cpu_internal_cycles += 1;
        bus.advanceWithinDisplayInterval(1);
        try std.testing.expect(bus.irqLine());
    }
}

test "in-flight IRQ deassertion survives portable states including a pending display DMA" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);
    for ([_]bool{ false, true }) |pending_dma| {
        try codec.load(allocator, old);
        if (pending_dma) {
            bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
            bus.writeData(u32, 0x0400_00D8, Bus.ewram_base);
            bus.writeData(u32, 0x0400_00DC, 0x9400_0001);
            bus.advanceDevices(0, @import("../core/timing.zig").vblank_start);
        }
        bus.irq_enable = 8;
        bus.irq_flags = 8;
        bus.ime_enabled = true;
        bus.peripheral_irq_new = 8;
        // Acknowledge after the flag latched, before the CPU sees the line.
        bus.instruction_bus_origin = bus.bus_cycles;
        bus.writeData(u16, Bus.if_address, 8);
        bus.instruction_bus_origin = null;
        bus.advanceWithinDisplayInterval(1);
        const pulse = bus.irq_release_mask;
        try std.testing.expect(pulse != 0);
        const pending = try codec.saveAlloc(allocator);
        defer allocator.free(pending);
        try std.testing.expectEqual(19, pending[magic.len]);
        try codec.load(allocator, old);
        try std.testing.expectEqual(@as(u3, 0), bus.irq_release_mask);
        try codec.load(allocator, pending);
        try std.testing.expectEqual(pulse, bus.irq_release_mask);
        try std.testing.expectEqual(@as(u4, if (pending_dma) 8 else 0), bus.display_dma_requests);
        try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
        try std.testing.expect(!bus.irqLine());
        bus.advanceWithinDisplayInterval(1);
        try std.testing.expect(bus.irqLine());
        bus.advanceWithinDisplayInterval(2);
        try std.testing.expect(!bus.irqLine());
    }
}

test "prefetch pause and active stream survive portable states" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&([_]u8{0} ** 32), .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);
    const address = Bus.rom_base + 4;
    for ([_]bool{ false, true }) |paused| {
        try codec.load(allocator, old);
        bus.writeData(u16, Bus.waitcnt_address, 0x4014);
        bus.cartridge_prefetch = .{
            .next_address = address,
            .halfword_cycles = 2,
            .paused = paused,
            .started = true,
        };
        const active = try codec.saveAlloc(allocator);
        defer allocator.free(active);
        try std.testing.expectEqual(20, active[magic.len]);
        try codec.load(allocator, old);
        try std.testing.expect(!bus.cartridge_prefetch.paused);
        try std.testing.expect(!bus.cartridge_prefetch.started);
        try codec.load(allocator, active);
        try std.testing.expectEqual(paused, bus.cartridge_prefetch.paused);
        try std.testing.expect(bus.cartridge_prefetch.started);
        const before = bus.bus_cycles;
        _ = bus.fetch16(address, .nonsequential);
        try std.testing.expectEqual(@as(u64, if (paused) 4 else 2), bus.bus_cycles - before);
    }
}

test "the first prefetched halfword survives a portable state without establishing the stream" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&([_]u8{0} ** 32), .{});
    const bus = &machine.machine.bus;
    bus.writeData(u16, Bus.waitcnt_address, 0x4014);
    _ = bus.fetchArmPair(Bus.rom_base);
    _ = bus.readData(u32, 0x0400_0100);
    _ = bus.finishCpuInternalCycles(1);
    const codec = StateCodec.init(&machine);
    const state = try codec.saveAlloc(allocator);
    defer allocator.free(state);
    // Deliberately alter the stream before restoring it.
    bus.cartridge_prefetch.advance(8);
    try codec.load(allocator, state);
    try std.testing.expectEqual(@as(u8, 2), bus.cartridge_prefetch.progress);
    try std.testing.expect(!bus.cartridge_prefetch.started);
    const before = bus.bus_cycles;
    _ = bus.fetch32(Bus.rom_base + 8, .sequential);
    try std.testing.expectEqual(@as(u64, 6), bus.bus_cycles - before);
}

test "pending display DMA survives portable states and clears on older loads" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.ewram_base);
    bus.writeData(u32, 0x0400_00DC, 0x9400_0001);
    std.mem.writeInt(u32, bus.iwram[0..4], 0x1234_5678, .little);
    bus.advanceDevices(0, @import("../core/timing.zig").vblank_start);
    const pending = try codec.saveAlloc(allocator);
    defer allocator.free(pending);
    try std.testing.expectEqual(18, pending[magic.len]);
    try codec.load(allocator, old);
    try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
    try codec.load(allocator, pending);
    try std.testing.expectEqual(@as(u4, 8), bus.display_dma_requests);
    bus.arbitrateDma();
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bus.ewram[0..4], .little));
    bus.cpu_internal_cycles += 2;
    bus.arbitrateDma();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, Bus.ewram_base));
    try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
}

test "DMA completion IRQ survives a checkpoint after an overlapped HALT wake" {
    const allocator = std.testing.allocator;
    var emulator: Emulator = undefined;
    try emulator.init(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 }, .{});
    const machine = &emulator.machine;
    const bus = &machine.bus;
    const codec = StateCodec.init(&emulator);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);
    try std.testing.expect(old[magic.len] < 22);

    bus.writeData(u32, 0x0400_00b0, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00b4, Bus.iwram_base + 0x40);
    bus.writeData(u32, 0x0400_00b8, 0xc000_0008);
    bus.irq_enable = (1 << 8) | 8;
    bus.power_mode = .halt;
    bus.timers.write(u32, 0x0400_0100, 0x00c0_fffc);
    bus.timers.write(u16, 0x0400_0100, 0);
    for (0..4) |_| {
        try machine.stepTimed();
        if (bus.dma_irq_pending != 0) break;
    } else return error.DmaCompletionNotPending;
    try std.testing.expectEqual(.running, bus.power_mode);
    try std.testing.expectEqual(@as(u16, 8), bus.irq_flags);
    try std.testing.expectEqual(@as(u4, 1), bus.dma_irq_pending);
    try std.testing.expectEqual(@as(u14, 0), bus.peripheral_irq_pending);
    const pending = try codec.saveAlloc(allocator);
    defer allocator.free(pending);
    try std.testing.expectEqual(22, pending[magic.len]);
    try codec.load(allocator, old);
    try std.testing.expectEqual(@as(u4, 0), bus.dma_irq_pending);
    try codec.load(allocator, pending);
    const roundtrip = try codec.saveAlloc(allocator);
    defer allocator.free(roundtrip);
    try std.testing.expectEqualSlices(u8, pending, roundtrip);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u14, 1 << 8), bus.peripheral_irq_pending);
    try std.testing.expectEqual(@as(u16, 8), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, (1 << 8) | 8), bus.irq_flags);

    // Restore the same checkpoint and retire the queued instruction via the
    // normal scheduler. Both runs must produce the same state bytes.
    try codec.load(allocator, pending);
    try machine.stepTimed();
    const retired = try codec.saveAlloc(allocator);
    defer allocator.free(retired);
    try codec.load(allocator, pending);
    try machine.stepTimed();
    const repeated = try codec.saveAlloc(allocator);
    defer allocator.free(repeated);
    try std.testing.expectEqualSlices(u8, retired, repeated);
    try std.testing.expectEqual(@as(u16, (1 << 8) | 8), bus.irq_flags);
}

test "IWRAM and DMA-observable CPU bus latches survive portable states" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);

    bus.writeData(u32, Bus.iwram_base, 0x51AE_FF24);
    bus.writeData(u32, 0x0400_00BC, 0x0400_1000);
    bus.writeData(u32, 0x0400_00C0, Bus.ewram_base);
    // HBlank DMA, so the CPU can sample a halfword before the channel starts.
    bus.writeData(u32, 0x0400_00C4, 0xA400_0001);
    _ = bus.readData(u16, Bus.iwram_base);
    const pending = try codec.saveAlloc(allocator);
    defer allocator.free(pending);
    try std.testing.expectEqual(21, pending[magic.len]);
    try codec.load(allocator, old);
    try std.testing.expectEqual(@as(u32, 0), bus.iwram_bus_word);
    try std.testing.expectEqual(@as(?u32, null), bus.cpu_data_latch);
    try codec.load(allocator, pending);
    try std.testing.expectEqual(@as(u32, 0x51AE_FF24), bus.iwram_bus_word);
    try std.testing.expectEqual(@as(?u32, 0x51AE_FF24), bus.cpu_data_latch);
    bus.runDma(.hblank);
    try std.testing.expectEqual(@as(u32, 0x51AE_FF24), std.mem.readInt(u32, bus.ewram[0..4], .little));
}

test "video DMA3 capture arming survives portable states and clears on older loads" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);
    bus.writeData(u32, 0x0400_00DC, 0xB200_0001);
    bus.advanceDevices(0, 163 * @import("../core/timing.zig").cycles_per_line);
    try std.testing.expect(bus.video_dma_armed);
    const armed = try codec.saveAlloc(allocator);
    defer allocator.free(armed);
    try std.testing.expectEqual(16, armed[magic.len]);
    try codec.load(allocator, old);
    try std.testing.expect(!bus.video_dma_armed);
    try codec.load(allocator, armed);
    try std.testing.expect(bus.video_dma_armed);
    try std.testing.expect(bus.videoDmaEnabled());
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
    const rom = try allocator.alloc(u8, gba.max_rom_size);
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
    for (std.enums.values(gba.BattleChipGate.Kind)) |kind| {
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

test "public state bytes round trip, reject damage and keep the audio sink" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    try emu.init(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 }, .{});
    const codec = StateCodec.init(emu);
    const bytes = try codec.saveAlloc(a);
    defer a.free(bytes);

    var buffer: gba.AudioBuffer = undefined;
    var stream: gba.AudioBuffer = undefined;
    var writer = std.Io.Writer.fixed(&stream);
    var capture: gba.AudioCapture = .{ .writer = &writer };
    emu.setAudioCapture(&capture);
    defer emu.setAudioCapture(null);

    const pcm = try emu.runFrameWithAudio(0, &buffer);
    try std.testing.expect(pcm.len > 0 and pcm.len % 4 == 0);
    try std.testing.expectEqual(0, capture.bytes);
    const cycle = emu.machine.elapsed_cycles;
    bytes[bytes.len - 1] ^= 1;
    try std.testing.expectError(error.DamagedState, codec.load(a, bytes));
    try std.testing.expectEqual(cycle, emu.machine.elapsed_cycles);
    bytes[bytes.len - 1] ^= 1;
    try codec.load(a, bytes);
    const again = try codec.saveAlloc(a);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);

    try emu.runFrame(0);
    try std.testing.expectEqualSlices(u8, pcm, writer.buffered());
    try std.testing.expectEqual(0, (try emu.runFrameWithAudio(0, null)).len);
    try std.testing.expect(emu.machine.bus.audio.capture == &capture);
    try emu.init(&.{ 0xfe, 0xff, 0xff, 0xea, 1, 0, 0, 0 }, .{});
    try std.testing.expectError(error.DifferentCartridge, StateCodec.init(emu).load(a, bytes));
}

test "Direct Sound state preserves partial FIFO writes and the playing word" {
    const allocator = std.testing.allocator;
    const emu = try allocator.create(Emulator);
    defer allocator.destroy(emu);
    try emu.init(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 }, .{});
    const bus = &emu.machine.bus;
    const address = 0x0400_00a0;
    bus.writeData(u8, 0x0400_0084, 0x80);
    bus.writeData(u16, 0x0400_0082, 0x0300);
    for (0..8) |_| {
        bus.writeData(u32, address, 0x4433_2211);
        for (0..4) |_| _ = bus.audio.clockFifos(1);
    }
    bus.writeData(u32, address, 0x0403_0201);
    _ = bus.audio.clockFifos(1);
    bus.writeData(u16, address + 2, 0x0605);
    const codec = StateCodec.init(emu);
    const bytes = try codec.saveAlloc(allocator);
    defer allocator.free(bytes);
    const expected = [_]u8{ 2, 3, 4, 0x11, 0x22, 5, 6, 0x11, 0x55, 0x33, 0x44 };
    for (0..2) |_| {
        try codec.load(allocator, bytes);
        bus.writeData(u8, address + 1, 0x55);
        for (expected) |sample| {
            _ = bus.audio.clockFifos(1);
            try std.testing.expectEqual(@as(i8, @bitCast(sample)), bus.audio.fifos[0].sample);
        }
        // Mutate the unread slot as well as the queue before reloading.
        bus.writeData(u32, address, 0xffff_ffff);
    }

    // Older byte-oriented states can have an unaligned head and a partial
    // word. Preserve those queued bytes and append subsequent lane writes.
    bus.audio.fifos[0] = .{};
    const fifo = &bus.audio.fifos[0];
    fifo.head = 31;
    fifo.count = 3;
    fifo.bytes[31] = 1;
    fifo.bytes[0..6].* = .{ 2, 3, 4, 5, 6, 7 };
    const legacy = try codec.saveAlloc(allocator);
    defer allocator.free(legacy);
    fifo.* = .{};
    try codec.load(allocator, legacy);
    bus.writeData(u8, address + 2, 9);
    for ([_]u8{ 1, 2, 3, 4, 5, 9, 7 }) |sample| {
        _ = bus.audio.clockFifos(1);
        try std.testing.expectEqual(@as(i8, @bitCast(sample)), fifo.sample);
    }
}

test "e-Reader restores a pending scanline and keeps bank zero accessible" {
    const a = std.testing.allocator;
    const emu = try a.create(Emulator);
    defer a.destroy(emu);
    var rom = [_]u8{0} ** 256;
    @memcpy(rom[0xac..0xb0], "PSAE");
    try emu.init(&rom, .{});
    const bus = &emu.machine.bus;
    const base = 0x0e00ffb0;
    try std.testing.expectEqual(0xff, bus.readData(u8, base));
    bus.save.flash.bank = 1;
    bus.writeData(u8, base, 0x78);
    try std.testing.expectError(error.InvalidDotCode, emu.scanCard(&.{}));
    try emu.scanCard(&(@as([1872]u8, @splat(0x55))));
    try std.testing.expectError(error.ScannerBusy, emu.scanCard(&(@as([2912]u8, @splat(0)))));
    try std.testing.expect(bus.e_reader.?.advance(1032));
    const id = [_]u8{0} ** 32;
    var encoded: std.Io.Writer.Allocating = .init(a);
    defer encoded.deinit();
    try encode(&encoded, id, emu);
    const saved = bus.e_reader.?;
    bus.e_reader = .{};
    try decode(a, id, emu, encoded.written());
    try std.testing.expectEqualDeep(saved, bus.e_reader.?);
    try std.testing.expectEqual(0x82, bus.readData(u8, base + 1));
    bus.writeData(u8, base + 1, 0);
    try std.testing.expectEqual(0x80, bus.readData(u8, base + 1));
}

test "sprite attribute evaluation persists across portable states" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{ .boot = .bios });
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);

    for (0..128) |index| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(index * 8)), 0x0200);
    bus.writeData(u32, Bus.oam_base, 0xc000_0001);
    bus.writeData(u16, Bus.dispcnt_address, 0x1000);
    bus.advanceWithinDisplayInterval(42);
    bus.instruction_bus_origin = bus.bus_cycles;
    // The first two attributes have already been sampled at clock 41.
    bus.writeData(u16, Bus.oam_base + 2, 0);
    const elapsed = bus.bus_cycles - bus.instruction_bus_origin.?;
    bus.instruction_bus_origin = null;
    try std.testing.expectEqual(@as(u64, 2), elapsed);
    bus.advanceWithinDisplayInterval(elapsed);
    const pending = try codec.saveAlloc(allocator);
    defer allocator.free(pending);
    try std.testing.expectEqual(23, pending[magic.len]);

    try codec.load(allocator, old);
    try std.testing.expect(!bus.sprite_timing.history);
    try codec.load(allocator, pending);
    bus.advanceWithinDisplayInterval(106 - 44);
    bus.instruction_bus_origin = bus.bus_cycles;
    _ = bus.readData(u16, Bus.vram_base + 0x10000);
    try std.testing.expectEqual(@as(u64, 2), bus.bus_cycles - bus.instruction_bus_origin.?);
    bus.instruction_bus_origin = null;
}

test "timer restart overflow survives portable states before it reaches IF" {
    const allocator = std.testing.allocator;
    var machine: Emulator = undefined;
    try machine.init(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{});
    const bus = &machine.machine.bus;
    const codec = StateCodec.init(&machine);
    const old = try codec.saveAlloc(allocator);
    defer allocator.free(old);

    bus.timers.write(u32, 0x0400_0100, 0x0080_fffe);
    bus.advanceWithinDisplayInterval(2);
    bus.timers.write(u8, 0x0400_0102, 0);
    try std.testing.expectEqual(@as(u16, 0xffff), bus.timers.read(u16, 0x0400_0100));
    bus.timers.write(u32, 0x0400_0100, 0x00c0_ffdc);
    const pending = try codec.saveAlloc(allocator);
    defer allocator.free(pending);
    try std.testing.expectEqual(24, pending[magic.len]);
    try codec.load(allocator, old);
    try std.testing.expect(!bus.timers.hasStartupOverflow());
    try codec.load(allocator, pending);
    try std.testing.expect(bus.timers.hasStartupOverflow());
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u14, 8), bus.peripheral_irq_pending);
    try std.testing.expectEqual(@as(u16, 0xffdc), bus.timers.read(u16, 0x0400_0100));
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, 8), bus.irq_flags & 8);
}
