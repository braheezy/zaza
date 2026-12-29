//! Executes ARM and Thumb instructions and tracks the ARM7TDMI register banks and pipeline.

const thumb = @import("thumb.zig");
const arm = @import("arm.zig");
const decodeArmDataProcessing = arm.decodeArmDataProcessing;
pub const stepQueuedThumb = thumb.stepQueuedThumb;
pub const stepArm = arm.stepArm;
pub const ArmDispatchHint = arm.ArmDispatchHint;
pub const runMappedArm = arm.runMappedArm;
pub const runMappedArmAdaptive = arm.runMappedArmAdaptive;
pub const runArmAfterCrossing = arm.runArmAfterCrossing;
pub const iwram_load_pc_cycles = arm.iwram_load_pc_cycles;
pub const tryIwramLoadPc = arm.tryIwramLoadPc;
pub const tryMappedArmRedirect = arm.tryMappedArmRedirect;
pub const runBiosArm = arm.runBiosArm;
pub const runMappedThumb = thumb.runMappedThumb;
pub const runRomThumb = thumb.runRomThumb;
pub const PollCache = thumb.PollCache;
pub const runReadOnlyThumbUntil = thumb.runReadOnlyThumbUntil;

const std = @import("std");

const Mode = enum(u5) {
    user = 0x10,
    fiq = 0x11,
    irq = 0x12,
    supervisor = 0x13,
    abort = 0x17,
    undefined_instruction = 0x1B,
    system = 0x1F,
    _,
};

const Cpu = @This();
const timing = @import("timing.zig");
pub const FetchAccess = timing.Access;

registers: [15]u32 = @splat(0),
banked: BankedRegisters = .{},
instruction_address: u32 = 0,
// Current instruction first, then the next one. Null until the initial refill.
pipeline: ?[2]u32 = null,
cpsr: u32 = 0xD3, // Supervisor mode, ARM state, IRQ and FIQ masked.
// FIQ, Supervisor, Abort, IRQ, Undefined, in bank order.
spsr: [5]u32 = @splat(0),
// Counts only the internal cycles explicitly modeled by instruction handlers.
internal_cycles: u64 = 0,

pub const BankedRegisters = struct {
    fiq: [7]u32 = @splat(0),
    supervisor: [2]u32 = @splat(0),
    abort: [2]u32 = @splat(0),
    irq: [2]u32 = @splat(0),
    undefined_instruction: [2]u32 = @splat(0),
};

pub const stack_pointer: u4 = 13;
pub const link_register: u4 = 14;
pub const program_counter: u4 = 15;
pub const thumb_bit: u32 = 1 << 5;
const irq_disable_bit: u32 = 1 << 7;
const flags_shift = 28;
const flags_mask: u32 = 0xF << flags_shift;

const Flags = packed struct(u4) {
    overflow: bool = false,
    carry: bool = false,
    zero: bool = false,
    negative: bool = false,
};

pub fn refillArmPipeline(self: *Cpu, bus: anytype) void {
    std.debug.assert(self.cpsr & thumb_bit == 0);
    std.debug.assert(self.instruction_address & 3 == 0);
    if (@hasDecl(@TypeOf(bus.*), "fetchArmPair")) {
        self.pipeline = bus.fetchArmPair(self.instruction_address);
        return;
    }
    const current = bus.fetch32(self.instruction_address, .nonsequential);
    const next = bus.fetch32(self.instruction_address +% 4, .sequential);
    self.pipeline = .{ current, next };
}

pub fn step(self: *Cpu, bus: anytype) error{PipelineNotReady}!void {
    if (self.cpsr & thumb_bit != 0) {
        return thumb.stepQueuedThumb(self, bus);
    }
    return arm.stepArm(self, bus);
}

pub fn inArmState(self: *const Cpu) bool {
    return self.cpsr & thumb_bit == 0;
}

