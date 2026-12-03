//! Device-independent operations executed in order at the start of a frame.
const std = @import("std");
const Machine = @import("libzaza").Emulator;
const Op = @This();
pub const Width = enum { byte, halfword };
pub const Kind = enum { hook, add_word, write, bit_or, bit_and, add, equal, unequal, greater, less, bits_set, keys_exact, keys_absent, keys_held };
kind: Kind = .write,
width: Width = .halfword,
address: u32,
value: u16,
repeat: u32 = 1,
stride: u16 = 0,
increment: u16 = 0,
// Additional words in a literal block belong to the same conditional target.
continuation: bool = false,

pub fn init(width: Width, address: u32, value: u16) !Op {
    const op: Op = .{ .width = width, .address = address, .value = value };
    try op.validate();
    return op;
}

pub fn validate(op: Op) !void {
    if (op.repeat > 65536 or (op.width == .byte and op.kind != .write)) return error.InvalidAddress;
    if (op.kind == .add_word and op.address & 3 != 0) return error.UnalignedWord;
    if (op.width == .byte and op.value > 255) return error.ByteValueTooLarge;
    if (op.width == .halfword and (op.address & 1 != 0 or (op.repeat > 1 and op.stride & 1 != 0))) return error.UnalignedHalfword;
    if (op.address > 0x0fffffff or @as(u64, op.address) + @as(u64, op.repeat -| 1) * op.stride > 0x0fffffff) return error.InvalidAddress;
}

fn read(machine: *Machine, address: u32) u16 {
    const bus = &machine.machine.bus;
    if (bus.workRamBytes(u16, address)) |p| return std.mem.readInt(u16, p, .little);
    return bus.readData(u16, address);
}

fn write(machine: *Machine, comptime T: type, address: u32, value: T) void {
    const bus = &machine.machine.bus;
    if (bus.workRamBytes(T, address)) |p| std.mem.writeInt(T, p, value, .little) else bus.writeData(T, address, value);
}

pub fn runFrame(program: []const Op, machine: *Machine, buttons: u10) !void {
    if (program.len > 1 and program[0].kind == .hook) return machine.runFrameWithHook(buttons, program[0].address, program[1..], run);
    run(program, machine, buttons);
    return machine.runFrame(buttons);
}

pub fn run(program: []const Op, machine: *Machine, buttons: u10) void {
    var i: usize = 0;
    while (i < program.len) {
        const op = program[i];
        i += 1;
        const pass = switch (op.kind) {
            .hook => true,
            .add_word => blk: {
                const bus = &machine.machine.bus;
                const old = if (bus.workRamBytes(u32, op.address)) |p| std.mem.readInt(u32, p, .little) else bus.readData(u32, op.address);
                write(machine, u32, op.address, old +% op.value);
                break :blk true;
            },
            .equal => read(machine, op.address) == op.value,
            .unequal => read(machine, op.address) != op.value,
            .greater => signed(read(machine, op.address)) > signed(op.value),
            .less => signed(read(machine, op.address)) < signed(op.value),
            .bits_set => read(machine, op.address) & op.value != 0,
            .keys_exact => buttons == op.value,
            .keys_absent => buttons & op.value == 0,
            .keys_held => buttons & op.value == op.value,
            else => blk: {
                var address = op.address;
                var operand = op.value;
                for (0..op.repeat) |_| {
                    const result = switch (op.kind) {
                        .write => operand,
                        .bit_or => read(machine, address) | operand,
                        .bit_and => read(machine, address) & operand,
                        .add => read(machine, address) +% operand,
                        else => unreachable,
                    };
                    switch (op.width) {
                        .byte => write(machine, u8, address, @truncate(result)),
                        .halfword => write(machine, u16, address, result),
                    }
                    address +%= op.stride;
                    operand +%= op.increment;
                }
                break :blk true;
            },
        };
        if (!pass and i < program.len) {
            i += 1;
            while (i < program.len and program[i].continuation) i += 1;
        }
    }
}

fn signed(v: u16) i16 {
    return @bitCast(v);
}
