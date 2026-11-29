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

const stack_pointer: u4 = 13;
const link_register: u4 = 14;
const program_counter: u4 = 15;
const thumb_bit: u32 = 1 << 5;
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

pub fn step(self: *Cpu, bus: anytype) error{ PipelineNotReady, UnsupportedInstruction }!void {
    if (self.cpsr & thumb_bit != 0) {
        return self.stepQueuedThumb(bus);
    }
    return self.stepArm(bus);
}

pub fn inArmState(self: *const Cpu) bool {
    return self.cpsr & thumb_bit == 0;
}

pub fn stepQueuedThumb(self: *Cpu, bus: anytype) error{ PipelineNotReady, UnsupportedInstruction }!void {
    const queued = self.pipeline orelse return error.PipelineNotReady;
    return self.stepThumb(bus, @truncate(queued[0]));
}

pub fn stepArm(self: *Cpu, bus: anytype) error{ PipelineNotReady, UnsupportedInstruction }!void {
    const queued = self.pipeline orelse return error.PipelineNotReady;
    const instruction = queued[0];
    const key: u8 = @truncate(instruction >> 20);
    return ArmDispatch(@TypeOf(bus)).table[key](self, bus, instruction);
}

// Bits 27..20 encode the ALU operation and operand form. Other families
// share a handler and use the full instruction for their addressing fields.
fn ArmDispatch(comptime BusPtr: type) type {
    return struct {
        const Handler = *const fn (*Cpu, BusPtr, u32) error{UnsupportedInstruction}!void;
        const table = blk: {
            @setEvalBranchQuota(5000);
            var handlers: [256]Handler = undefined;
            for (&handlers, 0..) |*entry, key| {
                entry.* = switch (key) {
                    0x00...0x3f => dataHandler(@intCast(key)),
                    // Immediate pre-indexed LDR/STR without writeback.
                    0x40...0x7f => if (key & 0x32 == 0x10) immediateTransfer(@intCast(key)) else transfer,
                    0x80...0x9f => blockTransfer,
                    0xa0...0xbf => branch,
                    0xc0...0xef => coprocessor,
                    else => swi,
                };
            }
            break :blk handlers;
        };

        fn dataHandler(comptime key: u8) Handler {
            return &struct {
                fn run(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
                    // Unconditional ADD immediate can write an ordinary register and advance directly.
                    if (key == 0x28 and instruction >> 28 == 0xe) {
                        const destination: u4 = @truncate(instruction >> 12);
                        if (destination != program_counter) {
                            const base = cpu.readRegister(@truncate(instruction >> 16));
                            cpu.writeGeneralRegister(destination, base +% armImmediateValue(@truncate(instruction)));
                            _ = cpu.advanceArmPipeline(bus);
                            return;
                        }
                    }
                    // Supply the known opcode bits so the compiler specializes the ALU operation.
                    const word = (instruction & 0xf00f_ffff) | (@as(u32, key) << 20);
                    if (try decodeArmDataProcessing(word)) |decoded| {
                        cpu.stepArmDataProcessing(bus, decoded);
                    } else try cpu.stepArmMisc(bus, word);
                }
            }.run;
        }

        fn immediateTransfer(comptime key: u8) Handler {
            return &struct {
                fn run(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
                    const word = (instruction & 0xf00f_ffff) | (@as(u32, key) << 20);
                    return @call(.always_inline, executeArmTransfer, .{ cpu, bus, word, .immediate });
                }
            }.run;
        }

        fn transfer(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            return cpu.executeArmTransfer(bus, instruction, .single);
        }

        fn blockTransfer(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            return cpu.executeArmBlockTransfer(bus, instruction);
        }

        fn branch(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            const condition: u4 = @truncate(instruction >> 28);
            if (condition == 0xF) return error.UnsupportedInstruction;
            cpu.executeArmBranch(bus, instruction, condition);
        }

        fn swi(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            const condition: u4 = @truncate(instruction >> 28);
            if (condition == 0xF) return error.UnsupportedInstruction;
            cpu.executeArmSwi(bus, condition);
        }

        fn coprocessor(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            const condition: u4 = @truncate(instruction >> 28);
            if (condition == 0xF) return error.UnsupportedInstruction;
            _ = cpu.advanceArmPipeline(bus);
            if (conditionPassed(condition, cpu.readFlags()))
                cpu.enterException(bus, .undefined_instruction, 0x04, cpu.instruction_address);
        }
    };
}

// These encodings overlap data processing and require additional opcode bits.
inline fn stepArmMisc(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    if (instruction & 0x0FFF_FFF0 == 0x012F_FF10) {
        try self.executeArmBx(bus, instruction);
        return;
    }
    if (instruction & 0x0FBF_0FFF == 0x010F_0000) {
        try self.executeArmMrs(bus, instruction);
        return;
    }
    if (instruction & 0x0FB0_FFF0 == 0x0120_F000 or
        instruction & 0x0FB0_F000 == 0x0320_F000)
    {
        try self.executeArmMsr(bus, instruction);
        return;
    }
    if (instruction & 0x0FB0_0FF0 == 0x0100_0090) {
        try self.executeArmSwap(bus, instruction);
        return;
    }
    // Multiply encodings overlap the data-processing space.
    if (isArmMultiply(instruction)) {
        if (instruction >> 28 == 15) return error.UnsupportedInstruction;
        // The multiplier samples operands after the sequential fetch (R15 = PC + 12).
        _ = self.advanceArmPipeline(bus);
        if (self.executeArmMultiply(instruction)) |target| {
            self.instruction_address = target & ~@as(u32, 3);
            self.refillArmPipeline(bus);
        }
        return;
    }
    if (isArmExtraTransfer(instruction))
        return self.executeArmTransfer(bus, instruction, .extra);
    return error.UnsupportedInstruction;
}

inline fn stepArmDataProcessing(self: *Cpu, bus: anytype, decoded: ArmDataProcessing) void {
    if (decoded.condition != 0xE and !conditionPassed(decoded.condition, self.readFlags())) {
        _ = self.advanceArmPipeline(bus);
        return;
    }
    const redirect = self.executeArmDataProcessing(decoded);
    _ = self.advanceArmPipeline(bus);
    if (decoded.destination == program_counter) self.finishArmAluPc(bus, decoded.set_flags, redirect);
}

// PC and status writes share the same rare refill path across ALU handlers.
noinline fn finishArmAluPc(self: *Cpu, bus: anytype, set_flags: bool, redirect: ?u32) void {
    // In User and System modes this reads back the flags the ALU just wrote.
    if (set_flags) self.cpsr = self.readSpsr();
    if (redirect) |target| {
        if (self.cpsr & thumb_bit != 0) {
            self.instruction_address = target & ~@as(u32, 1);
            self.refillThumbPipeline(bus);
        } else {
            self.instruction_address = target & ~@as(u32, 3);
            self.refillArmPipeline(bus);
        }
    } else if (self.cpsr & thumb_bit != 0) {
        // Test and compare encodings with Rd = PC restore status without branching.
        self.refillThumbPipeline(bus);
    }
}

fn executeArmSwap(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;
    if (!conditionPassed(condition, self.readFlags())) {
        _ = self.advanceArmPipeline(bus);
        return;
    }

    const base: u4 = @truncate(instruction >> 16);
    const destination: u4 = @truncate(instruction >> 12);
    const source: u4 = @truncate(instruction);
    // Both address and store data see PC + 12 after the sequential fetch.
    _ = self.advanceArmPipeline(bus);
    const address = self.readRegister(base);
    const outgoing = self.readRegister(source);

    // Read and write as one instruction, before replacing any aliased source register.
    const incoming: u32 = if (instruction & (1 << 22) != 0) blk: {
        const previous = bus.readData(u8, address);
        bus.writeData(u8, address, @truncate(outgoing));
        break :blk previous;
    } else blk: {
        const previous = std.math.rotr(u32, bus.readData(u32, address), (address & 3) * 8);
        bus.writeData(u32, address, outgoing);
        break :blk previous;
    };
    self.internal_cycles += 1;
    if (destination == program_counter) {
        self.instruction_address = incoming & ~@as(u32, 3);
        self.refillArmPipeline(bus);
    } else {
        self.writeGeneralRegister(destination, incoming);
    }
}

fn blockTransferRange(word: u32, base: u32, count: u32) struct { address: u32, updated_base: u32 } {
    const increment = word & (1 << 23) != 0;
    const before = word & (1 << 24) != 0;
    const updated_base = if (increment) base +% (count * 4) else base -% (count * 4);
    // Even decrementing modes transfer the lowest register at the lowest address.
    const start = if (increment) base else updated_base;
    return .{ .address = start +% @as(u32, if (before == increment) 4 else 0), .updated_base = updated_base };
}

fn executeArmBlockTransfer(
    self: *Cpu,
    bus: anytype,
    instruction: u32,
) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;
    if (!conditionPassed(condition, self.readFlags())) {
        _ = self.advanceArmPipeline(bus);
        return;
    }

    const special = instruction & (1 << 22) != 0;
    const writeback = instruction & (1 << 21) != 0;
    const load = instruction & (1 << 20) != 0;
    const base_register: u4 = @truncate(instruction >> 16);
    var registers: u16 = @truncate(instruction);
    // An empty list transfers PC but moves the base by sixteen words.
    const count: u32 = if (registers == 0) 16 else @popCount(registers);
    if (registers == 0) registers = 1 << program_counter;

    const loads_pc = load and registers & (1 << program_counter) != 0;
    const return_status = if (special and loads_pc) self.readSpsr() else null;
    const user_bank = special and !loads_pc;

    const base = self.readRegister(base_register);
    const range = blockTransferRange(instruction, base, count);
    const updated_base = range.updated_base;
    var address = range.address;
    const base_in_list = registers & (@as(u16, 1) << base_register) != 0;
    const first_register: u4 = @intCast(@ctz(registers));
    _ = self.advanceArmPipeline(bus);

    // A contiguous list of unbanked registers maps directly to a slice of words.
    if (@hasDecl(@TypeOf(bus.*), "transferRegisterWords") and !special and
        !base_in_list and base_register != program_counter and count >= 4 and registers & 0xE000 == 0 and self.mode() != .fiq and
        (registers >> first_register) == (@as(u16, 1) << @intCast(count)) - 1)
    {
        const words = self.registers[first_register..][0..count];
        if (bus.transferRegisterWords(range.address, words, load)) {
            if (load) self.internal_cycles += 1;
            if (writeback) self.writeGeneralRegister(base_register, updated_base);
            return;
        }
    }

    var target: ?u32 = null;
    while (registers != 0) {
        const register: u4 = @intCast(@ctz(registers));
        registers &= registers - 1;
        if (load) {
            const value = bus.readData(u32, address);
            if (register == program_counter) {
                target = value;
            } else if (user_bank) {
                self.registers[register] = value;
            } else {
                self.writeGeneralRegister(register, value);
            }
        } else {
            // ARM7 stores the updated base if an earlier register transferred first.
            const value = if (writeback and register == base_register and register != first_register)
                updated_base
            else if (user_bank and register != program_counter)
                self.registers[register]
            else
                self.readRegister(register);
            bus.writeData(u32, address, value);
        }
        address +%= 4;
    }
    if (load) self.internal_cycles += 1;
    if (writeback and (!load or !base_in_list)) {
        if (base_register == program_counter) {
            target = updated_base;
        } else if (user_bank) {
            self.registers[base_register] = updated_base;
        } else {
            self.writeGeneralRegister(base_register, updated_base);
        }
    }
    if (target) |value| {
        // Writeback belongs to the old bank; restore CPSR before fetching the return target.
        if (return_status) |status| self.cpsr = status;
        if (self.cpsr & thumb_bit != 0) {
            self.instruction_address = value & ~@as(u32, 1);
            self.refillThumbPipeline(bus);
        } else {
            self.instruction_address = value & ~@as(u32, 3);
            self.refillArmPipeline(bus);
        }
    }
}

fn executeArmTransfer(
    self: *Cpu,
    bus: anytype,
    instruction: u32,
    comptime form: enum { single, extra, immediate },
) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;
    if (condition != 0xE and !conditionPassed(condition, self.readFlags())) {
        _ = self.advanceArmPipeline(bus);
        return;
    }

    const modifier = if (form == .immediate) .always_inline else .auto;
    const transfer = try @call(modifier, decodeArmTransfer, .{ self, instruction, form == .extra });
    _ = self.advanceArmPipeline(bus);
    @call(modifier, finishArmTransfer, .{ self, bus, transfer });
}

fn isArmMultiply(word: u32) bool {
    return word & 0x0FC0_00F0 == 0x0000_0090 or word & 0x0F80_00F0 == 0x0080_0090;
}

fn isArmExtraTransfer(word: u32) bool {
    // Bits 6..5 distinguish these transfers from multiply and swap.
    return word & 0x0E00_0090 == 0x0000_0090 and word & 0x60 != 0;
}

const ArmTransfer = struct {
    const Operation = enum {
        word,
        byte,
        halfword,
        signed_byte,
        signed_halfword,

        fn Data(comptime op: Operation) type {
            return switch (op) {
                .word => u32,
                .halfword, .signed_halfword => u16,
                .byte, .signed_byte => u8,
            };
        }

        fn loadValue(comptime op: Operation, value: op.Data(), address: u32) u32 {
            return switch (op) {
                .word, .halfword => std.math.rotr(u32, value, (address & (@sizeOf(op.Data()) - 1)) * 8),
                .byte => value,
                .signed_byte => signExtendByte(value),
                .signed_halfword => signedHalfwordValue(value, address),
            };
        }
    };

    operation: Operation,
    address: u32,
    updated_base: u32,
    base_register: u4,
    data_register: u4,
    load: bool,
    writeback: bool,
};

fn decodeArmTransfer(self: *Cpu, instruction: u32, extra: bool) error{UnsupportedInstruction}!ArmTransfer {
    const pre_index = instruction & (1 << 24) != 0;
    const add = instruction & (1 << 23) != 0;
    const writeback_bit = instruction & (1 << 21) != 0;
    const load = instruction & (1 << 20) != 0;
    const base_register: u4 = @truncate(instruction >> 16);
    const data_register: u4 = @truncate(instruction >> 12);
    const offset_register: u4 = @truncate(instruction);
    // Post-indexed T forms use the same data bus path until it models access privilege.
    const writeback = !pre_index or writeback_bit;

    const operation: ArmTransfer.Operation = if (extra) switch (@as(u2, @truncate(instruction >> 5))) {
        1 => .halfword,
        2 => .signed_byte,
        3 => .signed_halfword,
        else => unreachable,
    } else if (instruction & (1 << 22) != 0) .byte else .word;

    const offset: u32 = if (extra) blk: {
        if (!load and operation != .halfword) return error.UnsupportedInstruction;
        if (instruction & (1 << 22) != 0) {
            break :blk ((instruction >> 4) & 0xF0) | (instruction & 0xF);
        }
        // Register offsets consume Rm only; bits 11–8 do not contribute.
        break :blk self.readRegister(offset_register);
    } else if (instruction & (1 << 25) != 0) blk: {
        if (instruction & (1 << 4) != 0) return error.UnsupportedInstruction;
        break :blk self.shiftedRegisterOperand(.{
            .register = offset_register,
            .kind = @truncate(instruction >> 5),
            .amount = .{ .immediate = @truncate(instruction >> 7) },
        }).value;
    } else instruction & 0xFFF;

    const base = self.readRegister(base_register);
    const updated_base = if (add) base +% offset else base -% offset;
    const address = if (pre_index) updated_base else base;
    return .{
        .operation = operation,
        .address = address,
        .updated_base = updated_base,
        .base_register = base_register,
        .data_register = data_register,
        .load = load,
        .writeback = writeback,
    };
}

