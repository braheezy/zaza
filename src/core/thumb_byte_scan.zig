//! Batch bounded Thumb loops that walk work RAM looking for a byte.
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

/// After a taken BEQ or BNE, consume full iterations that return to the same pipeline.
pub fn repeat(cpu: *Cpu, bus: anytype, code: anytype, pc: u32, queue: [2]u32, branch: u16, limit: usize, budget: u64) Cpu.InstructionRun {
    // ADDS/SUBS cursor,#1 | CMP bound,cursor | conditional exit | LDRB | CMP #byte | back edge.
    if (queue[0] & 0xf0ff != 0x3001 or queue[1] & 0xffc0 != 0x4280) return .{};
    const cursor: u3 = @truncate(queue[0] >> 8);
    const reverse = queue[0] & 0x800 != 0;
    const lhs: u3 = @truncate(queue[1]);
    const rhs: u3 = @truncate(queue[1] >> 3);
    if ((lhs == cursor) == (rhs == cursor)) return .{};
    const guard = code.read(u16, pc + 4);
    if (guard >> 12 != 0xd) return .{};
    // Normalize either operand order to a bound in the direction of travel.
    const greater = (rhs == cursor) == reverse;
    const inclusive = switch (@as(u4, @truncate(guard >> 8))) {
        8, 12 => if (greater) true else return .{}, // BHI, BGT
        2, 10 => if (greater) false else return .{}, // BHS, BGE
        3, 11 => if (!greater) true else return .{}, // BLO, BLT
        9, 13 => if (!greater) false else return .{}, // BLS, BLE
        else => return .{},
    };
    const load = code.read(u16, pc + 6);
    const value: u3 = @truncate(load);
    const test_op = code.read(u16, pc + 8);
    if (load & 0xfff8 != 0x7800 | (@as(u16, cursor) << 3) or value == lhs or value == rhs or
        test_op & 0xff00 != 0x2800 | (@as(u16, value) << 8) or code.read(u16, pc + 10) != branch) return .{};

    const address = cpu.registers[cursor];
    const bound = cpu.registers[if (lhs == cursor) rhs else lhs];
    const region: u8 = @truncate(address >> 24);
    if ((region != 2 and region != 3) or bound >> 24 != region) return .{};
    const distance = if (reverse) address -| bound else bound -| address;
    const read_cycles = timing.ramAccessCycles(u8, region);
    const cycles = 8 * @as(u64, @TypeOf(code).fetchCycles(u16)) + read_cycles + 1;
    const count: u32 = @intCast(@min(distance -| @intFromBool(!inclusive), limit / 6, budget / cycles));
    if (count < 2) return .{};
    const bytes = bus.ramTransferSpan(u8, if (reverse) address - count else address + 1, count) orelse return .{};
    const needle: u8 = @truncate(test_op);
    const equal = branch == 0xd0f9;
    var n: u32 = 0;
    var last: u8 = undefined;
    while (n < count) : (n += 1) {
        const byte = bytes[if (reverse) count - 1 - n else n];
        if ((byte == needle) != equal) break;
        last = byte;
    }
    if (n == 0) return .{};
    cpu.registers[cursor] = if (reverse) address - n else address + n;
    cpu.registers[value] = last;
    cpu.writeFlags(Cpu.addWithCarry(last, ~@as(u32, needle), true).flags);
    cpu.internal_cycles += n;
    if (region == 3) {
        bus.iwram_data_cycles += n * @as(u64, read_cycles);
        if (@TypeOf(code).region != .iwram) {
            for (n -| 4..n) |i| {
                const offset: u32 = @intCast(i);
                const current = if (reverse) address - 1 - offset else address + 1 + offset;
                bus.noteIwramAccess(u8, current, bytes[if (reverse) count - 1 - offset else offset]);
            }
        }
    }
    return .{ .steps = n * 6, .cycles = n * cycles };
}