pub fn blockTransferRange(word: u32, base: u32, count: u32) struct { address: u32, updated_base: u32 } {
    const increment = word & (1 << 23) != 0;
    const before = word & (1 << 24) != 0;
    const updated_base = if (increment) base +% (count * 4) else base -% (count * 4);
    // Even decrementing modes transfer the lowest register at the lowest address.
    const start = if (increment) base else updated_base;
    return .{ .address = start +% @as(u32, if (before == increment) 4 else 0), .updated_base = updated_base };
}

pub const InstructionRun = struct {
    steps: usize = 0,
    cycles: u64 = 0,
    // IWRAM groups normally finish with the final queue fetch on the bus.
    last_iwram_bus: ?u32 = null,
};

// Check the mapping and budget before committing either a register or a memory write.
pub inline fn accessRam(
    self: *Cpu,
    bus: anytype,
    comptime memory: enum { work, work_and_video, video_byte_load },
    comptime op: TransferOperation,
    address: u32,
    register: u4,
    load: bool,
    budget: u64,
) ?u8 {
    const T = op.Data();
    const aligned = address & ~@as(u32, @sizeOf(T) - 1);
    const region: u8 = @truncate(address >> 24);
    const bytes = bus.workRamBytes(T, aligned) orelse blk: {
        if (T == u32 and !load and region == 4) {
            const cost = timing.ramAccessCycles(T, 4);
            if (cost > budget or bus.immediate_dma_at != null) return null;
            if (!bus.writeDisabledDmaAddress(T, aligned, self.readRegister(register))) return null;
            return cost;
        }
        if (load and region == 4) {
            if (bus.readEndsBatch(aligned)) return null;
            const cost = timing.ramAccessCycles(T, 4) + 1;
            if (cost > budget) return null;
            const value = bus.readPassiveIo(T, aligned) orelse return null;
            self.writeGeneralRegister(register, op.loadValue(value, address));
            self.internal_cycles += 1;
            return cost;
        }
        // A byte store to VRAM has mode-dependent duplication and OBJ rules.
        if (memory == .work_and_video and !load and region == 7 and T != u8) {
            const cost = timing.ramAccessCycles(T, 7);
            if (cost > budget or bus.videoTimingMayStall(aligned)) return null;
            if (bus.tryWriteOam(T, aligned, @truncate(self.readRegister(register)))) return cost;
        }
        if (memory == .work or region != 6 or (T == u8 and (memory != .video_byte_load or !load)) or
            bus.videoTimingMayStall(aligned)) return null;
        break :blk bus.videoRamBytes(T, aligned) orelse return null;
    };
    const data_cycles = timing.ramAccessCycles(T, region);
    const internal: u8 = @intFromBool(load);
    const cycles = data_cycles + internal;
    if (cycles > budget) return null;
    if (load) {
        const value = std.mem.readInt(T, bytes, .little);
        if (region == 3) bus.noteIwramAccess(T, aligned, value);
        self.writeGeneralRegister(register, op.loadValue(value, address));
    } else {
        const value: T = @truncate(self.readRegister(register));
        if (region == 3) bus.noteIwramAccess(T, aligned, value);
        if (memory != .work and region == 6) {
            bus.storeMappedVram(T, aligned, bytes, value);
        } else {
            std.mem.writeInt(T, bytes, value, .little);
        }
    }
    if (region == 3) bus.iwram_data_cycles += data_cycles;
    self.internal_cycles += internal;
    return cycles;
}

pub const CartridgeRead = struct { cycles: u8, next_address: u32 };

/// An opcode fetch in work RAM ends the previous Game Pak data sequence before this load.
pub inline fn readCartridgeFromRam(self: *Cpu, bus: anytype, comptime op: TransferOperation, address: u32, register: u4, budget: u64) ?CartridgeRead {
    const T = op.Data();
    const aligned = address & ~@as(u32, @sizeOf(T) - 1);
    if (aligned < 0x0800_0000 or aligned >= 0x0d00_0000 or bus.matrix != null) return null;
    const offset = aligned & 0x01ff_ffff;
    if (offset + @sizeOf(T) > bus.rom.len or bus.gpioRegister(aligned)) return null;
    const cycles = timing.gamePakAccessCycles(T, .nonsequential, bus.waitcnt, @truncate(address >> 25)) + 1;
    if (cycles > budget) return null;
    const value = std.mem.readInt(T, bus.rom[offset..][0..@sizeOf(T)], .little);
    self.writeGeneralRegister(register, op.loadValue(value, address));
    self.internal_cycles += 1;
    return .{ .cycles = cycles, .next_address = (aligned & ~@as(u32, 1)) + @max(2, @sizeOf(T)) };
}