fn finishArmTransfer(self: *Cpu, bus: anytype, transfer: ArmTransfer) void {
    if (!transfer.load) {
        // A store of R15 sees the PC after the sequential fetch (instruction + 12).
        const value = self.readRegister(transfer.data_register);
        switch (transfer.operation) {
            .word => bus.writeData(u32, transfer.address, value),
            .byte => bus.writeData(u8, transfer.address, @truncate(value)),
            .halfword => bus.writeData(u16, transfer.address, @truncate(value)),
            .signed_byte, .signed_halfword => unreachable,
        }
        if (transfer.writeback) self.writeTransferBase(bus, transfer.base_register, transfer.updated_base);
        return;
    }

    const value = switch (transfer.operation) {
        inline else => |op| op.loadValue(bus.readData(op.Data(), transfer.address), transfer.address),
    };
    // The load completes with an internal cycle before the result is available.
    self.internal_cycles += 1;
    if (transfer.writeback and transfer.base_register != transfer.data_register) {
        self.writeTransferBase(bus, transfer.base_register, transfer.updated_base);
    }
    if (transfer.data_register == program_counter) {
        self.instruction_address = value & ~@as(u32, 3);
        self.refillArmPipeline(bus);
    } else {
        self.writeGeneralRegister(transfer.data_register, value);
    }
}

fn writeTransferBase(self: *Cpu, bus: anytype, base: u4, updated: u32) void {
    if (base == program_counter) {
        // Address generation saw PC + 8. Writeback sees PC + 12 after the fetch.
        self.instruction_address = (updated +% 4) & ~@as(u32, 3);
        self.refillArmPipeline(bus);
    } else {
        self.writeGeneralRegister(base, updated);
    }
}

// Bits 15..6 identify every Thumb operation. Ignore operand bits within that
// index so entries for different registers or offsets share the same handler.
fn thumbOpcode(bits: u16) u16 {
    return switch (bits) {
        0x1800...0x1fff, 0x5000...0x5fff => bits & 0xfe00,
        0x4000...0x43ff => bits & 0xffc0,
        0x4400...0x47ff, 0xb000...0xbfff, 0xd000...0xdfff => bits & 0xff00,
        else => bits & 0xf800,
    };
}

fn ThumbDispatch(comptime BusPtr: type) type {
    return struct {
        const Handler = *const fn (*Cpu, BusPtr, u16) error{UnsupportedInstruction}!void;
        const table = blk: {
            @setEvalBranchQuota(20000);
            var handlers: [1024]Handler = undefined;
            for (&handlers, 0..) |*entry, index| {
                entry.* = handler(thumbOpcode(@as(u16, @intCast(index)) << 6));
            }
            break :blk handlers;
        };

        fn handler(comptime opcode: u16) Handler {
            return &struct {
                fn run(cpu: *Cpu, bus: BusPtr, instruction: u16) error{UnsupportedInstruction}!void {
                    return cpu.stepThumbDecoded(bus, opcode, instruction);
                }
            }.run;
        }
    };
}

const InstructionRun = struct { steps: usize = 0, cycles: u64 = 0 };

// Each opcode shares the scalar ALU rules with its operation and flag behavior fixed.
const ArmAlu = struct {
    const Handler = *const fn (*Cpu, u32) void;
    fn table(comptime bank: ArmAluBank) *const [512]Handler {
        return &comptime blk: {
            @setEvalBranchQuota(5000);
            // Bits 6:4 select the register shifter. Immediate literals share one handler.
            var entries: [512]Handler = undefined;
            for (&entries, 0..) |*slot, index| {
                const key: u6 = @intCast(index >> 3);
                slot.* = handler(bank, key, if (key & 0x20 != 0) 0 else @truncate(index));
            }
            break :blk entries;
        };
    }

    fn handler(comptime bank: ArmAluBank, comptime key: u6, comptime shift_form: u3) Handler {
        return &struct {
            fn execute(cpu: *Cpu, word: u32) void {
                executeClass(cpu, word, key, shift_form, bank);
            }
        }.execute;
    }

    inline fn executeClass(cpu: *Cpu, word: u32, comptime key: u6, comptime shift_form: u3, comptime bank: ArmAluBank) void {
        var decoded: ArmDataProcessing = @bitCast(word);
        decoded.immediate = key & 0x20 != 0;
        decoded.operation = @enumFromInt(@as(u4, @truncate(key >> 1)));
        if (key & 0x20 == 0) decoded.operand = (decoded.operand & ~@as(u12, 0x70)) | (@as(u12, shift_form) << 4);
        decoded.set_flags = key & 1 != 0;
        _ = cpu.executeArmAlu(decoded, bank);
    }
};

// The slowest direct data access here is a 32-bit EWRAM load plus its internal cycle.
const max_sequential_data_cycles = timing.ramAccessCycles(u32, 0x02) + 1;

// Interpret sequential ARM words from the live pipeline. Each entry either
// retires one instruction or leaves it queued for the general handler.
fn ArmSequential(comptime BusPtr: type) type {
    return struct {
        const Handler = *const fn (*Cpu, BusPtr, u32) ?u8;
        const table = blk: {
            @setEvalBranchQuota(200000);
            var entries: [4096]?Handler = @splat(null);
            // Bits 27:20 and 7:4 select the family, ALU operation or addressing mode.
            for (&entries, 0..) |*slot, key| {
                const word = @as(u32, @intCast(key >> 4)) << 20 | @as(u32, @intCast(key & 15)) << 4;
                if (decodeArmDataProcessing(word) catch unreachable) |decoded| {
                    slot.* = alu(@truncate(word >> 20), if (decoded.immediate) 0 else @truncate(word >> 4));
                } else if (word & 0x0f20_0000 == 0x0500_0000) {
                    // Immediate word or byte offset, pre-indexed without writeback.
                    slot.* = transfer(if (word & (1 << 22) == 0) .word else .byte, word & (1 << 20) != 0, word & (1 << 23) != 0, false);
                } else if (word & 0x0f60_00f0 == 0x0140_00b0) {
                    // The same addressing mode with a split halfword offset.
                    slot.* = transfer(.halfword, word & (1 << 20) != 0, word & (1 << 23) != 0, true);
                }
            }
            break :blk entries;
        };
        fn alu(comptime key: u6, comptime shift: u3) Handler {
            const operation: @FieldType(ArmDataProcessing, "operation") = @enumFromInt(@as(u4, @truncate(key >> 1)));
            return &struct {
                fn run(cpu: *Cpu, _: BusPtr, word: u32) ?u8 {
                    const decoded: ArmDataProcessing = @bitCast(word);
                    if (decoded.destination == program_counter) return null;
                    if ((operation == .mov or operation == .mvn) and decoded.source != 0) return null;
                    ArmAlu.executeClass(cpu, word, key, shift, .unbanked);
                    return @intFromBool(key & 32 == 0 and shift & 1 != 0);
                }
            }.run;
        }
        fn transfer(comptime op: ArmTransfer.Operation, comptime load: bool, comptime up: bool, comptime split: bool) Handler {
            return &struct {
                fn run(cpu: *Cpu, bus: BusPtr, word: u32) ?u8 {
                    const reg: u4 = @truncate(word >> 12);
                    if (reg == program_counter) return null;
                    const base = cpu.aluRegister(.unbanked, @truncate(word >> 16), false);
                    const offset = if (split) (word >> 4 & 0xf0) | (word & 15) else word & 0xfff;
                    return cpu.accessRam(bus, .work_and_video, op, if (up) base +% offset else base -% offset, reg, load, max_sequential_data_cycles);
                }
            }.run;
        }
    };
}

noinline fn runArmSequential(self: *Cpu, bus: anytype, code: anytype, queue: *[2]u32, limit: usize, budget: u64) InstructionRun {
    const fetch_cycles = @TypeOf(code).fetchCycles(u32);
    const start = self.instruction_address;
    const fetch = start + 8;
    if (!code.contains(fetch)) return .{};
    const lookahead = code.bytes[@TypeOf(code).offset(fetch)..];
    const count = @min(limit, lookahead.len / 4);
    var run: InstructionRun = .{};
    var pair = queue.*;
    while (run.steps < count and budget - run.cycles >= fetch_cycles + max_sequential_data_cycles) {
        const word = pair[0];
        const condition: u4 = @truncate(word >> 28);
        if (condition != 14 and (condition == 15 or !conditionPassed(condition, self.readFlags()))) break;
        const key = (word >> 16 & 0xff0) | (word >> 4 & 15);
        const handler = ArmSequential(@TypeOf(bus)).table[key] orelse break;
        // Latch before the data beat in case this instruction overwrites its own lookahead.
        const next = std.mem.readInt(u32, lookahead[4 * run.steps ..][0..4], .little);
        const data = handler(self, bus, word) orelse break;
        pair = .{ pair[1], next };
        run.steps += 1;
        self.instruction_address = start + @as(u32, @intCast(run.steps * 4));
        run.cycles += fetch_cycles + data;
    }
    queue.* = pair;
    return run;
}

/// Short or branch-heavy sequences favor the general handler. Sample a few
/// stretches per frame and PC bucket. A collision changes only dispatch cost.
pub const ArmDispatchHint = struct {
    const sample_size = 16;
    const min_mean_steps = 6;
    observations: u8 = 0,
    instructions: u16 = 0,

    fn record(self: *ArmDispatchHint, length: usize) void {
        if (self.observations == sample_size) return;
        self.observations += 1;
        self.instructions += @intCast(@min(length, 32));
    }
};

/// Stream ARM from a fixed-latency mapping until the instruction or event budget ends.
pub fn runMappedArm(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64, comptime indexed_jumps: bool) InstructionRun {
    return self.runMappedArmLoop(bus, code, limit, budget, indexed_jumps, !indexed_jumps, null);
}

pub fn runMappedArmAdaptive(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64, hint: *ArmDispatchHint) InstructionRun {
    const learning = hint.observations < ArmDispatchHint.sample_size;
    if (learning or hint.instructions >= ArmDispatchHint.sample_size * ArmDispatchHint.min_mean_steps)
        return self.runMappedArmLoop(bus, code, limit, budget, false, true, if (learning) hint else null);
    return self.runMappedArmLoop(bus, code, limit, budget, false, false, null);
}

