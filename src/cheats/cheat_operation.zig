//! Device-independent operations executed in order at the start of a frame.
const std = @import("std");
const Machine = @import("libzaza").Emulator;
const Op = @This();
pub const Width = enum { byte, halfword, word };
pub const Kind = enum { hook, add_word, write, bit_or, bit_and, add, equal, unequal, greater, less, bits_set, keys_exact, keys_absent, keys_held, unsigned_greater, unsigned_less, at_least, at_most, indirect, never, rom_patch, device_write };
kind: Kind = .write,
width: Width = .halfword,
address: u32,
value: u32,
repeat: u32 = 1,
stride: u32 = 0,
increment: u16 = 0,
// Additional words in a literal block belong to the same conditional target.
continuation: bool = false,
condition_targets: u8 = 1,
// Compiled distance to ELSE or ENDIF, counted in operations.
block_skip: ?u32 = null,

pub fn init(width: Width, address: u32, value: u32) !Op {
    const op: Op = .{ .width = width, .address = address, .value = value };
    try op.validate();
    return op;
}

pub fn validate(op: Op) !void {
    if (op.kind == .rom_patch and (op.width != .halfword or op.address < 0x08000000 or
        op.address >= 0x0a000000 or op.repeat != 1 or op.stride != 0 or op.increment != 0))
        return error.InvalidRomPatch;
    if (op.kind == .indirect and op.address & 3 != 0) return error.UnalignedWord;
    if (op.repeat > 65536) return error.InvalidAddress;
    if ((op.kind == .add_word or op.width == .word) and (op.address & 3 != 0 or (op.repeat > 1 and op.stride & 3 != 0))) return error.UnalignedWord;
    if (op.width == .byte and op.value > 255) return error.ByteValueTooLarge;
    if (op.width == .halfword and op.value > 65535) return error.HalfwordValueTooLarge;
    if (op.width == .halfword and (op.address & 1 != 0 or (op.repeat > 1 and op.stride & 1 != 0))) return error.UnalignedHalfword;
    if (op.address > 0x0fffffff or @as(u64, op.address) + @as(u64, op.repeat -| 1) * op.stride > 0x0fffffff) return error.InvalidAddress;
}

fn read(machine: *Machine, comptime T: type, address: u32) T {
    const bus = &machine.machine.bus;
    if (bus.workRamBytes(T, address)) |p| return std.mem.readInt(T, p, .little);
    return bus.readData(T, address);
}

fn load(machine: *Machine, width: Width, address: u32) u32 {
    return switch (width) {
        .byte => read(machine, u8, address),
        .halfword => read(machine, u16, address),
        .word => read(machine, u32, address),
    };
}

fn write(machine: *Machine, comptime T: type, address: u32, value: T) void {
    const bus = &machine.machine.bus;
    if (bus.workRamBytes(T, address)) |p| std.mem.writeInt(T, p, value, .little) else bus.writeData(T, address, value);
}

/// The owner supplies an arena per cartridge or replay. Reuse its one image
/// across cheat edits, including recordings with many enable/disable events.
pub const RomPatches = struct {
    backing: ?[]u8 = null,
    image: ?[]const u8 = null,

    pub fn rebuild(self: *RomPatches, arena: std.mem.Allocator, rom: []const u8, program: []const Op) !void {
        self.image = null;
        for (program) |op| {
            if (op.kind != .rom_patch) continue;
            try op.validate();
            const offset = op.address - 0x08000000;
            if (offset + 2 > rom.len) return error.RomPatchOutsideGame;
            if (self.image == null) {
                if (self.backing == null) self.backing = try arena.alloc(u8, rom.len);
                std.debug.assert(self.backing.?.len == rom.len);
                @memcpy(self.backing.?, rom);
                self.image = self.backing;
            }
            std.mem.writeInt(u16, self.backing.?[offset..][0..2], @intCast(op.value), .little);
        }
    }
};