/// Execute arithmetic from the live pipeline while sequential fetch timing is constant.
pub fn runRomAluSpan(self: *Cpu, bus: anytype, code: anytype, comptime T: type, limit: usize, cycles_left: u64) InstructionRun {
    var queue = self.pipeline orelse return .{ .steps = 0, .cycles = 0 };
    // In ROM, setting up a timed span only pays off across successive ALU operations.
    if (T == u32 and (queue[0] | queue[1]) & 0x0C00_0000 != 0) return .{ .steps = 0, .cycles = 0 };
    const width = @sizeOf(T);
    const span = bus.romFetchSpan(code, T, self.instruction_address + 2 * width);
    const count_limit = @min(limit, span.bytes.len / width, cycles_left / span.cycles_per_fetch);
    var count: usize = 0;
    while (count < count_limit) : (count += 1) {
        const word = queue[0];
        if (T == u32) {
            const decoded = (decodeArmDataProcessing(word) catch break) orelse break;
            if (decoded.registerShift() or decoded.destination == program_counter) break;
            if (decoded.condition == 0xE or conditionPassed(decoded.condition, self.readFlags())) {
                _ = arm.executeArmDataProcessing(self, decoded);
            }
        } else {
            if (word >= 0x4000) break;
            const op: u16 = @intCast(word);
            thumb.executeThumbLowAlu(self, op, op) catch unreachable;
        }
        queue = .{ queue[1], std.mem.readInt(T, span.bytes[count * width ..][0..width], .little) };
        self.instruction_address += width;
    }
    const cycles = count * @as(u64, span.cycles_per_fetch);
    if (count != 0) {
        self.pipeline = queue;
        bus.finishRomFetchSpan(T, cycles, self.instruction_address + 2 * width, queue[1]);
    }
    return .{ .steps = count, .cycles = cycles };
}

pub const TransferOperation = enum {
    word,
    byte,
    halfword,
    signed_byte,
    signed_halfword,

    pub fn Data(comptime op: TransferOperation) type {
        return switch (op) {
            .word => u32,
            .halfword, .signed_halfword => u16,
            .byte, .signed_byte => u8,
        };
    }

    pub fn loadValue(comptime op: TransferOperation, value: op.Data(), address: u32) u32 {
        return switch (op) {
            .word, .halfword => std.math.rotr(u32, value, (address & (@sizeOf(op.Data()) - 1)) * 8),
            .byte => value,
            .signed_byte => signExtendByte(value),
            .signed_halfword => signedHalfwordValue(value, address),
        };
    }
};

pub fn signedHalfwordValue(value: u16, address: u32) u32 {
    // An odd address selects and sign-extends the upper byte of the halfword.
    if (address & 1 != 0) return signExtendByte(@truncate(value >> 8));
    return @bitCast(@as(i32, @as(i16, @bitCast(value))));
}

pub fn signExtendByte(value: u8) u32 {
    return @bitCast(@as(i32, @as(i8, @bitCast(value))));
}

pub fn refillThumbPipeline(self: *Cpu, bus: anytype) void {
    std.debug.assert(self.instruction_address & 1 == 0);
    if (@hasDecl(@TypeOf(bus.*), "fetchThumbPair")) {
        self.pipeline = bus.fetchThumbPair(self.instruction_address);
        return;
    }
    const current = bus.fetch16(self.instruction_address, .nonsequential);
    const next = bus.fetch16(self.instruction_address +% 2, .sequential);
    self.pipeline = .{ current, next };
}