noinline fn runMappedArmLoop(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64, comptime indexed_jumps: bool, comptime sequential: bool, hint: ?*ArmDispatchHint) InstructionRun {
    const region = @TypeOf(code).region;
    const fetch_cycles = @TypeOf(code).fetchCycles(u32);
    var queue = self.pipeline orelse return .{};
    var run: InstructionRun = .{};
    // Only the last retired instruction can leave a Game Pak data sequence open.
    var rom_step: usize = 0;
    var next_rom_address: u32 = undefined;
    const internal_before = self.internal_cycles;
    // Instructions that switch modes leave the runner before changing CPSR.
    const unbanked = self.mode() == .system or self.mode() == .user;
    const alu_table = if (unbanked) ArmAlu.table(.unbanked) else if (self.mode() == .irq) ArmAlu.table(.irq) else ArmAlu.table(.current);
    while (run.steps < limit and budget - run.cycles >= fetch_cycles) {
        // The indexed-jump runner handles short, frequently redirected sequences itself.
        if (sequential and unbanked) {
            const straight = self.runArmSequential(bus, code, &queue, limit - run.steps, budget - run.cycles);
            // Very short remaining budgets give little information about the code.
            if (hint != null and budget - run.cycles >= 10 * fetch_cycles + max_sequential_data_cycles and limit - run.steps >= 10)
                hint.?.record(straight.steps);
            run.steps += straight.steps;
            run.cycles += straight.cycles;
            if (run.steps == limit or budget - run.cycles < fetch_cycles) break;
        }
        const pc = self.instruction_address;
        const fetch = pc +% 8;
        if (!code.contains(fetch)) break;
        const word = queue[0];
        const condition: u4 = @truncate(word >> 28);
        if (condition == 0xF) break;
        const execute = condition == 0xE or conditionPassed(condition, self.readFlags());
        // A store may replace the word being fetched. The pipeline sees its old contents.
        const next = code.read(u32, fetch);
        const immediate_branch = word & 0x0E00_0000 == 0x0A00_0000;
        if (immediate_branch or word & 0x0FFF_FFF0 == 0x012F_FF10) {
            if (execute) {
                const target = if (immediate_branch) armBranchTarget(pc, word) else target: {
                    const address = self.readRegister(@truncate(word));
                    if (address & 1 != 0) break;
                    break :target address & ~@as(u32, 3);
                };
                if (!code.contains(target) or !code.contains(target +% 4) or budget - run.cycles < 3 * fetch_cycles) break;
                if (immediate_branch and word & (1 << 24) != 0) self.writeGeneralRegister(link_register, pc + 4);
                queue = .{ code.read(u32, target), code.read(u32, target + 4) };
                self.instruction_address = target;
                run.cycles += 3 * fetch_cycles;
                run.steps += 1;
                continue;
            }
        } else if (word & 0x0C00_0000 == 0x0400_0000) {
            if (execute) {
                // A word-indexed jump can refill the local queue and keep the current cycle budget.
                if (region == .iwram and indexed_jumps and word & 0x0FF0_FFF0 == 0x0790_F100) {
                    if (budget - run.cycles < iwram_load_pc_cycles) break;
                    const base = self.readRegister(@truncate(word >> 16));
                    const index = self.readRegister(@truncate(word));
                    const target = iwramJumpTarget(bus, base +% (index << 2)) orelse break;
                    queue = .{ code.read(u32, target), code.read(u32, target + 4) };
                    self.instruction_address = target;
                    self.internal_cycles += 1;
                    bus.iwram_data_cycles += 1;
                    run.cycles += iwram_load_pc_cycles;
                    run.steps += 1;
                    continue;
                }
                const data_budget = budget - run.cycles - fetch_cycles;
                const cycles = @call(.always_inline, runArmRamTransfer, .{
                    self, bus, word, false, data_budget,
                });
                run.cycles += cycles orelse rom: {
                    if (region != .iwram) break;
                    const read = self.loadMappedUnsignedByte(bus, word, data_budget) orelse break;
                    rom_step = run.steps + 1;
                    next_rom_address = read.next_address;
                    break :rom read.cycles;
                };
            }
        } else if (decodeArmDataProcessing(word) catch break) |decoded| {
            if (execute) {
                if (decoded.destination == program_counter) break;
                const extra: u64 = @intFromBool(decoded.registerShift());
                if (budget - run.cycles - fetch_cycles < extra) break;
                const key = ((word >> 17) & 0x1f8) | ((word >> 4) & 7);
                alu_table[key](self, word);
                run.cycles += extra;
            }
        } else if (word & 0x0E00_0000 == 0x0800_0000) {
            if (execute) run.cycles += self.runArmRamBlock(bus, word, budget - run.cycles - fetch_cycles) orelse break;
        } else if (isArmMultiply(word)) {
            if (execute) {
                // The multiplier samples PC after the fetch. Leave redirects and device
                // boundaries to the timed step. Six internal cycles cover even UMLAL.
                if (budget - run.cycles - fetch_cycles < 6 or (word >> 16) & 15 == program_counter or
                    (word & (1 << 23) != 0 and (word >> 12) & 15 == program_counter)) break;
                const left: u4 = @truncate(word);
                const right: u4 = @truncate(word >> 8);
                const plain_mul = word & 0x00B0_0000 == 0;
                if (plain_mul and unbanked and left != program_counter and right != program_counter) {
                    const operand = self.registers[right];
                    const cycles = timing.multiplyCycles(operand, true);
                    self.registers[@as(u4, @truncate(word >> 16))] = self.registers[left] *% operand;
                    self.internal_cycles += cycles;
                    run.cycles += cycles;
                    // Probe a straight-line run after MUL when the next word is
                    // unconditional register arithmetic with the flag bit clear.
                    if (region == .iwram and queue[1] & 0xFE10_0000 == 0xE000_0000) {
                        const tail = self.runIwramProducts(
                            bus,
                            pc + 4,
                            .{ queue[1], next },
                            limit - run.steps - 1,
                            budget - run.cycles - fetch_cycles,
                        );
                        if (tail.steps != 0) {
                            run.steps += tail.steps + 1;
                            run.cycles += tail.cycles + 1;
                            queue = self.pipeline.?;
                            continue;
                        }
                    }
                } else {
                    self.instruction_address = pc + 4;
                    const before = self.internal_cycles;
                    _ = self.executeArmMultiply(word);
                    run.cycles += self.internal_cycles - before;
                }
            }
        } else if (isArmExtraTransfer(word)) {
            if (execute) {
                const data_budget = budget - run.cycles - fetch_cycles;
                if (word & 0x0010_0060 == 0x0010_0040) {
                    const signed = self.loadMappedSignedByte(bus, word, data_budget) orelse break;
                    run.cycles += signed.cycles;
                    if (signed.next_address) |next_address| {
                        rom_step = run.steps + 1;
                        next_rom_address = next_address;
                    }
                } else {
                    run.cycles += @call(.never_inline, runArmRamTransfer, .{
                        self, bus, word, true, data_budget,
                    }) orelse break;
                }
            }
        } else break;
        queue = .{ queue[1], next };
        self.instruction_address = pc + 4;
        run.cycles += fetch_cycles;
        run.steps += 1;
    }
    if (run.steps != 0) {
        self.pipeline = queue;
        const internal = self.internal_cycles - internal_before;
        bus.finishRamCodeRun(run.cycles - internal, internal, queue[1]);
        if (rom_step == run.steps) bus.next_rom_data_address = next_rom_address;
    }
    return run;
}

// Continue straight-line integer arithmetic with the pipeline in registers.
// These operations use ordinary registers and cannot observe or change memory.
noinline fn runIwramProducts(
    self: *Cpu,
    bus: anytype,
    start_pc: u32,
    prefetched: [2]u32,
    limit: usize,
    budget: u64,
) InstructionRun {
    var pc = start_pc;
    var current = prefetched;
    var cycles: u64 = 0;
    var steps: usize = 0;
    var internal: u64 = 0;
    while (steps < limit and cycles < budget and (pc +% 8) >> 24 == 3) {
        const word = current[0];
        if (word & 0xf000_0000 != 0xe000_0000) break;
        if (word & 0x0ff0_00f0 == 0x0000_0090) {
            const rm: u4 = @truncate(word);
            const rs: u4 = @truncate(word >> 8);
            const rd: u4 = @truncate(word >> 16);
            if (rm == program_counter or rs == program_counter or rd == program_counter) break;
            const multiplier = self.registers[rs];
            const extra = timing.multiplyCycles(multiplier, true);
            if (budget - cycles <= extra) break;
            self.registers[rd] = self.registers[rm] *% multiplier;
            cycles += extra;
            internal += extra;
        } else {
            const rn: u4 = @truncate(word >> 16);
            const rd: u4 = @truncate(word >> 12);
            if (rn == program_counter or rd == program_counter) break;
            switch (word & 0x0ff0_0000) {
                // ADD with an immediate shift or plain register.
                0x0080_0000 => {
                    const rm: u4 = @truncate(word);
                    if (rm == program_counter or word & 16 != 0) break;
                    const right = self.shiftByEncodedAmount(
                        self.registers[rm],
                        @truncate(word >> 5),
                        @truncate(word >> 7),
                    );
                    self.registers[rd] = self.registers[rn] +% right.value;
                },
                // Immediate masks and offsets.
                0x03c0_0000 => self.registers[rd] = self.registers[rn] & ~armImmediateValue(@truncate(word)),
                0x0280_0000 => self.registers[rd] = self.registers[rn] +% armImmediateValue(@truncate(word)),
                0x0240_0000 => self.registers[rd] = self.registers[rn] -% armImmediateValue(@truncate(word)),
                else => break,
            }
        }
        current = .{ current[1], bus.iwramWord(pc + 8) };
        pc += 4;
        cycles += 1;
        steps += 1;
    }
    if (steps != 0) {
        self.pipeline = current;
        self.instruction_address = pc;
        self.internal_cycles += internal;
    }
    return .{ .steps = steps, .cycles = cycles };
}

const MappedRomByte = struct { cycles: u8, next_address: u32 };

inline fn loadMappedRomByte(
    self: *Cpu,
    bus: anytype,
    address: u32,
    register: u4,
    comptime signed: bool,
    budget: u64,
) ?MappedRomByte {
    const offset = address -% @TypeOf(bus.*).rom_base;
    if (offset >= 0x0200_0000 or offset >= bus.rom.len or bus.matrix != null) return null;
    const cycles = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0) + 1;
    if (cycles > budget or bus.gpioRegister(address)) return null;
    const byte = bus.rom[offset];
    self.writeGeneralRegister(register, if (signed) signExtendByte(byte) else byte);
    self.internal_cycles += 1;
    return .{ .cycles = cycles, .next_address = (address & ~@as(u32, 1)) + 2 };
}

// The IWRAM opcode fetch ends any previous cartridge data sequence.
noinline fn loadMappedUnsignedByte(
    self: *Cpu,
    bus: anytype,
    word: u32,
    budget: u64,
) ?MappedRomByte {
    if (word & 0x0F70_0000 != 0x0550_0000) return null;
    const register: u4 = @truncate(word >> 12);
    if (register == program_counter) return null;
    const base = self.readRegister(@truncate(word >> 16));
    const offset = word & 0xFFF;
    const address = if (word & (1 << 23) != 0) base +% offset else base -% offset;
    return self.loadMappedRomByte(bus, address, register, false, budget);
}

// Decode LDRSB once for both sample ROM and work RAM.
fn loadMappedSignedByte(self: *Cpu, bus: anytype, word: u32, budget: u64) ?struct { cycles: u8, next_address: ?u32 } {
    const transfer = @call(.always_inline, decodeArmTransfer, .{ self, word, true }) catch return null;
    if (transfer.data_register == program_counter or
        (transfer.writeback and transfer.base_register == program_counter)) return null;
    const rom = self.loadMappedRomByte(bus, transfer.address, transfer.data_register, true, budget);
    const cycles = if (rom) |read| read.cycles else self.accessRam(bus, .work, .signed_byte, transfer.address, transfer.data_register, true, budget) orelse return null;
    if (transfer.writeback and transfer.base_register != transfer.data_register)
        self.writeGeneralRegister(transfer.base_register, transfer.updated_base);
    return .{ .cycles = cycles, .next_address = if (rom) |read| read.next_address else null };
}

// Continue on the destination mapping up to the next event or unsupported
// instruction. A short return stub can redirect straight back to the caller.
pub noinline fn runArmAfterCrossing(self: *Cpu, bus: anytype, source: anytype, limit: usize, budget: u64) InstructionRun {
    if (limit == 0) return .{};
    const destination = bus.codeMapping(if (@TypeOf(source).region == .iwram) .vram else .iwram);
    if (self.tryMappedArmRedirect(bus, destination, budget, .cross_only)) |cycles|
        return .{ .steps = 1, .cycles = cycles };
    var run = self.runMappedArmLoop(bus, destination, limit, budget, false, false, null);
    if (run.steps != 0 and run.steps < limit) {
        if (self.tryMappedArmRedirect(bus, destination, budget - run.cycles, .cross_only)) |cycles| {
            run.steps += 1;
            run.cycles += cycles;
        }
    }
    return run;
}

const RedirectScope = enum { iwram_only, cross_only, either };
pub const iwram_load_pc_cycles = 5;

pub fn tryIwramLoadPc(self: *Cpu, bus: anytype, budget: u64) bool {
    return self.tryMappedArmRedirect(bus, bus.codeMapping(.iwram), budget, .iwram_only) != null;
}

// Read the live table and charge the source fetch, data beat, load completion
// and destination refill before committing the redirect.
pub noinline fn tryMappedArmRedirect(self: *Cpu, bus: anytype, source: anytype, budget: u64, comptime scope: RedirectScope) ?u8 {
    const word = (self.pipeline orelse return null)[0];
    if (word & 0xf000 != 0xf000 or !source.contains(self.instruction_address +% 8)) return null;
    const condition: u4 = @truncate(word >> 28);
    if (condition != 14 and !conditionPassed(condition, self.readFlags())) return null;
    const source_fetch = @TypeOf(source).fetchCycles(u32);
    var data_cycles: u8 = 0;
    var iwram_data: u8 = 0;
    const raw = if (word & 0x0d70_f000 == 0x0510_f000) load: {
        const base = self.readRegister(@truncate(word >> 16));
        const offset = if (word & (1 << 25) == 0) word & 0xfff else offset: {
            if (word & 0x70 != 0) return null;
            break :offset self.readRegister(@truncate(word)) << @as(u5, @truncate(word >> 7));
        };
        const address = if (word & (1 << 23) != 0) base +% offset else base -% offset;
        if (address & 3 != 0) return null;
        if (address >> 24 == 3) {
            data_cycles = timing.ramAccessCycles(u32, 3);
            iwram_data = data_cycles;
            break :load bus.iwramWord(address);
        }
        const video = bus.codeMapping(.vram);
        if (scope == .iwram_only or !video.contains(address)) return null;
        data_cycles = @TypeOf(video).fetchCycles(u32);
        break :load video.read(u32, address);
    } else if (scope != .iwram_only and word & 0x0fff_fff0 == 0x012f_ff10) bx: {
        const address = self.readRegister(@truncate(word));
        if (address & 1 != 0) return null;
        break :bx address;
    } else if (scope != .iwram_only and word & 0x0fff_fff0 == 0x01a0_f000)
        self.readRegister(@truncate(word))
    else
        return null;

    const target = raw & ~@as(u32, 3);
    const internal: u8 = @intFromBool(data_cycles != 0);
    inline for (.{ .iwram, .vram }) |region| {
        const same = @TypeOf(source).region == region;
        const eligible = if (same) scope != .cross_only and region == .iwram and iwram_data != 0 else scope != .iwram_only;
        if (eligible) {
            const code = bus.codeMapping(region);
            if (code.contains(target) and code.contains(target +% 4)) {
                const cost = source_fetch + data_cycles + internal + 2 * @TypeOf(code).fetchCycles(u32);
                if (cost > budget) return null;
                self.pipeline = .{ code.read(u32, target), code.read(u32, target + 4) };
                self.instruction_address = target;
                self.internal_cycles += internal;
                bus.iwram_data_cycles += iwram_data;
                bus.finishRamCodeRun(cost - internal, internal, self.pipeline.?[1]);
                return cost;
            }
        }
    }
    return null;
}

inline fn iwramJumpTarget(bus: anytype, address: u32) ?u32 {
    if (address >> 24 != 3 or address & 3 != 0) return null;
    const target = bus.iwramWord(address) & ~@as(u32, 3);
    if (target >> 24 != 3 or (target +% 4) >> 24 != 3) return null;
    return target;
}

// All bus beats must fit within one mapped bank and before the next device event.
noinline fn runArmRamBlock(self: *Cpu, bus: anytype, word: u32, budget: u64) ?u64 {
    const base: u4 = @truncate(word >> 16);
    var registers: u16 = @truncate(word);
    if (word & (1 << 22) != 0 or base == program_counter or registers == 0 or
        registers & ((@as(u16, 1) << base) | (1 << program_counter)) != 0) return null;
    const count: u32 = @popCount(registers);
    const range = blockTransferRange(word, self.readRegister(base), count);
    const bytes = bus.ramWordSpan(range.address, count) orelse return null;
    const region: u8 = @truncate(range.address >> 24);
    const data_cycles = count * timing.ramAccessCycles(u32, region);
    const load = word & (1 << 20) != 0;
    const cycles = data_cycles + @intFromBool(load);
    if (cycles > budget) return null;

    for (0..count) |i| {
        const register: u4 = @intCast(@ctz(registers));
        registers &= registers - 1;
        const location = bytes[i * 4 ..][0..4];
        if (load) {
            self.writeGeneralRegister(register, std.mem.readInt(u32, location, .little));
        } else {
            std.mem.writeInt(u32, location, self.readRegister(register), .little);
        }
    }
    if (!load and region == 6) bus.noteVramWrite(range.address & ~@as(u32, 3), count, 4);
    if (word & (1 << 21) != 0) self.writeGeneralRegister(base, range.updated_base);
    if (region == 3) bus.iwram_data_cycles += data_cycles;
    self.internal_cycles += @intFromBool(load);
    return cycles;
}