pub fn runFrame(program: []const Op, image: ?[]const u8, machine: *Machine, buttons: u10, cheat_button: bool) !void {
    // Every fetch path (including DMA and translated code) sees the same image.
    // Between frames snapshots and ROM fingerprints refer to the source cartridge.
    const original = machine.machine.bus.rom;
    if (image) |patched| machine.machine.bus.rom = patched;
    defer machine.machine.bus.rom = original;
    if (program.len > 1 and program[0].kind == .hook) return machine.runFrameWithHook(buttons, program[0].address, Hook{ .ops = program[1..], .cheat_button = cheat_button }, Hook.apply);
    run(program, machine, buttons, cheat_button);
    return machine.runFrame(buttons);
}

const Hook = struct {
    ops: []const Op,
    cheat_button: bool,

    fn apply(self: Hook, machine: *Machine, buttons: u10) void {
        // Reads made by a cheat hook are not game input polls.
        const polled = machine.inputPolled();
        run(self.ops, machine, buttons, self.cheat_button);
        machine.machine.bus.input_polled = polled;
    }
};

pub fn run(program: []const Op, machine: *Machine, buttons: u10, cheat_button: bool) void {
    var i: usize = 0;
    while (i < program.len) {
        const op = program[i];
        i += 1;
        if (op.kind == .device_write and !cheat_button) continue;
        const pass = switch (op.kind) {
            .hook, .rom_patch => true,
            .never => false,
            .indirect => blk: {
                const address = read(machine, u32, op.address) +% op.stride;
                switch (op.width) {
                    .byte => write(machine, u8, address, @truncate(op.value)),
                    .halfword => write(machine, u16, address & ~@as(u32, 1), @truncate(op.value)),
                    .word => write(machine, u32, address & ~@as(u32, 3), op.value),
                }
                break :blk true;
            },
            .add_word => blk: {
                const bus = &machine.machine.bus;
                const old = if (bus.workRamBytes(u32, op.address)) |p| std.mem.readInt(u32, p, .little) else bus.readData(u32, op.address);
                write(machine, u32, op.address, old +% op.value);
                break :blk true;
            },
            .equal => load(machine, op.width, op.address) == op.value,
            .unequal => load(machine, op.width, op.address) != op.value,
            .greater => signed(op.width, load(machine, op.width, op.address)) > signed(op.width, op.value),
            .less => signed(op.width, load(machine, op.width, op.address)) < signed(op.width, op.value),
            .at_least => load(machine, op.width, op.address) >= op.value,
            .at_most => load(machine, op.width, op.address) <= op.value,
            .unsigned_less => load(machine, op.width, op.address) < op.value,
            .unsigned_greater => load(machine, op.width, op.address) > op.value,
            .bits_set => load(machine, op.width, op.address) & op.value != 0,
            .keys_exact => buttons == op.value,
            .keys_absent => buttons & op.value == 0,
            .keys_held => buttons & op.value == op.value,
            else => blk: {
                var address = op.address;
                var operand = op.value;
                for (0..op.repeat) |_| {
                    const result = switch (op.kind) {
                        .write, .device_write => operand,
                        .bit_or => load(machine, op.width, address) | operand,
                        .bit_and => load(machine, op.width, address) & operand,
                        .add => load(machine, op.width, address) +% operand,
                        else => unreachable,
                    };
                    switch (op.width) {
                        .byte => write(machine, u8, address, @truncate(result)),
                        .halfword => write(machine, u16, address, @truncate(result)),
                        .word => write(machine, u32, address, result),
                    }
                    address +%= op.stride;
                    operand +%= op.increment;
                }
                break :blk true;
            },
        };
        if (!pass) if (op.block_skip) |distance| {
            i += @min(program.len - i, distance);
            continue;
        };
        var remaining = op.condition_targets;
        while (!pass and remaining > 0 and i < program.len) : (remaining -= 1) {
            i += 1;
            while (i < program.len and program[i].continuation) i += 1;
        }
    }
}

fn signed(width: Width, v: u32) i32 {
    return switch (width) {
        .byte => @as(i8, @bitCast(@as(u8, @truncate(v)))),
        .halfword => @as(i16, @bitCast(@as(u16, @truncate(v)))),
        .word => @bitCast(v),
    };
}