pub fn enterSoftwareInterrupt(self: *Cpu, bus: anytype) void {
    self.enterException(bus, .supervisor, 0x08, self.instruction_address);
}

pub fn irqMasked(self: *const Cpu) bool {
    return self.cpsr & irq_disable_bit != 0;
}

pub fn enterIrq(self: *Cpu, bus: anytype) void {
    std.debug.assert(!self.irqMasked());
    // The interrupted instruction still issues its pipeline fetch before vector refill.
    if (self.cpsr & thumb_bit != 0) {
        _ = bus.fetch16(self.instruction_address +% 4, .sequential);
    } else {
        _ = bus.fetch32(self.instruction_address +% 8, .sequential);
    }
    // IRQ return subtracts four from LR to resume the first unexecuted instruction.
    self.enterException(bus, .irq, 0x18, self.instruction_address +% 4);
}

pub fn enterException(self: *Cpu, bus: anytype, target_mode: Mode, vector: u32, return_link: u32) void {
    const old_status = self.cpsr;
    const mode_mask: u32 = 0x1F;
    self.cpsr = (old_status & ~(mode_mask | thumb_bit)) |
        irq_disable_bit | @as(u32, @intFromEnum(target_mode));
    // SPSR and LR belong to the exception mode, not the interrupted mode.
    self.spsr[self.savedStatusIndex().?] = old_status;
    self.writeGeneralRegister(link_register, return_link);
    self.instruction_address = vector;
    self.refillArmPipeline(bus);
}

pub fn readSpsr(self: *Cpu) u32 {
    // User and System read CPSR when no saved status register is selected.
    return switch (self.mode()) {
        .user, .system => self.cpsr,
        else => (self.savedStatus() orelse 0) | 0x10,
    };
}

fn savedStatus(self: *Cpu) ?u32 {
    const index = self.savedStatusIndex() orelse return null;
    return self.spsr[index];
}

pub fn savedStatusIndex(self: *Cpu) ?usize {
    return switch (self.mode()) {
        .user, .system => null,
        .fiq => 0,
        .supervisor => 1,
        .abort => 2,
        .irq => 3,
        .undefined_instruction => 4,
        else => null,
    };
}

const Arithmetic = struct { value: u32, flags: Flags };

/// Add both operands and carry-in, returning the ARM result and its NZCV bits.
pub fn addWithCarry(left: u32, right: u32, carry_in: bool) Arithmetic {
    if (!@inComptime() and @import("builtin").cpu.arch == .aarch64) {
        // a + b + 1 is a - ~b, including ARM carry and signed overflow.
        return if (carry_in) nativeArithmetic("subs", left, ~right) else nativeArithmetic("adds", left, right);
    }
    return portableAddWithCarry(left, right, carry_in);
}

inline fn nativeArithmetic(comptime opcode: []const u8, left: u32, right: u32) Arithmetic {
    var value: u32 = undefined;
    var nzcv: u64 = undefined;
    asm (opcode ++ " %[value:w], %[left:w], %[right:w]\n mrs %[flags], nzcv"
        : [value] "=r" (value),
          [flags] "=r" (nzcv),
        : [left] "r" (left),
          [right] "r" (right),
        : .{ .nzcv = true });
    return .{ .value = value, .flags = @bitCast(@as(u4, @truncate(nzcv >> flags_shift))) };
}

fn portableAddWithCarry(left: u32, right: u32, carry_in: bool) Arithmetic {
    const wide = @as(u64, left) + right + @intFromBool(carry_in);
    const result: u32 = @truncate(wide);
    return .{
        .value = result,
        .flags = .{
            .negative = result >> 31 != 0,
            .zero = result == 0,
            .carry = wide >> 32 != 0,
            .overflow = ((left ^ result) & (right ^ result)) >> 31 != 0,
        },
    };
}

pub const ShifterResult = struct { value: u32, carry: bool };