fn runArmRamTransfer(
    self: *Cpu,
    bus: anytype,
    word: u32,
    comptime extra: bool,
    budget: u64,
) ?u8 {
    // LDRH/STRH with a positive immediate offset or post-increment.
    if (extra and word & 0x0ee0_00f0 == 0x00c0_00b0) {
        const base: u4 = @truncate(word >> 16);
        const reg: u4 = @truncate(word >> 12);
        const pre = word & (1 << 24) != 0;
        if (reg == program_counter or (!pre and base == program_counter)) return null;
        const address = self.readRegister(base);
        const next = address +% ((word >> 4 & 0xf0) | (word & 15));
        const load = word & (1 << 20) != 0;
        const cycles = self.accessRam(bus, .work_and_video, .halfword, if (pre) next else address, reg, load, budget) orelse return null;
        if (!pre and (!load or reg != base)) self.writeGeneralRegister(base, next);
        return cycles;
    }
    if (!extra) switch (@as(u6, @truncate(word >> 20))) {
        // Pre-indexed word load with a positive immediate and no writeback.
        0x19 => {
            const destination: u4 = @truncate(word >> 12);
            if (destination == program_counter) return null;
            const address = self.readRegister(@truncate(word >> 16)) +% (word & 0xFFF);
            return self.accessRam(bus, .work_and_video, .word, address, destination, true, budget);
        },
        // Byte transfers with an unshifted register offset and no writeback.
        0x3C, 0x3D => if (word & 0xFF0 == 0) {
            const destination: u4 = @truncate(word >> 12);
            if (destination == program_counter) return null;
            const base = self.readRegister(@truncate(word >> 16));
            const address = base +% self.readRegister(@truncate(word));
            const load = word & (1 << 20) != 0;
            return self.accessRam(bus, .work, .byte, address, destination, load, budget);
        },
        // Post-indexed byte load with a positive immediate.
        0x0D => {
            const base: u4 = @truncate(word >> 16);
            const destination: u4 = @truncate(word >> 12);
            if (base == program_counter or destination == program_counter) return null;
            const address = self.readRegister(base);
            const cycles = self.accessRam(bus, .work, .byte, address, destination, true, budget) orelse return null;
            if (base != destination) self.writeGeneralRegister(base, address +% (word & 0xFFF));
            return cycles;
        },
        else => {},
    };
    // Leave indexed loads into PC to the redirect handler before evaluating the shifter.
    if (!extra and word & 0x0210_F000 == 0x0210_F000) return null;
    const transfer = @call(.always_inline, decodeArmTransfer, .{ self, word, extra }) catch return null;
    if (transfer.data_register == program_counter or
        (transfer.writeback and transfer.base_register == program_counter)) return null;
    const cycles = switch (transfer.operation) {
        inline else => |op| self.accessRam(bus, .work_and_video, op, transfer.address, transfer.data_register, transfer.load, budget) orelse return null,
    };
    if (transfer.writeback and (!transfer.load or transfer.base_register != transfer.data_register))
        self.writeGeneralRegister(transfer.base_register, transfer.updated_base);
    return cycles;
}

// Check the mapping and budget before committing either a register or a memory write.
inline fn accessRam(
    self: *Cpu,
    bus: anytype,
    comptime memory: enum { work, work_and_video, video_byte_load },
    comptime op: ArmTransfer.Operation,
    address: u32,
    register: u4,
    load: bool,
    budget: u64,
) ?u8 {
    const T = op.Data();
    const aligned = address & ~@as(u32, @sizeOf(T) - 1);
    const region: u8 = @truncate(address >> 24);
    const bytes = bus.workRamBytes(T, aligned) orelse blk: {
        if (load and region == 4) {
            const value = bus.readPassiveIo(T, aligned) orelse return null;
            if (bus.readEndsBatch(aligned)) return null;
            const cost = timing.ramAccessCycles(T, 4) + 1;
            if (cost > budget) return null;
            self.writeGeneralRegister(register, op.loadValue(value, address));
            self.internal_cycles += 1;
            return cost;
        }
        // A byte store to VRAM has mode-dependent duplication and OBJ rules.
        if (memory == .work or region != 6 or (T == u8 and (memory != .video_byte_load or !load))) return null;
        break :blk bus.videoRamBytes(T, aligned) orelse return null;
    };
    const data_cycles = timing.ramAccessCycles(T, region);
    const internal: u8 = @intFromBool(load);
    const cycles = data_cycles + internal;
    if (cycles > budget) return null;
    if (load) {
        self.writeGeneralRegister(register, op.loadValue(std.mem.readInt(T, bytes, .little), address));
    } else {
        std.mem.writeInt(T, bytes, @truncate(self.readRegister(register)), .little);
        if (memory != .work and region == 6) bus.noteVramWrite(aligned, 1, @sizeOf(T));
    }
    if (region == 3) bus.iwram_data_cycles += data_cycles;
    self.internal_cycles += internal;
    return cycles;
}

/// Each BIOS fetch costs one cycle. Work from the live queue, publishing the
/// final fetch latch and bus state when a budget or unsupported opcode ends the span.
pub fn runBiosArm(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64) InstructionRun {
    var queue = self.pipeline orelse return .{};
    var run: InstructionRun = .{};
    const internal_before = self.internal_cycles;
    var nonsequential = false;
    var next_rom_address: ?u32 = null;
    while (run.steps < limit and run.cycles < budget) {
        const pc = self.instruction_address;
        if (!code.contains(pc +% 8) or !code.contains(pc)) break;
        const word = queue[0];
        const condition: u4 = @truncate(word >> 28);
        if (condition == 15) break;
        const execute = condition == 14 or conditionPassed(condition, self.readFlags());
        var extra: u64 = 0;
        var rom_after: ?u32 = null;
        if (word & 0x0e00_0000 == 0x0a00_0000) {
            if (execute) {
                const target = armBranchTarget(pc, word);
                if (!code.contains(target) or !code.contains(target +% 4) or budget - run.cycles < 3) break;
                if (word & (1 << 24) != 0) self.writeGeneralRegister(link_register, pc + 4);
                const pair = code.read(u64, target);
                queue = .{ @truncate(pair), @truncate(pair >> 32) };
                self.instruction_address = target;
                next_rom_address = null;
                nonsequential = false;
                run.cycles += 3;
                run.steps += 1;
                continue;
            }
        } else if (word & 0x0e40_0000 == 0x0440_0000 or word & 0x0e50_00f0 == 0x0040_00b0) {
            if (execute) {
                extra = self.biosTransfer(bus, word, budget - run.cycles - 1, &rom_after) orelse break;
            }
        } else if (word != 0xe1a0_0000) { // MOV r0,r0 only advances the pipeline.
            const decoded = (decodeArmDataProcessing(word) catch break) orelse break;
            if (decoded.destination == program_counter) break;
            if (execute) {
                extra = @intFromBool(decoded.registerShift());
                if (budget - run.cycles <= extra) break;
                _ = self.executeArmDataProcessing(decoded);
            }
        }
        queue = .{ queue[1], code.read(u32, pc + 8) };
        self.instruction_address = pc + 4;
        nonsequential = extra != 0;
        next_rom_address = rom_after;
        run.cycles += 1 + extra;
        run.steps += 1;
    }
    if (run.steps != 0) {
        self.pipeline = queue;
        const internal = self.internal_cycles - internal_before;
        bus.bus_cycles += run.cycles - internal;
        bus.cpu_internal_cycles += internal;
        bus.next_rom_data_address = next_rom_address;
        bus.next_fetch_nonsequential = nonsequential;
        bus.cartridge_prefetch = .{};
        bus.dma_bus_word = null;
        bus.prefetch_word = queue[1];
        bus.bios_fetch_word = queue[1];
    }
    return run;
}

