//! A decoded freeze, independent of the device syntax that produced it.
const std = @import("std");
const Operation = @This();
pub const Width = enum { byte, halfword };
width: Width,
address: u32,
value: u16,

pub fn init(width: Width, address: u32, value: u16) !Operation {
    if (address >> 24 != 2 and address >> 24 != 3) return error.WorkRamOnly;
    if (width == .halfword and address & 1 != 0) return error.UnalignedHalfword;
    if (width == .byte and value > 0xff) return error.ByteValueTooLarge;
    return .{ .width = width, .address = address, .value = value };
}

pub fn apply(op: Operation, machine: *@import("libzaza").Emulator) void {
    const bus = &machine.machine.bus;
    switch (op.width) {
        .byte => bus.workRamBytes(u8, op.address).?.* = .{@intCast(op.value)},
        .halfword => std.mem.writeInt(u16, bus.workRamBytes(u16, op.address).?, op.value, .little),
    }
}