pub inline fn shiftByEncodedAmount(self: *const Cpu, value: u32, kind: u2, amount: u5) ShifterResult {
    // Zero encodes 32 for LSR/ASR and rotate-through-carry for ROR.
    if (amount == 0) return switch (kind) {
        0 => .{ .value = value, .carry = self.readFlags().carry },
        1 => .{ .value = 0, .carry = value >> 31 != 0 },
        2 => .{ .value = @bitCast(@as(i32, @bitCast(value)) >> 31), .carry = value >> 31 != 0 },
        3 => .{
            .value = (value >> 1) | (@as(u32, @intFromBool(self.readFlags().carry)) << 31),
            .carry = value & 1 != 0,
        },
    };
    const result: u32 = switch (kind) {
        0 => value << amount,
        1 => value >> amount,
        2 => @bitCast(@as(i32, @bitCast(value)) >> amount),
        3 => std.math.rotr(u32, value, amount),
    };
    const carry_bit = if (kind == 0) 0 -% amount else amount - 1;
    return .{ .value = result, .carry = (value >> carry_bit) & 1 != 0 };
}

pub fn readFlags(self: *const Cpu) Flags {
    const bits: u4 = @truncate(self.cpsr >> flags_shift);
    return @bitCast(bits);
}

pub fn writeFlags(self: *Cpu, flags: Flags) void {
    const bits: u4 = @bitCast(flags);
    self.cpsr = (self.cpsr & ~flags_mask) | (@as(u32, bits) << flags_shift);
}

// Each condition has one bit for each possible NZCV value.
const condition_masks = blk: {
    var masks: [16]u16 = @splat(0);
    for (&masks, 0..) |*mask, condition| {
        for (0..16) |bits| {
            const nzcv: u4 = @intCast(bits);
            if (evaluateCondition(@intCast(condition), @bitCast(nzcv))) mask.* |= @as(u16, 1) << nzcv;
        }
    }
    break :blk masks;
};

pub inline fn conditionPassed(condition: u4, flags: Flags) bool {
    const nzcv: u4 = @bitCast(flags);
    return (condition_masks[condition] >> nzcv) & 1 != 0;
}

pub fn evaluateCondition(condition: u4, flags: Flags) bool {
    return switch (condition) {
        0x0 => flags.zero, // EQ
        0x1 => !flags.zero, // NE
        0x2 => flags.carry, // CS/HS
        0x3 => !flags.carry, // CC/LO
        0x4 => flags.negative, // MI
        0x5 => !flags.negative, // PL
        0x6 => flags.overflow, // VS
        0x7 => !flags.overflow, // VC
        0x8 => if (flags.carry) !flags.zero else false, // HI
        0x9 => if (flags.carry) flags.zero else true, // LS
        0xA => flags.negative == flags.overflow, // GE
        0xB => flags.negative != flags.overflow, // LT
        0xC => if (flags.zero) false else flags.negative == flags.overflow, // GT
        0xD => if (flags.zero) true else flags.negative != flags.overflow, // LE
        0xE => true, // AL
        0xF => false, // Reserved on ARMv4T; this predicate does not decode it.
    };
}

// Resolve high registers directly to their physical slot, including the FIQ bank.
inline fn highRegister(self: *Cpu, index: u4) ?*u32 {
    return switch (self.mode()) {
        .user, .system => &self.registers[index],
        .fiq => &self.banked.fiq[index - 8],
        inline .irq, .supervisor, .abort, .undefined_instruction => |mode_value| if (index < stack_pointer) &self.registers[index] else &@field(self.banked, @tagName(mode_value))[index - stack_pointer],
        else => null,
    };
}

pub inline fn readRegister(self: *Cpu, index: u4) u32 {
    if (index == program_counter) {
        const offset: u32 = if (self.cpsr & thumb_bit != 0) 4 else 8;
        return self.instruction_address +% offset;
    }
    if (index >= 8 and self.mode() != .system) {
        const slot = self.highRegister(index) orelse return 0;
        return slot.*;
    }
    return self.registers[index];
}