// LZ77 reads compressed bytes and backreferences, then writes bytes to WRAM
// or packs them into halfwords for VRAM. MMIO and special mappings use step.
fn biosTransfer(self: *Cpu, bus: anytype, word: u32, budget: u64, rom_after: *?u32) ?u8 {
    const halfword = word & (1 << 26) == 0;
    const transfer = decodeArmTransfer(self, word, halfword) catch return null;
    if (transfer.data_register == program_counter or (transfer.writeback and transfer.base_register == program_counter)) return null;
    const address = transfer.address;
    const reg = transfer.data_register;
    const cycles = if (halfword)
        self.accessRam(bus, .work_and_video, .halfword, address, reg, false, budget) orelse return null
    else if (!transfer.load)
        self.accessRam(bus, .work, .byte, address, reg, false, budget) orelse return null
    else if (address >= 0x0800_0000 and address < 0x0d00_0000) read: {
        const offset = address & 0x01ff_ffff;
        if (bus.matrix != null or offset >= bus.rom.len or bus.gpioRegister(address)) return null;
        // The intervening BIOS instruction fetch ends any Game Pak sequence.
        const window: u2 = @truncate(address >> 25);
        const cost = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, window) + 1;
        if (cost > budget) return null;
        self.writeGeneralRegister(reg, bus.rom[offset]);
        self.internal_cycles += 1;
        rom_after.* = (address & ~@as(u32, 1)) + 2;
        break :read cost;
    } else self.accessRam(bus, .video_byte_load, .byte, address, reg, true, budget) orelse return null;
    if (transfer.writeback and (!transfer.load or reg != transfer.base_register))
        self.writeGeneralRegister(transfer.base_register, transfer.updated_base);
    return cycles;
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
                _ = self.executeArmDataProcessing(decoded);
            }
        } else {
            if (word >= 0x4000) break;
            const op: u16 = @intCast(word);
            self.executeThumbLowAlu(op, op) catch unreachable;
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

// RAM is writable. Fetch before a data store, and keep both queued halfwords
// until they execute or a taken branch refills the pipeline.
pub fn runMappedThumb(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64) InstructionRun {
    const region = @TypeOf(code).region;
    const fetch_cycles = @TypeOf(code).fetchCycles(u16);
    var run: InstructionRun = .{};
    var pc = self.instruction_address;
    var queue = self.pipeline orelse return run;
    var latch = bus.prefetch_word;
    const internal_before = self.internal_cycles;
    while (run.steps < limit and budget - run.cycles >= fetch_cycles) {
        const fetch = pc +% 4;
        if (!code.contains(fetch)) break;
        const op: u16 = @truncate(queue[0]);
        const next = code.read(u16, fetch);
        var next_pc = pc + 2;
        var next_queue = [2]u32{ queue[1], next };
        const shift: u5 = @intCast((fetch & 2) * 8);
        var next_latch = if (region != .iwram) @as(u32, next) * 0x0001_0001 else (latch & ~(@as(u32, 0xFFFF) << shift)) | (@as(u32, next) << shift);
        var extra: u8 = 0;
        const available = budget - run.cycles - fetch_cycles;
        if (op < 0x4000 or op & 0xFFC0 == 0x4280) {
            self.executeThumbLowAlu(op, op) catch unreachable;
        } else if (op >> 12 == 7) {
            const address = self.registers[@as(u3, @truncate(op >> 3))] +% @as(u5, @truncate(op >> 6));
            const reg: u3 = @truncate(op);
            const load = op & 0x0800 != 0;
            extra = self.accessRam(bus, .work, .byte, address, reg, load, available) orelse blk: {
                // The opcode fetch has already stopped cartridge prefetch.
                const cycles = timing.saveAccessCycles(bus.waitcnt) + 1;
                if (!load or cycles > available) break;
                self.finishThumbLoad(reg, bus.stableSaveByte(address) orelse break);
                break :blk cycles;
            };
        } else if (op >= 0xD000 and op < 0xDE00 or op >> 11 == 0x1C) {
            const unconditional = op >> 11 == 0x1C;
            if (unconditional or evaluateCondition(@truncate(op >> 8), self.readFlags())) {
                next_pc = thumbBranchTarget(fetch, op, unconditional);
                if (available < 2 * fetch_cycles or !code.contains(next_pc) or !code.contains(next_pc +% 2)) break;
                next_queue = .{ code.read(u16, next_pc), code.read(u16, next_pc + 2) };
                const pair = next_queue[0] | (next_queue[1] << 16);
                next_latch = if (region != .iwram) next_queue[1] * 0x0001_0001 else if (next_pc & 2 == 0) pair else std.math.rotl(u32, pair, 16);
                extra = 2 * fetch_cycles;
            }
        } else break;
        latch = next_latch;
        queue = next_queue;
        pc = next_pc;
        run.steps += 1;
        run.cycles += fetch_cycles + extra;
    }
    if (run.steps != 0) {
        self.instruction_address = pc;
        self.pipeline = queue;
        const internal = self.internal_cycles - internal_before;
        bus.finishRamCodeRun(run.cycles - internal, internal, latch);
    }
    return run;
}

const ThumbStep = packed struct(u8) {
    // The runner charges Game Pak cycles after the handler returns.
    // ROM loads use this field for the number of Game Pak halfword transfers.
    cost: u6 = 0,
    flow: enum(u2) { next, branch, rom_load, handoff } = .next,
};

fn RomThumbDispatch(comptime BusPtr: type) type {
    return struct {
        const Handler = *const fn (*Cpu, BusPtr, u16) ThumbStep;
        const table = blk: {
            @setEvalBranchQuota(20000);
            var handlers: [1024]Handler = undefined;
            for (&handlers, 0..) |*entry, i| entry.* = handler(@as(u16, @intCast(i)) << 6);
            break :blk handlers;
        };

        fn handler(comptime prefix: u16) Handler {
            return &struct {
                fn run(cpu: *Cpu, bus: BusPtr, op: u16) ThumbStep {
                    if (prefix < 0x1800) {
                        // This dispatch entry fixes the shift type and immediate amount.
                        cpu.executeThumbLowAlu(prefix, prefix | (op & 0x3f)) catch unreachable;
                        return .{};
                    }
                    return cpu.executeRomThumb(bus, thumbOpcode(prefix), op);
                }
            }.run;
        }
    };
}

inline fn executeRomThumb(self: *Cpu, bus: anytype, comptime opcode: u16, op: u16) ThumbStep {
    // The runner checks its deadline after the complete instruction.
    const budget = std.math.maxInt(u8);
    if (opcode >= 0xD000 and opcode < 0xDF00 or opcode == 0xE000) {
        if (opcode != 0xE000 and !evaluateCondition(@truncate(opcode >> 8), self.readFlags())) return .{};
        const target = thumbBranchTarget(self.instruction_address + 4, op, opcode == 0xE000);
        return self.branchRomThumb(bus, target);
    }
    if (opcode == 0xF000) {
        self.thumbLinkPrefix(op);
        return .{};
    }
    if (opcode == 0xF800) {
        const link = (self.instruction_address +% 2) | 1;
        const branch = self.branchRomThumb(bus, self.thumbLinkTarget(op));
        if (branch.flow == .branch) self.writeGeneralRegister(link_register, link);
        return branch;
    }
    if (opcode == 0x4700) {
        const target = self.readRegister(@truncate(op >> 3));
        if (target & 1 == 0) return .{ .flow = .handoff };
        return self.branchRomThumb(bus, target & ~@as(u32, 1));
    }
    if (opcode == 0xB400 or opcode == 0xB500 or opcode == 0xBC00) {
        return self.romThumbStack(bus, op, opcode == 0xBC00);
    }
    if (opcode >= 0x4400 and opcode < 0x4700) {
        // High-register ADD and MOV may write PC. CMP only updates flags.
        if (opcode != 0x4500 and op & 0x87 == 0x87) return .{ .flow = .handoff };
        _ = self.executeThumbHighAlu(opcode, op) catch unreachable;
        return .{};
    }
    // Immediate STRB in byte-copy loops needs only a low register and an unscaled offset.
    if (opcode == 0x7000) {
        const base: u3 = @truncate(op >> 3);
        const source: u3 = @truncate(op);
        const offset: u5 = @truncate(op >> 6);
        const address = self.registers[base] +% offset;
        const cycles = self.accessRam(bus, .work, .byte, address, source, false, budget) orelse
            return .{ .flow = .handoff };
        return .{ .cost = @intCast(cycles) };
    }
    if (opcode == 0xC800) {
        const list: u8 = @truncate(op);
        if (@popCount(list) != 1) return .{ .flow = .handoff };
        const destination: u3 = @intCast(@ctz(list));
        const base: u3 = @truncate(op >> 8);
        const address = self.registers[base];
        // LDM reads the aligned word and retains the original low bits on writeback.
        const aligned = address & ~@as(u32, 3);
        const cycles = self.accessRam(bus, .work, .word, aligned, destination, true, budget);
        const result: ThumbStep = if (cycles) |cost|
            .{ .cost = @intCast(cost) }
        else
            self.loadCartridge(bus, .word, aligned, destination);
        if (result.flow != .handoff and base != destination) self.registers[base] = address +% 4;
        return result;
    }
    if (opcode >= 0xB100) return .{ .flow = .handoff };
    if (opcode == 0x4800) {
        const address = thumbLiteralAddress(self.instruction_address + 4, op);
        return self.loadCartridge(bus, .word, address, @truncate(op >> 8));
    }
    if (self.decodeThumbTransfer(opcode, op)) |transfer| {
        // Aligned IWRAM stack slots need one data beat and no load rotation.
        if (opcode >> 12 == 9 and transfer.address & 0xFF00_0003 == 0x0300_0000) {
            const cycles = self.accessRam(
                bus,
                .work,
                .word,
                transfer.address,
                transfer.register,
                opcode == 0x9800,
                budget,
            ).?;
            return .{ .cost = @intCast(cycles) };
        }
        const kind: ArmTransfer.Operation = switch (transfer.operation) {
            .str, .ldr => .word,
            .strh, .ldrh => .halfword,
            .strb, .ldrb => .byte,
            .ldrsb => .signed_byte,
            .ldrsh => .signed_halfword,
        };
        const load = switch (transfer.operation) {
            .str, .strb, .strh => false,
            else => true,
        };
        const cycles = switch (kind) {
            inline else => |width| self.accessRam(
                bus,
                .work_and_video,
                width,
                transfer.address,
                transfer.register,
                load,
                budget,
            ) orelse {
                if (width == .halfword and !load and bus.tryWriteOam(u16, transfer.address, @truncate(self.registers[transfer.register])))
                    return .{ .cost = @intCast(timing.ramAccessCycles(u16, 7)) };
                if (load) return self.loadCartridge(bus, width, transfer.address, transfer.register);
                return .{ .flow = .handoff };
            },
        };
        return .{ .cost = @intCast(cycles) };
    }
    const before = self.internal_cycles;
    self.executeThumbLowAlu(opcode, op) catch return .{ .flow = .handoff };
    return .{ .cost = @intCast(self.internal_cycles - before) };
}

inline fn branchRomThumb(self: *Cpu, bus: anytype, target: u32) ThumbStep {
    // The streamed refill needs two backed halfwords with the same wait states.
    if ((target ^ self.instruction_address) >> 25 != 0 or
        (target & 0x01FF_FFFF) + 4 > bus.rom.len or target & 0x1_FFFF == 0x1_FFFE)
        return .{ .flow = .handoff };
    self.instruction_address = target;
    return .{ .flow = .branch };
}

fn romThumbStack(self: *Cpu, bus: anytype, op: u16, comptime load: bool) ThumbStep {
    var list: u8 = @truncate(op);
    const link = op & 0x100 != 0;
    const count: u32 = @as(u32, @popCount(list)) + @intFromBool(link);
    if (count == 0) return .{ .flow = .handoff };
    const sp = self.readRegister(stack_pointer);
    const start = if (load) sp else sp -% (count * 4);
    const region: u8 = @truncate(start >> 24);
    if (region != 2 and region != 3) return .{ .flow = .handoff };
    const bytes = bus.ramWordSpan(start, count) orelse return .{ .flow = .handoff };
    var offset: usize = 0;
    while (list != 0) : (list &= list - 1) {
        const reg = @ctz(list);
        const word = bytes[offset..][0..4];
        if (load) {
            self.registers[reg] = std.mem.readInt(u32, word, .little);
        } else {
            std.mem.writeInt(u32, word, self.registers[reg], .little);
        }
        offset += 4;
    }
    if (link) std.mem.writeInt(u32, bytes[offset..][0..4], self.readRegister(link_register), .little);
    self.writeGeneralRegister(stack_pointer, if (load) sp +% (count * 4) else start);
    const data_cycles = count * timing.ramAccessCycles(u32, region);
    if (region == 3) bus.iwram_data_cycles += data_cycles;
    self.internal_cycles += @intFromBool(load);
    return .{ .cost = @intCast(data_cycles + @intFromBool(load)) };
}

inline fn loadCartridge(
    self: *Cpu,
    bus: anytype,
    comptime op: ArmTransfer.Operation,
    address: u32,
    destination: u3,
) ThumbStep {
    const T = op.Data();
    const aligned = address & ~@as(u32, @sizeOf(T) - 1);
    const offset = aligned & 0x01FF_FFFF;
    // Use the fetch window's wait states and leave EEPROM and unbacked reads to the bus.
    if ((address ^ self.instruction_address) >> 25 != 0 or
        address >= 0x0D00_0000 or offset + @sizeOf(T) > bus.rom.len) return .{ .flow = .handoff };
    if (bus.gpioRegister(aligned)) return .{ .flow = .handoff };
    const value = std.mem.readInt(T, bus.rom[offset..][0..@sizeOf(T)], .little);
    self.finishThumbLoad(destination, op.loadValue(value, address));
    bus.next_rom_data_address = (aligned & ~@as(u32, 1)) + @max(2, @sizeOf(T));
    return .{ .flow = .rom_load, .cost = if (T == u32) 2 else 1 };
}

const ThumbRun = struct { steps: usize = 0, cycles: u64 = 0, edge_cycles: u64 = 0 };

/// Stream immutable cartridge instructions while fetch timing is predictable.
/// RAM operands can change on every visit. An access that can observe devices,
/// a complex control transfer or an unsupported opcode stays queued for step.
pub fn runRomThumb(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64) ThumbRun {
    const pc = self.instruction_address;
    const offset = @TypeOf(code).offset(pc);
    const mapped = code.bytes.len;
    if (offset + 6 > mapped) return .{};
    const queued = self.pipeline orelse return .{};
    const pair = std.mem.readInt(u32, code.bytes[offset..][0..4], .little);
    if (queued[0] != @as(u16, @truncate(pair)) or queued[1] != pair >> 16) return .{};

    const base = pc & 0xFE00_0000;
    const last = base + @as(u32, @intCast(mapped)) - 6;
    const window: u2 = @intCast((pc - @TypeOf(bus.*).rom_base) >> 25);
    const sequential = timing.gamePakAccessCycles(u16, .sequential, bus.waitcnt, window);
    const first = timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, window);
    const prefetch = bus.prefetchEnabled();
    var fifo = bus.cartridge_prefetch;
    var nonsequential = bus.next_fetch_nonsequential;
    var fetch_total: u64 = 0;
    const internal_before = self.internal_cycles;
    // A sequential step or branch refill leaves the FIFO at the next opcode fetch.
    // A ROM data load takes the cartridge bus and stops that stream.
    var continues = fifo.next_address == pc + 4;
    var run: ThumbRun = .{};
    while (run.steps < limit and self.instruction_address <= last) {
        const address = self.instruction_address + 4;
        const op = std.mem.readInt(u16, code.bytes[self.instruction_address - base ..][0..2], .little);
        const executed = RomThumbDispatch(@TypeOf(bus)).table[op >> 6](self, bus, op);
        if (executed.flow == .handoff) break;
        const miss = if (nonsequential or address & 0x1_FFFF == 0) first else sequential;
        var fetch = if (!prefetch) miss else if (continues and address & 0x1_FFFF != 0)
            fifo.consume(u16, address)
        else
            fifo.fetch(u16, address, .sequential, miss, sequential);
        if (executed.flow == .branch) {
            const refill = first + sequential;
            fetch += if (prefetch) fifo.fetch(u32, self.instruction_address, .nonsequential, refill, sequential) else refill;
        } else self.instruction_address += 2;
        var other: u8 = executed.cost;
        continues = executed.flow != .rom_load;
        if (!continues) {
            // After the opcode fetch, ROM data starts a new sequence on the 16-bit bus.
            other = 1 + fifo.stop() + first + (if (executed.cost == 2) sequential else 0);
        }
        fifo.advance(other);
        nonsequential = other != 0;
        fetch_total += fetch;
        const cycles = @as(u64, fetch) + other;
        run.steps += 1;
        run.cycles += cycles;
        if (run.cycles >= deadline) {
            run.edge_cycles = cycles;
            break;
        }
    }

    if (run.steps != 0) {
        // Only the last two fetched halfwords are visible to the next instruction.
        const next_offset = self.instruction_address - base;
        const next_pair = std.mem.readInt(u32, code.bytes[next_offset..][0..4], .little);
        self.pipeline = .{ @as(u16, @truncate(next_pair)), next_pair >> 16 };
        bus.prefetch_word = (next_pair >> 16) * 0x0001_0001;
        // Only a final ROM data load leaves a cartridge data sequence open.
        if (continues) bus.next_rom_data_address = null;
        bus.dma_bus_word = null;
        bus.cartridge_prefetch = fifo;
        bus.next_fetch_nonsequential = nonsequential;
        bus.rom_fetch_cycles += fetch_total;
        const internal = self.internal_cycles - internal_before;
        bus.bus_cycles += run.cycles - internal;
        bus.cpu_internal_cycles += internal;
    }
    return run;
}

// Local to one frame run so the ROM and the watched RAM cannot be replaced.
pub const PollCache = struct {
    entries: [8]Entry = @splat(.{}),

    const Entry = struct {
        pc: u32 = 0,
        registers: [8]u32 = undefined,
        flags: u32 = undefined,
        pipeline: ?[2]u32 = undefined,
        fifo: timing.CartridgePrefetch = undefined,
        latch: u32 = undefined,
        nonsequential: bool = undefined,
        waitcnt: u16 = undefined,
        address: u32 = undefined, // Zero for a loop that does not read data.
        value: u32 = undefined,
        steps: usize = undefined,
        cycles: u64 = undefined,
        internal: u64 = undefined,
        rom: u64 = undefined,
        iwram: u64 = undefined,
    };
};

/// Run Thumb arithmetic, stable reads and short branches up to a device event.
/// The admitted instructions can change PC, the pipeline, flags and low registers.
pub fn runReadOnlyThumbUntil(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64, cache: *PollCache) struct {
    instructions: usize,
    cycles: u64,
    edge_cycles: u64,
} {
    const start_pc = self.instruction_address;
    const entry = &cache.entries[(start_pc >> 1) % cache.entries.len];
    if (entry.pc == start_pc and self.cpsr == entry.flags and bus.waitcnt == entry.waitcnt and
        bus.next_fetch_nonsequential == entry.nonsequential and bus.prefetch_word == entry.latch and
        std.meta.eql(self.pipeline, entry.pipeline) and std.meta.eql(bus.cartridge_prefetch, entry.fifo) and
        std.mem.eql(u32, self.registers[0..8], &entry.registers) and
        (entry.address == 0 or bus.iwramWord(entry.address) == entry.value))
    {
        const n = @min(limit / entry.steps, (deadline - 1) / entry.cycles);
        if (n != 0) {
            const internal = entry.internal * n;
            self.internal_cycles += internal;
            bus.cpu_internal_cycles += internal;
            bus.bus_cycles += entry.cycles * n - internal;
            bus.rom_fetch_cycles += entry.rom * n;
            bus.iwram_data_cycles += entry.iwram * n;
            bus.dma_bus_word = null;
            bus.next_rom_data_address = null;
            return .{ .instructions = entry.steps * n, .cycles = entry.cycles * n, .edge_cycles = 0 };
        }
    }
    // Track one aligned IWRAM word, or leave the watch empty for a self-branch.
    var watched: ?u32 = null;
    var registers = self.registers[0..8].*;
    var flags = self.cpsr;
    var pipeline = self.pipeline;
    var fifo = bus.cartridge_prefetch;
    var latch = bus.prefetch_word;
    var nonsequential = bus.next_fetch_nonsequential;
    const start_bus = bus.bus_cycles;
    const start_internal = self.internal_cycles;
    const start_rom = bus.rom_fetch_cycles;
    const start_iwram = bus.iwram_data_cycles;
    var count: usize = 0;
    var cycles: u64 = 0;
    var last: u64 = 0;
    var loop_steps: usize = 0;
    var loop_cycles: u64 = 0;
    var loop_bus = start_bus;
    var loop_internal = start_internal;
    var loop_rom = start_rom;
    var loop_iwram = start_iwram;
    while (count < limit and cycles < deadline) {
        const pc = self.instruction_address;
        if (pc < 0x0800_0000 or pc >= 0x0DFF_F7FC) break;
        const queued = self.pipeline orelse break;
        const op: u16 = @truncate(queued[0]);
        // Near the cartridge entry, leave branches out of ROM to the timed interpreter.
        if (pc < 0x0800_0800 and (op >> 12 == 0xD or op >> 11 == 28) and
            thumbBranchTarget(pc + 4, op, op >> 11 == 28) < 0x0800_0000) break;
        if ((queued[0] | queued[1]) < 0x4000) {
            const span = self.runRomAluSpan(bus, code, u16, limit - count, deadline - cycles - 1);
            if (span.steps != 0) {
                count += span.steps;
                cycles += span.cycles;
                continue;
            }
        }
        const before = self.internal_cycles;
        if (!self.stepReadOnlyThumb(bus, op, deadline - cycles, &watched)) break;
        const internal = self.internal_cycles - before;
        if (internal != 0) {
            bus.next_fetch_nonsequential = true;
            bus.cartridge_prefetch.advance(internal);
        }
        count += 1;
        const elapsed = (bus.bus_cycles - start_bus) + (self.internal_cycles - start_internal);
        last = elapsed - cycles;
        cycles = elapsed;

        // A read-only loop with identical operands, pipeline and fetch timing
        // repeats exactly until the first device event or instruction budget.
        if (self.instruction_address == start_pc and cycles < deadline and
            self.cpsr == flags and std.mem.eql(u32, self.registers[0..8], &registers) and
            std.meta.eql(self.pipeline, pipeline) and std.meta.eql(bus.cartridge_prefetch, fifo) and
            bus.next_fetch_nonsequential == nonsequential and bus.prefetch_word == latch)
        {
            const iteration_cycles = cycles - loop_cycles;
            const iteration_steps = count - loop_steps;
            const repeats = @min((deadline - 1 - cycles) / iteration_cycles, (limit - count) / iteration_steps);
            const self_branch = watched == null and iteration_steps == 1 and op == 0xE7FE;
            if (repeats != 0 and ((watched orelse 0) != 0 or self_branch)) {
                entry.* = .{
                    .pc = start_pc,
                    .registers = registers,
                    .flags = flags,
                    .pipeline = pipeline,
                    .fifo = fifo,
                    .latch = latch,
                    .nonsequential = nonsequential,
                    .waitcnt = bus.waitcnt,
                    .address = watched orelse 0,
                    .value = if (watched) |address| bus.iwramWord(address) else 0,
                    .steps = iteration_steps,
                    .cycles = iteration_cycles,
                    .internal = self.internal_cycles - loop_internal,
                    .rom = bus.rom_fetch_cycles - loop_rom,
                    .iwram = bus.iwram_data_cycles - loop_iwram,
                };
            }
            bus.bus_cycles += (bus.bus_cycles - loop_bus) * repeats;
            bus.rom_fetch_cycles += (bus.rom_fetch_cycles - loop_rom) * repeats;
            bus.iwram_data_cycles += (bus.iwram_data_cycles - loop_iwram) * repeats;
            self.internal_cycles += (self.internal_cycles - loop_internal) * repeats;
            count += iteration_steps * repeats;
            cycles += iteration_cycles * repeats;
        }
        if (self.instruction_address == start_pc) {
            // Entry flags and prefetch state may settle during the first iteration.
            registers = self.registers[0..8].*;
            flags = self.cpsr;
            pipeline = self.pipeline;
            fifo = bus.cartridge_prefetch;
            latch = bus.prefetch_word;
            nonsequential = bus.next_fetch_nonsequential;
            loop_steps = count;
            loop_cycles = cycles;
            loop_bus = bus.bus_cycles;
            loop_internal = self.internal_cycles;
            loop_rom = bus.rom_fetch_cycles;
            loop_iwram = bus.iwram_data_cycles;
        }
    }
    if (count != 0) {
        bus.cpu_internal_cycles += self.internal_cycles - start_internal;
        bus.dma_bus_word = null;
    }
    return .{ .instructions = count, .cycles = cycles, .edge_cycles = if (cycles >= deadline) last else 0 };
}

// RAM and display status remain stable until the deadline in this read-only run.
// A rejected instruction is left queued for the normal timed interpreter.
inline fn stepReadOnlyThumb(self: *Cpu, bus: anytype, op: u16, cycles_left: u64, watched: *?u32) bool {
    switch (op >> 11) {
        0...7, 28 => self.stepThumb(bus, op) catch unreachable,
        8 => {
            if (op >= 0x4400) return false; // High registers can redirect PC.
            self.stepThumb(bus, op) catch unreachable;
        },
        26, 27 => {
            if (op >= 0xDE00) return false; // Reserved condition or SWI.
            self.stepThumb(bus, op) catch unreachable;
        },
        13, 15, 17 => {
            const transfer = self.decodeThumbTransfer(op, op).?;
            const region = transfer.address >> 24;
            const address = transfer.address & ~@as(u32, 3);
            if (region != 3 or (watched.* != null and watched.* != address)) {
                watched.* = 0;
            } else watched.* = address;
            if (region == 2 or region == 3) {
                self.advanceThumbPipeline(bus, self.instruction_address + 4);
                self.executeThumbTransfer(bus, transfer);
            } else {
                if (transfer.operation != .ldrh and transfer.operation != .ldrb) return false;
                if (!@TypeOf(bus.*).canReadStableDisplay(transfer.address, cycles_left)) return false;
                self.advanceThumbPipeline(bus, self.instruction_address + 4);
                const value = if (transfer.operation == .ldrb)
                    bus.readStableDisplay(u8, transfer.address)
                else
                    bus.readStableDisplay(u16, transfer.address);
                self.finishThumbLoad(transfer.register, value);
            }
        },
        else => return false,
    }
    return true;
}

fn stepThumb(self: *Cpu, bus: anytype, instruction: u16) error{UnsupportedInstruction}!void {
    return ThumbDispatch(@TypeOf(bus)).table[instruction >> 6](self, bus, instruction);
}

inline fn thumbLinkPrefix(self: *Cpu, op: u16) void {
    const displacement: i11 = @bitCast(@as(u11, @truncate(op)));
    const high: u32 = @bitCast(@as(i32, displacement) * 4096);
    self.writeGeneralRegister(link_register, self.instruction_address +% 4 +% high);
}

inline fn thumbLinkTarget(self: *Cpu, op: u16) u32 {
    return (self.readRegister(link_register) +% (@as(u32, op & 0x7FF) * 2)) & ~@as(u32, 1);
}

inline fn thumbBranchTarget(pc: u32, instruction: u16, unconditional: bool) u32 {
    const displacement: i32 = if (unconditional)
        @as(i11, @bitCast(@as(u11, @truncate(instruction))))
    else
        @as(i8, @bitCast(@as(u8, @truncate(instruction))));
    return pc +% @as(u32, @bitCast(displacement * 2));
}

inline fn stepThumbDecoded(self: *Cpu, bus: anytype, comptime opcode: u16, instruction: u16) error{UnsupportedInstruction}!void {
    const pc = self.instruction_address +% 4;
    if (self.decodeThumbTransfer(opcode, instruction)) |transfer| {
        self.advanceThumbPipeline(bus, pc);
        self.executeThumbTransfer(bus, transfer);
        return;
    }
    const stack_transfer = opcode & 0xF600 == 0xB400;
    if (stack_transfer or opcode >> 12 == 0xC) {
        self.advanceThumbPipeline(bus, pc);
        self.executeThumbBlockTransfer(bus, instruction, stack_transfer);
        return;
    }
    var target: ?u32 = null;
    const software_interrupt = opcode >> 8 == 0xDF;
    // BX consumes only the source register field in the Thumb high-register format.
    const exchange = opcode >> 8 == 0x47;
    if (software_interrupt) {
        // Exception entry runs after the sequential Thumb fetch.
    } else if (exchange) {
        const source: u4 = @truncate(instruction >> 3);
        target = self.readRegister(source);
    } else if (opcode >> 10 == 0b010001) {
        target = try self.executeThumbHighAlu(opcode, instruction);
    } else if (opcode >> 12 == 0xD) {
        const condition: u4 = @truncate(opcode >> 8);
        // The pinned ARM7TDMI vectors take the reserved 0xE condition as AL.
        if (conditionPassed(condition, self.readFlags())) {
            target = thumbBranchTarget(pc, instruction, false);
        }
    } else switch (opcode >> 11) {
        0b11100 => target = thumbBranchTarget(pc, instruction, true),
        0b11110 => self.thumbLinkPrefix(instruction),
        0b11111 => {
            target = self.thumbLinkTarget(instruction);
            // Bit zero marks the return address as Thumb for BX.
            self.writeGeneralRegister(link_register, (self.instruction_address +% 2) | 1);
        },
        else => try self.executeThumbLowAlu(opcode, instruction),
    }

    // A taken branch still performs the sequential fetch before refilling.
    self.advanceThumbPipeline(bus, pc);
    if (software_interrupt) {
        self.enterSoftwareInterrupt(bus);
    } else if (target) |address| {
        if (exchange and address & 1 == 0) {
            self.cpsr &= ~thumb_bit;
            self.instruction_address = address & ~@as(u32, 3);
            self.refillArmPipeline(bus);
        } else {
            self.instruction_address = address & ~@as(u32, 1);
            self.refillThumbPipeline(bus);
        }
    }
}

fn advanceThumbPipeline(self: *Cpu, bus: anytype, fetch_address: u32) void {
    const queued = self.pipeline.?;
    self.pipeline = .{ queued[1], bus.fetch16(fetch_address, .sequential) };
    self.instruction_address +%= 2;
}

const ThumbTransfer = struct {
    operation: enum(u3) { str, strh, strb, ldrsb, ldr, ldrh, ldrb, ldrsh },
    address: u32,
    register: u3,
};

inline fn thumbLiteralAddress(pc: u32, instruction: u16) u32 {
    return (pc & ~@as(u32, 3)) +% (@as(u32, @as(u8, @truncate(instruction))) * 4);
}

inline fn decodeThumbTransfer(self: *Cpu, opcode: u16, instruction: u16) ?ThumbTransfer {
    const low_register: u3 = @truncate(instruction);
    const high_register: u3 = @truncate(instruction >> 8);
    const base_register: u3 = @truncate(instruction >> 3);
    const offset: u32 = @as(u5, @truncate(instruction >> 6));
    const load = opcode & (1 << 11) != 0;
    const offset_word = @as(u32, @as(u8, @truncate(instruction))) * 4;
    return switch (opcode >> 12) {
        4 => if (load) .{
            .operation = .ldr,
            .address = thumbLiteralAddress(self.readRegister(program_counter), instruction),
            .register = high_register,
        } else null,
        5 => .{
            .operation = @enumFromInt(@as(u3, @truncate(opcode >> 9))),
            .address = self.readRegister(base_register) +% self.readRegister(@as(u3, @truncate(instruction >> 6))),
            .register = low_register,
        },
        6, 7, 8 => blk: {
            const width: u32 = switch (opcode >> 12) {
                6 => 4,
                7 => 1,
                8 => 2,
                else => unreachable,
            };
            break :blk .{
                .operation = switch (width) {
                    4 => if (load) .ldr else .str,
                    2 => if (load) .ldrh else .strh,
                    1 => if (load) .ldrb else .strb,
                    else => unreachable,
                },
                .address = self.readRegister(base_register) +% (offset * width),
                .register = low_register,
            };
        },
        9 => .{
            .operation = if (load) .ldr else .str,
            .address = self.readRegister(stack_pointer) +% offset_word,
            .register = high_register,
        },
        else => null,
    };
}

fn executeThumbTransfer(self: *Cpu, bus: anytype, transfer: ThumbTransfer) void {
    const address = transfer.address;
    const register = transfer.register;
    const result: u32 = switch (transfer.operation) {
        // The bus receives the effective address but accesses naturally aligned data.
        .str => return bus.writeData(u32, address, self.readRegister(register)),
        .strh => return bus.writeData(u16, address, @truncate(self.readRegister(register))),
        .strb => return bus.writeData(u8, address, @truncate(self.readRegister(register))),
        .ldr => std.math.rotr(u32, bus.readData(u32, address), (address & 3) * 8),
        .ldrh => std.math.rotr(u32, bus.readData(u16, address), (address & 1) * 8),
        .ldrb => bus.readData(u8, address),
        .ldrsb => signExtendByte(bus.readData(u8, address)),
        .ldrsh => signedHalfwordValue(bus.readData(u16, address), address),
    };
    self.finishThumbLoad(register, result);
}

inline fn finishThumbLoad(self: *Cpu, register: u3, result: u32) void {
    self.internal_cycles += 1;
    self.writeGeneralRegister(register, result);
}

fn executeThumbBlockTransfer(self: *Cpu, bus: anytype, instruction: u16, stack: bool) void {
    const load = instruction & (1 << 11) != 0;
    const base_register: u4 = if (stack) stack_pointer else @as(u3, @truncate(instruction >> 8));
    const base = self.readRegister(base_register);
    var registers: u16 = instruction & 0xFF;
    if (stack and instruction & (1 << 8) != 0) {
        registers |= @as(u16, 1) << if (load) program_counter else link_register;
    }
    // ARM7TDMI transfers PC for an empty list but adjusts the base by 16 words.
    const count: u32 = if (registers == 0) 16 else @popCount(registers);
    if (registers == 0) registers = 1 << program_counter;
    const push = stack and !load;
    const writeback = if (push) base -% (count * 4) else base +% (count * 4);
    var address = if (push) writeback else base;
    const first_register: u4 = @intCast(@ctz(registers));
    var target: ?u32 = null;

    // The lowest register always uses the lowest address, including on PUSH.
    while (registers != 0) {
        const register: u4 = @intCast(@ctz(registers));
        registers &= registers - 1;
        if (load) {
            const value = bus.readData(u32, address);
            if (register == program_counter) {
                target = value;
            } else {
                self.writeGeneralRegister(register, value);
            }
        } else {
            // STMIA stores the updated base unless it is the first register transferred.
            const value = if (register == base_register and register != first_register)
                writeback
            else
                self.readRegister(register);
            bus.writeData(u32, address, value);
        }
        address +%= 4;
    }

    if (load) self.internal_cycles += 1;
    // LDMIA lets a loaded base register win over writeback.
    const base_in_list = !stack and instruction & (@as(u16, 1) << base_register) != 0;
    if (!load or !base_in_list) self.writeGeneralRegister(base_register, writeback);
    if (target) |value| {
        self.instruction_address = value & ~@as(u32, 1);
        self.refillThumbPipeline(bus);
    }
}

fn signedHalfwordValue(value: u16, address: u32) u32 {
    // An odd address selects and sign-extends the upper byte of the halfword.
    if (address & 1 != 0) return signExtendByte(@truncate(value >> 8));
    return @bitCast(@as(i32, @as(i16, @bitCast(value))));
}

fn signExtendByte(value: u8) u32 {
    return @bitCast(@as(i32, @as(i8, @bitCast(value))));
}

inline fn executeThumbHighAlu(self: *Cpu, comptime opcode: u16, instruction: u16) error{UnsupportedInstruction}!?u32 {
    const operation: u2 = @truncate(opcode >> 8);
    if (operation == 3) return error.UnsupportedInstruction;
    const source: u4 = @truncate(instruction >> 3);
    const destination: u4 = (@as(u4, @truncate(instruction >> 4)) & 8) |
        @as(u3, @truncate(instruction));
    const right = self.readRegister(source);
    if (operation == 1) {
        self.writeFlags(addWithCarry(self.readRegister(destination), ~right, true).flags);
        return null;
    }
    const result = if (operation == 0) self.readRegister(destination) +% right else right;
    // High-register ADD and MOV can redirect PC without exchanging state.
    if (destination == program_counter) return result;
    self.writeGeneralRegister(destination, result);
    return null;
}