pub inline fn writeGeneralRegister(self: *Cpu, index: u4, value: u32) void {
    // PC writes must go through the control-flow path.
    std.debug.assert(index < program_counter);
    if (index >= 8 and self.mode() != .system) {
        const slot = self.highRegister(index) orelse return;
        slot.* = value;
        return;
    }
    self.registers[index] = value;
}

pub fn mode(self: *Cpu) Mode {
    const mode_bits: u5 = @truncate(self.cpsr);
    return @enumFromInt(mode_bits);
}

test "SP banks follow mode and User and System share storage" {
    var cpu: Cpu = .{};
    cpu.writeGeneralRegister(stack_pointer, 1);
    cpu.cpsr = 0xD2; // IRQ.
    cpu.writeGeneralRegister(stack_pointer, 2);
    cpu.cpsr = 0xD0; // User.
    cpu.writeGeneralRegister(stack_pointer, 3);
    cpu.cpsr = 0xDF; // System.
    try std.testing.expectEqual(@as(u32, 3), cpu.readRegister(stack_pointer));
    cpu.cpsr = 0xD2;
    try std.testing.expectEqual(@as(u32, 2), cpu.readRegister(stack_pointer));
    cpu.cpsr = 0xD3;
    try std.testing.expectEqual(@as(u32, 1), cpu.readRegister(stack_pointer));
}

test "LR is stored, but reading PC derives a value" {
    var cpu: Cpu = .{ .instruction_address = 0x0800_0100 };

    cpu.writeGeneralRegister(Cpu.link_register, 0x0800_0104);
    try std.testing.expectEqual(@as(u32, 0x0800_0104), cpu.readRegister(14));
    try std.testing.expectEqual(@as(u32, 0x0800_0108), cpu.readRegister(15));
}

test "CPSR flags map to NZCV and writes preserve all other bits" {
    const lower_bits: u32 = 0x0567_89F3;
    for (0..16) |combination| {
        const bits: u4 = @intCast(combination);
        const expected: Flags = .{
            .negative = bits & 0b1000 != 0,
            .zero = bits & 0b0100 != 0,
            .carry = bits & 0b0010 != 0,
            .overflow = bits & 0b0001 != 0,
        };
        const cpsr = lower_bits | (@as(u32, bits) << 28);
        var cpu: Cpu = .{ .cpsr = cpsr ^ 0xF000_0000 };

        cpu.writeFlags(expected);
        try std.testing.expectEqual(cpsr, cpu.cpsr);
        try std.testing.expectEqual(expected, cpu.readFlags());
    }
}

test "ARM conditions across all NZCV combinations" {
    // Each mask is a truth table: bit i is the result for NZCV equal to i.
    const passing_flags = [16]u16{
        0xF0F0, 0x0F0F, 0xCCCC, 0x3333, // EQ, NE, CS, CC.
        0xFF00, 0x00FF, 0xAAAA, 0x5555, // MI, PL, VS, VC.
        0x0C0C, 0xF3F3, 0xAA55, 0x55AA, // HI, LS, GE, LT.
        0x0A05, 0xF5FA, 0xFFFF, 0x0000, // GT, LE, AL, reserved.
    };
    for (passing_flags, 0..) |mask, condition_index| {
        const condition: u4 = @intCast(condition_index);
        for (0..16) |combination| {
            const bits: u4 = @intCast(combination);
            const flags: Flags = @bitCast(bits);
            const expected = (mask >> bits) & 1 != 0;
            try std.testing.expectEqual(expected, conditionPassed(condition, flags));
        }
    }
}

test "arithmetic result and NZCV match wide addition at carry and overflow boundaries" {
    const values = [_]u32{ 0, 1, 2, 0x7ffffffe, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff };
    for (values) |left| {
        for (values) |right| {
            for ([_]bool{ false, true }) |carry| {
                try std.testing.expectEqualDeep(portableAddWithCarry(left, right, carry), addWithCarry(left, right, carry));
            }
        }
    }
}