fn refillThumbPipeline(self: *Cpu, bus: anytype) void {
    std.debug.assert(self.instruction_address & 1 == 0);
    if (@hasDecl(@TypeOf(bus.*), "fetchThumbPair")) {
        self.pipeline = bus.fetchThumbPair(self.instruction_address);
        return;
    }
    const current = bus.fetch16(self.instruction_address, .nonsequential);
    const next = bus.fetch16(self.instruction_address +% 2, .sequential);
    self.pipeline = .{ current, next };
}

inline fn executeThumbLowAlu(self: *Cpu, opcode: u16, instruction: u16) error{UnsupportedInstruction}!void {
    if (opcode >> 10 == 0b010000) {
        self.executeThumbRegisterAlu(opcode, instruction);
        return;
    }
    if (opcode >> 12 == 0b1010) {
        const destination: u3 = @truncate(instruction >> 8);
        const offset = @as(u32, @as(u8, @truncate(instruction))) * 4;
        // Thumb PC-relative address generation uses a word-aligned PC.
        const base = if (opcode & (1 << 11) != 0)
            self.readRegister(stack_pointer)
        else
            self.readRegister(program_counter) & ~@as(u32, 3);
        self.writeGeneralRegister(destination, base +% offset);
        return;
    }
    if (opcode >> 8 == 0xB0) {
        const offset = @as(u32, @as(u7, @truncate(instruction))) * 4;
        const base = self.readRegister(stack_pointer);
        const result = if (instruction & (1 << 7) != 0) base -% offset else base +% offset;
        self.writeGeneralRegister(stack_pointer, result);
        return;
    }
    switch (opcode >> 13) {
        0b000 => {
            const destination: u3 = @truncate(instruction);
            const source: u3 = @truncate(instruction >> 3);
            const kind: u2 = @truncate(opcode >> 11);
            if (kind == 3) {
                const operand: u3 = @truncate(instruction >> 6);
                const right = if (opcode & (1 << 10) != 0)
                    @as(u32, operand)
                else
                    self.readRegister(operand);
                const subtract = opcode & (1 << 9) != 0;
                const result = addWithCarry(self.readRegister(source), if (subtract) ~right else right, subtract);
                self.writeGeneralRegister(destination, result.value);
                self.writeFlags(result.flags);
            } else {
                // Both operands are low registers, which share storage in every CPU mode.
                const amount: u5 = @truncate(instruction >> 6);
                const shifted = self.shiftByEncodedAmount(self.registers[source], kind, amount);
                var flags = self.readFlags();
                flags.negative = shifted.value >> 31 != 0;
                flags.zero = shifted.value == 0;
                flags.carry = shifted.carry;
                self.registers[destination] = shifted.value;
                self.writeFlags(flags);
            }
        },
        0b001 => {
            const operation: u2 = @truncate(opcode >> 11);
            const destination: u3 = @truncate(instruction >> 8);
            const immediate: u32 = @as(u8, @truncate(instruction));
            if (operation == 0) {
                // MOV immediate updates N and Z but keeps C and V.
                var flags = self.readFlags();
                flags.negative = false;
                flags.zero = immediate == 0;
                self.writeGeneralRegister(destination, immediate);
                self.writeFlags(flags);
            } else {
                const subtract = operation != 2;
                const result = addWithCarry(self.readRegister(destination), if (subtract) ~immediate else immediate, subtract);
                // CMP uses the subtraction flags without writing a result.
                if (operation != 1) self.writeGeneralRegister(destination, result.value);
                self.writeFlags(result.flags);
            }
        },
        else => return error.UnsupportedInstruction,
    }
}

inline fn executeThumbRegisterAlu(self: *Cpu, opcode: u16, instruction: u16) void {
    const operation: u4 = @truncate(opcode >> 6);
    const source: u3 = @truncate(instruction >> 3);
    const destination: u3 = @truncate(instruction);
    const left = self.readRegister(destination);
    const right = self.readRegister(source);
    var flags = self.readFlags();
    const result: u32 = switch (operation) {
        0, 8 => left & right, // AND, TST.
        1 => left ^ right, // EOR.
        2, 3, 4, 7 => blk: {
            self.internal_cycles += 1;
            const kind: u2 = if (operation == 7) 3 else @intCast(operation - 2);
            const shifted = self.shiftedRegisterOperand(.{
                .register = destination,
                .kind = kind,
                .amount = .{ .register = source },
            });
            flags.carry = shifted.carry;
            break :blk shifted.value;
        },
        5, 6, 9, 10, 11 => blk: {
            const arithmetic = switch (operation) {
                5 => addWithCarry(left, right, flags.carry), // ADC.
                6 => addWithCarry(left, ~right, flags.carry), // SBC.
                9 => addWithCarry(0, ~right, true), // NEG.
                10 => addWithCarry(left, ~right, true), // CMP.
                11 => addWithCarry(left, right, false), // CMN.
                else => unreachable,
            };
            flags = arithmetic.flags;
            break :blk arithmetic.value;
        },
        12 => left | right, // ORR.
        13 => blk: {
            // Thumb MUL uses the original destination as the timing-sensitive multiplier.
            self.internal_cycles += timing.multiplyCycles(left, true);
            break :blk left *% right;
        },
        14 => left & ~right, // BIC.
        15 => ~right, // MVN.
    };
    switch (operation) {
        8, 10, 11 => {}, // Tests and comparisons only write flags.
        else => self.writeGeneralRegister(destination, result),
    }
    flags.negative = result >> 31 != 0;
    flags.zero = result == 0;
    self.writeFlags(flags);
}

fn executeArmBx(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;
    const source: u4 = @truncate(instruction);
    const taken = conditionPassed(condition, self.readFlags());
    const target = if (taken) self.readRegister(source) else 0;
    // The old instruction stream still supplies the sequential ARM fetch.
    _ = self.advanceArmPipeline(bus);
    if (!taken) return;

    if (target & 1 != 0) {
        self.cpsr |= thumb_bit;
        self.instruction_address = target & ~@as(u32, 1);
        self.refillThumbPipeline(bus);
    } else {
        self.instruction_address = target & ~@as(u32, 3);
        self.refillArmPipeline(bus);
    }
}

fn executeArmMultiply(self: *Cpu, instruction: u32) ?u32 {
    const condition: u4 = @truncate(instruction >> 28);
    const left_register: u4 = @truncate(instruction);
    const right_register: u4 = @truncate(instruction >> 8);
    const lower_register: u4 = @truncate(instruction >> 12);
    const upper_register: u4 = @truncate(instruction >> 16);
    const long = instruction & (1 << 23) != 0;
    const accumulate = instruction & (1 << 21) != 0;
    var flags = self.readFlags();
    if (!conditionPassed(condition, flags)) return null;
    const left = self.readRegister(left_register);
    const right = self.readRegister(right_register);
    const signed = !long or instruction & (1 << 22) != 0;
    const iterations = timing.multiplyCycles(right, signed);
    self.internal_cycles += iterations;
    self.internal_cycles += @intFromBool(accumulate);
    var redirect: ?u32 = null;
    const destination_value: u32 = if (long) result_word: {
        self.internal_cycles += 1;
        var result: u64 = if (signed)
            @bitCast(@as(i64, @as(i32, @bitCast(left))) * @as(i64, @as(i32, @bitCast(right))))
        else
            @as(u64, left) * right;
        const accumulator = if (accumulate)
            (@as(u64, self.readRegister(upper_register)) << 32) | self.readRegister(lower_register)
        else
            0;
        result +%= accumulator;
        if (instruction & (1 << 20) != 0) {
            flags.carry = longMultiplyCarry(left, right, accumulator, signed, iterations);
        }
        // Low writes first, so the high word wins when both destinations alias.
        const low: u32 = @truncate(result);
        if (lower_register == program_counter) {
            redirect = low;
        } else {
            self.writeGeneralRegister(lower_register, low);
        }
        flags.negative = result >> 63 != 0;
        flags.zero = result == 0;
        break :result_word @truncate(result >> 32);
    } else result_word: {
        var result = left *% right;
        if (accumulate) result +%= self.readRegister(lower_register);
        flags.negative = result >> 31 != 0;
        flags.zero = result == 0;
        break :result_word result;
    };
    if (upper_register == program_counter) {
        redirect = destination_value;
    } else {
        self.writeGeneralRegister(upper_register, destination_value);
    }
    if (instruction & (1 << 20) != 0) self.writeFlags(flags);
    return redirect;
}

// ARM7TDMI exposes a bit of the carry-save adder through the barrel shifter.
// Hardware model: https://bmchtech.github.io/post/multiply/
fn longMultiplyCarry(rm: u32, rs: u32, accumulator: u64, signed: bool, iterations: u8) bool {
    const multiplicand: u34 = if (signed) @bitCast(@as(i34, @as(i32, @bitCast(rm)))) else rm;
    var digits: u34 = if (signed) @bitCast(@as(i34, @as(i32, @bitCast(rs)))) else rs;
    var sum: u33 = @truncate(accumulator >> 1);
    var carry: u33 = if (rs & 1 != 0) @truncate(~multiplicand >> 1) else 0;
    var high_accumulator = accumulator >> 34;

    // Four overlapping radix-4 Booth digits consume one multiplier byte.
    for (0..@as(usize, iterations) * 4) |_| {
        const addend: u34 = switch (@as(u3, @truncate(digits))) {
            0, 7 => 0,
            1, 2 => multiplicand,
            3 => multiplicand << 1,
            4 => ~(multiplicand << 1),
            5, 6 => ~multiplicand,
        };
        const operand: u33 = @truncate(addend);
        const majority = (sum & carry) | ((sum ^ carry) & operand);
        // Feed the next accumulator and sign-extension bits into the top of
        // the array as the two finished low bits leave each stage.
        const extension = (high_accumulator & 1) + (~carry >> 32) + (~addend >> 33);
        sum = ((sum ^ carry ^ operand) >> 2) | @as(u33, @truncate(extension << 31));
        carry = (majority >> 1) | (@as(u33, @truncate(~high_accumulator >> 1)) << 32);
        high_accumulator >>= 2;
        digits >>= 2;
    }

    // Early termination aligns to the low word, a full multiply to the high word.
    const bit: u5 = @intCast(if (iterations == 4) 30 else 30 - iterations * 8);
    return (carry >> bit) & 1 != 0;
}

test "SMLALS includes the original high accumulator in the carry flag" {
    var cpu: Cpu = .{};
    cpu.registers[0] = 0x8000_0000;
    cpu.registers[1] = 0x1234_5678;
    for ([_]u32{ 0x4000_0000, 0 }, [_]bool{ true, false }) |high, expected_carry| {
        cpu.registers[2] = 0;
        cpu.registers[3] = high;
        try std.testing.expectEqual(@as(?u32, null), cpu.executeArmMultiply(0xE0F3_2190)); // SMLALS r2, r3, r0, r1
        try std.testing.expectEqual(expected_carry, cpu.readFlags().carry);
        try std.testing.expectEqual(high -% 0x091A_2B3C, cpu.registers[3]);
        try std.testing.expectEqual(@as(u32, 0), cpu.registers[2]);
    }
}

test "ARM multiply reads aliased source registers before writeback" {
    // MLA uses the output register as an input when the memory ROM computes a pixel offset.
    var cpu: Cpu = .{};
    cpu.registers[0] = 56;
    cpu.registers[1] = 76;
    cpu.registers[4] = 240;
    try std.testing.expectEqual(@as(?u32, null), cpu.executeArmMultiply(0xE024_0194)); // MLA r4, r4, r1, r0
    try std.testing.expectEqual(@as(u32, 18_296), cpu.registers[4]);
    try std.testing.expectEqual(@as(u64, 2), cpu.internal_cycles);

    // Both words of the long accumulator and the aliased multiplicand use their old values.
    cpu.registers[0] = 0xFFFF_FFFF;
    cpu.registers[1] = 7;
    cpu.registers[2] = 2;
    try std.testing.expectEqual(@as(?u32, null), cpu.executeArmMultiply(0xE0A1_0290)); // UMLAL r0, r1, r0, r2
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), cpu.registers[0]);
    try std.testing.expectEqual(@as(u32, 9), cpu.registers[1]);

    cpu.registers[0] = 0xFFFF_FFFF;
    cpu.registers[1] = 7;
    try std.testing.expectEqual(@as(?u32, null), cpu.executeArmMultiply(0xE0A1_0291)); // UMLAL r0, r1, r1, r2
    try std.testing.expectEqual(@as(u32, 13), cpu.registers[0]);
    try std.testing.expectEqual(@as(u32, 8), cpu.registers[1]);
}

fn executeArmBranch(self: *Cpu, bus: anytype, instruction: u32, condition: u4) void {
    const address = self.instruction_address;
    // The sequential fetch happens even if a taken branch discards it.
    _ = self.advanceArmPipeline(bus);
    if (!conditionPassed(condition, self.readFlags())) return;

    if (instruction & (1 << 24) != 0) {
        self.writeGeneralRegister(link_register, address +% 4);
    }
    self.instruction_address = armBranchTarget(address, instruction);
    self.refillArmPipeline(bus);
}

fn armBranchTarget(address: u32, instruction: u32) u32 {
    const words: i24 = @bitCast(@as(u24, @truncate(instruction)));
    const offset: u32 = @bitCast(@as(i32, words) * 4);
    return address +% 8 +% offset;
}

fn executeArmSwi(self: *Cpu, bus: anytype, condition: u4) void {
    // Advance first so the current address becomes the return address.
    _ = self.advanceArmPipeline(bus);
    if (!conditionPassed(condition, self.readFlags())) return;

    self.enterSoftwareInterrupt(bus);
}

fn enterSoftwareInterrupt(self: *Cpu, bus: anytype) void {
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

fn enterException(self: *Cpu, bus: anytype, target_mode: Mode, vector: u32, return_link: u32) void {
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

fn executeArmMrs(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    const destination: u4 = @truncate(instruction >> 12);
    if (condition == 0xF) return error.UnsupportedInstruction;
    _ = self.advanceArmPipeline(bus);
    if (!conditionPassed(condition, self.readFlags())) return;

    const value = if (instruction & (1 << 22) != 0) self.readSpsr() else self.cpsr;
    if (destination == program_counter) {
        // MRS writes R15 before its final increment, retaining the prefetched words.
        self.instruction_address = (value & ~@as(u32, 3)) -% 4;
    } else self.writeGeneralRegister(destination, value);
}

fn executeArmMsr(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;

    const value = if (instruction & (1 << 25) != 0) blk: {
        const immediate: u8 = @truncate(instruction);
        const rotation: u4 = @truncate(instruction >> 8);
        break :blk std.math.rotr(u32, immediate, @as(u5, rotation) * 2);
    } else self.readRegister(@truncate(instruction));
    _ = self.advanceArmPipeline(bus);
    if (!conditionPassed(condition, self.readFlags())) return;
    const fields: u4 = @truncate(instruction >> 16);
    var mask: u32 = 0;
    for (0..4) |field| {
        if (fields & (@as(u4, 1) << @as(u2, @intCast(field))) != 0) {
            mask |= @as(u32, 0xFF) << @as(u5, @intCast(field * 8));
        }
    }
    if (instruction & (1 << 22) != 0) {
        const index = self.savedStatusIndex() orelse return;
        self.spsr[index] = (self.spsr[index] & ~mask) | (value & mask);
        return;
    }
    // User mode can write only the selected flags byte, not the control bytes.
    if (self.mode() == .user) mask &= 0xFF00_0000;
    // ARM7TDMI holds the high bit of the five-bit mode field set.
    self.cpsr = (self.cpsr & ~mask) | ((value | 0x10) & mask);
    // Keep the visible R15 and the two fetched ARM words if MSR sets T.
    if (self.cpsr & thumb_bit != 0) self.instruction_address +%= 4;
}

fn readSpsr(self: *Cpu) u32 {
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

fn savedStatusIndex(self: *Cpu) ?usize {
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

// ARM data-processing fields occupy the same bits for both operand forms.
const ArmDataProcessing = packed struct(u32) {
    operand: u12,
    destination: u4,
    source: u4,
    set_flags: bool,
    operation: enum(u4) { and_, eor, sub, rsb, add, adc, sbc, rsc, tst, teq, cmp, cmn, orr, mov, bic, mvn },
    immediate: bool,
    family: u2,
    condition: u4,

    const RegisterShift = struct { register: u4, kind: u2, amount: union(enum) { immediate: u5, register: u4 } };

    fn registerShift(self: ArmDataProcessing) bool {
        return !self.immediate and self.operand & 0x10 != 0;
    }
};

inline fn armImmediateValue(operand: u12) u32 {
    const rotation: u5 = @as(u5, @intCast(operand >> 8)) * 2;
    return std.math.rotr(u32, @as(u8, @truncate(operand)), rotation);
}

inline fn decodeArmDataProcessing(instruction: u32) error{UnsupportedInstruction}!?ArmDataProcessing {
    const decoded: ArmDataProcessing = @bitCast(instruction);
    if (decoded.family != 0) return null;
    // Test opcodes with S clear share space with status transfers and BX.
    switch (decoded.operation) {
        .tst, .teq, .cmp, .cmn => if (!decoded.set_flags) return null,
        else => {},
    }
    if (decoded.registerShift() and decoded.operand & 0x80 != 0) return null; // Multiply or extra transfer.
    if (decoded.condition == 0xF) return error.UnsupportedInstruction;
    if ((decoded.operation == .mov or decoded.operation == .mvn) and decoded.source != 0)
        return error.UnsupportedInstruction;
    return decoded;
}

// Return a redirect instead of writing PC so step can preserve fetch ordering.
inline fn executeArmDataProcessing(self: *Cpu, decoded: ArmDataProcessing) ?u32 {
    return self.executeArmAlu(decoded, .current);
}

const ArmAluBank = enum { current, unbanked, irq };

inline fn executeArmAlu(self: *Cpu, decoded: ArmDataProcessing, comptime bank: ArmAluBank) ?u32 {
    const old_flags = self.readFlags();
    const register_shift = decoded.registerShift();
    const operand: ShifterResult = if (decoded.immediate) blk: {
        const value = armImmediateValue(decoded.operand);
        break :blk .{ .value = value, .carry = if (decoded.operand >> 8 == 0) old_flags.carry else value >> 31 != 0 };
    } else if (decoded.operand >> 4 == 0) .{
        // LSL #0 is the encoding for a plain register operand.
        .value = self.aluRegister(bank, @truncate(decoded.operand), false),
        .carry = old_flags.carry,
    } else self.shiftedOperand(bank, .{
        .register = @truncate(decoded.operand),
        .kind = @truncate(decoded.operand >> 5),
        .amount = if (register_shift)
            .{ .register = @truncate(decoded.operand >> 8) }
        else
            .{ .immediate = @truncate(decoded.operand >> 7) },
    });
    const value = operand.value;
    if (register_shift) self.internal_cycles += 1;
    const source = decoded.source;
    const destination = decoded.destination;
    var redirect: ?u32 = null;
    switch (decoded.operation) {
        .mov, .mvn, .and_, .eor, .orr, .bic, .tst, .teq => {
            const result = switch (decoded.operation) {
                .mov => value,
                .mvn => ~value,
                .and_, .tst => self.aluRegister(bank, source, register_shift) & value,
                .eor, .teq => self.aluRegister(bank, source, register_shift) ^ value,
                .orr => self.aluRegister(bank, source, register_shift) | value,
                .bic => self.aluRegister(bank, source, register_shift) & ~value,
                else => unreachable,
            };
            switch (decoded.operation) {
                .tst, .teq => {},
                else => {
                    if (destination == program_counter) {
                        redirect = result;
                    } else self.writeAluRegister(bank, destination, result);
                },
            }
            if (decoded.set_flags) self.writeFlags(.{
                .negative = result >> 31 != 0,
                .zero = result == 0,
                .carry = operand.carry,
                .overflow = old_flags.overflow,
            });
        },
        .add, .adc, .sub, .sbc, .rsb, .rsc, .cmp, .cmn => {
            const left = self.aluRegister(bank, source, register_shift);
            const result = switch (decoded.operation) {
                .add, .cmn => addWithCarry(left, value, false),
                .adc => addWithCarry(left, value, old_flags.carry),
                .sub, .cmp => addWithCarry(left, ~value, true),
                .sbc => addWithCarry(left, ~value, old_flags.carry),
                .rsb => addWithCarry(value, ~left, true),
                .rsc => addWithCarry(value, ~left, old_flags.carry),
                else => unreachable,
            };
            switch (decoded.operation) {
                .cmp, .cmn => {},
                else => {
                    if (destination == program_counter) {
                        redirect = result.value;
                    } else self.writeAluRegister(bank, destination, result.value);
                },
            }
            if (decoded.set_flags) self.writeFlags(result.flags);
        },
    }
    return redirect;
}

fn addWithCarry(left: u32, right: u32, carry_in: bool) struct { value: u32, flags: Flags } {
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

const ShifterResult = struct { value: u32, carry: bool };

fn shiftedRegisterOperand(self: *Cpu, shift: ArmDataProcessing.RegisterShift) ShifterResult {
    return self.shiftedOperand(.current, shift);
}

inline fn shiftedOperand(self: *Cpu, comptime bank: ArmAluBank, shift: ArmDataProcessing.RegisterShift) ShifterResult {
    const register_shift = switch (shift.amount) {
        .immediate => false,
        .register => true,
    };
    const value = self.aluRegister(bank, shift.register, register_shift);
    const kind = shift.kind;
    const amount = switch (shift.amount) {
        .immediate => |count| count,
        .register => |register| blk: {
            const count: u8 = @truncate(self.aluRegister(bank, register, false));
            // Register shifts by zero preserve carry; they never encode RRX or #32.
            if (count == 0) return .{ .value = value, .carry = self.readFlags().carry };
            if (count < 32) break :blk @as(u5, @intCast(count));
            const sign = value >> 31 != 0;
            return switch (kind) {
                0 => .{ .value = 0, .carry = count == 32 and value & 1 != 0 },
                1 => .{ .value = 0, .carry = count == 32 and sign },
                2 => .{ .value = if (sign) 0xFFFF_FFFF else 0, .carry = sign },
                3 => rotate: {
                    const result = std.math.rotr(u32, value, @as(u5, @truncate(count)));
                    break :rotate .{ .value = result, .carry = result >> 31 != 0 };
                },
            };
        },
    };
    return self.shiftByEncodedAmount(value, kind, amount);
}

inline fn shiftByEncodedAmount(self: *const Cpu, value: u32, kind: u2, amount: u5) ShifterResult {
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

inline fn advanceArmPipeline(self: *Cpu, bus: anytype) u32 {
    std.debug.assert(self.cpsr & thumb_bit == 0);
    const address = self.instruction_address;
    const queued = self.pipeline.?;
    const fetched = bus.fetch32(address +% 8, .sequential);
    self.pipeline.? = .{ queued[1], fetched };
    self.instruction_address = address +% 4;
    return queued[0];
}

fn readFlags(self: *const Cpu) Flags {
    const bits: u4 = @truncate(self.cpsr >> flags_shift);
    return @bitCast(bits);
}

fn writeFlags(self: *Cpu, flags: Flags) void {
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

inline fn conditionPassed(condition: u4, flags: Flags) bool {
    const nzcv: u4 = @bitCast(flags);
    return (condition_masks[condition] >> nzcv) & 1 != 0;
}

fn evaluateCondition(condition: u4, flags: Flags) bool {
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

// Return the physical bank currently visible at the top of the register file.
fn activeBank(self: *Cpu) ?[]u32 {
    return switch (self.mode()) {
        .user, .system => self.registers[15..15],
        .fiq => &self.banked.fiq,
        .supervisor => &self.banked.supervisor,
        .abort => &self.banked.abort,
        .irq => &self.banked.irq,
        .undefined_instruction => &self.banked.undefined_instruction,
        else => null,
    };
}

inline fn writeAluRegister(self: *Cpu, comptime bank: ArmAluBank, index: u4, value: u32) void {
    switch (bank) {
        .current => self.writeGeneralRegister(index, value),
        .unbanked => self.registers[index] = value,
        .irq => if (index >= 13) {
            self.banked.irq[index - 13] = value;
        } else {
            self.registers[index] = value;
        },
    }
}

inline fn aluRegister(self: *Cpu, comptime bank: ArmAluBank, index: u4, register_shift: bool) u32 {
    if (bank != .current) {
        if (bank == .irq and (index == 13 or index == 14)) return self.banked.irq[index - 13];
        if (index != program_counter) return self.registers[index];
        return self.instruction_address +% @as(u32, if (register_shift) 12 else 8);
    }
    // Register-controlled shifts read ALU operands one pipeline cycle later.
    if (index == program_counter and register_shift) return self.instruction_address +% 12;
    return self.readRegister(index);
}

pub inline fn readRegister(self: *Cpu, index: u4) u32 {
    if (index == program_counter) {
        const offset: u32 = if (self.cpsr & thumb_bit != 0) 4 else 8;
        return self.instruction_address +% offset;
    }
    if (index >= 8 and self.mode() != .system) {
        const bank = self.activeBank() orelse return 0;
        const first = 15 - bank.len;
        if (index >= first) return bank[index - first];
    }
    return self.registers[index];
}

inline fn writeGeneralRegister(self: *Cpu, index: u4, value: u32) void {
    // PC writes must go through the control-flow path.
    std.debug.assert(index < program_counter);
    if (index >= 8 and self.mode() != .system) {
        const bank = self.activeBank() orelse return;
        const first = 15 - bank.len;
        if (index >= first) {
            bank[index - first] = value;
            return;
        }
    }
    self.registers[index] = value;
}

fn mode(self: *Cpu) Mode {
    const mode_bits: u5 = @truncate(self.cpsr);
    return @enumFromInt(mode_bits);
}

test "ARM ALU PC operand depends on the shift encoding" {
    var cpu: Cpu = .{ .instruction_address = 0x0800_0000 };
    // MOV r0, pc; MOV r0, pc, LSL r1 (r1 contains zero).
    _ = cpu.executeArmDataProcessing((try decodeArmDataProcessing(0xE1A0_000F)).?);
    try std.testing.expectEqual(@as(u32, 0x0800_0008), cpu.registers[0]);
    _ = cpu.executeArmDataProcessing((try decodeArmDataProcessing(0xE1A0_011F)).?);
    try std.testing.expectEqual(@as(u32, 0x0800_000C), cpu.registers[0]);
    // MOV r0, pc, LSL pc reads the count at PC + 8 and the value at PC + 12.
    const before = cpu.internal_cycles;
    _ = cpu.executeArmDataProcessing((try decodeArmDataProcessing(0xE1A0_0F1F)).?);
    try std.testing.expectEqual(@as(u32, 0xC00), cpu.registers[0]);
    try std.testing.expectEqual(before + 1, cpu.internal_cycles);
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

test "ARM pipeline refill and advance fetch words in address order" {
    const TestBus = struct {
        addresses: [3]u32 = @splat(0),
        fetch_count: usize = 0,

        fn fetch32(self: *@This(), address: u32, _: FetchAccess) u32 {
            self.addresses[self.fetch_count] = address;
            self.fetch_count += 1;
            return address + 0x100;
        }
    };
    var bus: TestBus = .{};
    var cpu: Cpu = .{ .instruction_address = 0x0800_0000 };

    cpu.refillArmPipeline(&bus);
    try std.testing.expectEqual([2]u32{ 0x0800_0100, 0x0800_0104 }, cpu.pipeline.?);
    try std.testing.expectEqual(@as(usize, 2), bus.fetch_count);
    try std.testing.expectEqual(@as(u32, 0x0800_0100), cpu.advanceArmPipeline(&bus));
    try std.testing.expectEqual([2]u32{ 0x0800_0104, 0x0800_0108 }, cpu.pipeline.?);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), cpu.instruction_address);
    try std.testing.expectEqual([3]u32{ 0x0800_0000, 0x0800_0004, 0x0800_0008 }, bus.addresses);
}

test "ARM step executes the queued MOV and fetches the next word" {
    const TestBus = struct {
        fetched_address: ?u32 = null,

        pub fn readData(_: *@This(), comptime T: type, _: u32) T {
            unreachable;
        }

        pub fn writeData(_: *@This(), comptime T: type, _: u32, _: T) void {
            unreachable;
        }

        pub fn fetch16(_: *@This(), _: u32, _: FetchAccess) u16 {
            unreachable;
        }

        pub fn fetch32(self: *@This(), address: u32, _: FetchAccess) u32 {
            self.fetched_address = address;
            return 0xE3A0_2000;
        }
    };
    var bus: TestBus = .{};
    var cpu: Cpu = .{
        .instruction_address = 0x0800_0000,
        .pipeline = .{ 0xE3A0_04FF, 0xE3A0_1000 },
    };

    try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0xFF00_0000), cpu.registers[0]);
    try std.testing.expectEqual(@as(u32, 0xD3), cpu.cpsr);
    try std.testing.expectEqual(@as(?u32, 0x0800_0008), bus.fetched_address);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), cpu.instruction_address);
    try std.testing.expectEqual([2]u32{ 0xE3A0_1000, 0xE3A0_2000 }, cpu.pipeline.?);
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
