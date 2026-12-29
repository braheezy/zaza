//! ARM instruction decoding, execution and cycle-budgeted dispatch.

const Cpu = @import("cpu.zig");
const std = @import("std");
const timing = @import("timing.zig");
const FetchAccess = Cpu.FetchAccess;
const link_register = Cpu.link_register;
const program_counter = Cpu.program_counter;
const thumb_bit = Cpu.thumb_bit;
const blockTransferRange = Cpu.blockTransferRange;
const InstructionRun = Cpu.InstructionRun;
const signExtendByte = Cpu.signExtendByte;
const addWithCarry = Cpu.addWithCarry;
const ShifterResult = Cpu.ShifterResult;
const conditionPassed = Cpu.conditionPassed;

const longMultiplyCarry = @import("multiply_carry.zig").longMultiplyCarry;
pub fn stepArm(self: *Cpu, bus: anytype) error{PipelineNotReady}!void {
    const queued = self.pipeline orelse return error.PipelineNotReady;
    const instruction = queued[0];
    const key: u8 = @truncate(instruction >> 20);
    stepArmDecoded(self, bus, key, instruction);
}

/// Retire a rejected encoding with ARM7TDMI condition and exception semantics.
pub inline fn stepArmDecoded(self: *Cpu, bus: anytype, key: u8, instruction: u32) void {
    ArmDispatch(@TypeOf(bus)).table[key](self, bus, instruction) catch {
        _ = advanceArmPipeline(self, bus);
        if (conditionPassed(@truncate(instruction >> 28), self.readFlags()))
            self.enterException(bus, .undefined_instruction, 0x04, self.instruction_address);
    };
}

// Bits 27..20 encode the ALU operation and operand form. Other families
// share a handler and use the full instruction for their addressing fields.
pub fn ArmDispatch(comptime BusPtr: type) type {
    return struct {
        const Handler = *const fn (*Cpu, BusPtr, u32) error{UnsupportedInstruction}!void;
        pub const table = blk: {
            @setEvalBranchQuota(5000);
            var handlers: [256]Handler = undefined;
            for (&handlers, 0..) |*entry, key| {
                entry.* = switch (key) {
                    0x00...0x3f => if (BusPtr == *@import("irq_memory.zig").Recorder) data else switch (key) {
                        // IRQ entry and acknowledgement use AND, ORR, MOV and BIC,
                        // ADD immediate for the link address and SUBS to return.
                        0x00, 0x18, 0x1a, 0x1c, 0x25, 0x28, 0x38, 0x3a, 0x3c => dataHandler(@intCast(key)),
                        else => data,
                    },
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
                            _ = advanceArmPipeline(cpu, bus);
                            return;
                        }
                    }
                    // Supply the known opcode bits so the compiler specializes the ALU operation.
                    const word = (instruction & 0xf00f_ffff) | (@as(u32, key) << 20);
                    return @call(.always_inline, data, .{ cpu, bus, word });
                }
            }.run;
        }

        fn data(cpu: *Cpu, bus: BusPtr, word: u32) error{UnsupportedInstruction}!void {
            if (try decodeArmDataProcessing(word)) |decoded| {
                stepArmDataProcessing(cpu, bus, decoded);
            } else try stepArmMisc(cpu, bus, word);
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
            return executeArmTransfer(cpu, bus, instruction, .single);
        }

        fn blockTransfer(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            return executeArmBlockTransfer(cpu, bus, instruction);
        }

        fn branch(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            const condition: u4 = @truncate(instruction >> 28);
            if (condition == 0xF) return error.UnsupportedInstruction;
            executeArmBranch(cpu, bus, instruction, condition);
        }

        fn swi(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            const condition: u4 = @truncate(instruction >> 28);
            if (condition == 0xF) return error.UnsupportedInstruction;
            executeArmSwi(cpu, bus, condition);
        }

        fn coprocessor(cpu: *Cpu, bus: BusPtr, instruction: u32) error{UnsupportedInstruction}!void {
            const condition: u4 = @truncate(instruction >> 28);
            if (condition == 0xF) return error.UnsupportedInstruction;
            _ = advanceArmPipeline(cpu, bus);
            if (conditionPassed(condition, cpu.readFlags()))
                cpu.enterException(bus, .undefined_instruction, 0x04, cpu.instruction_address);
        }
    };
}

// These encodings overlap data processing and require additional opcode bits.
inline fn stepArmMisc(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    if (instruction & 0x0FFF_FFF0 == 0x012F_FF10) {
        try executeArmBx(self, bus, instruction);
        return;
    }
    if (instruction & 0x0FBF_0FFF == 0x010F_0000) {
        try executeArmMrs(self, bus, instruction);
        return;
    }
    if (instruction & 0x0FB0_FFF0 == 0x0120_F000 or
        instruction & 0x0FB0_F000 == 0x0320_F000)
    {
        try executeArmMsr(self, bus, instruction);
        return;
    }
    if (instruction & 0x0FB0_0FF0 == 0x0100_0090) {
        try executeArmSwap(self, bus, instruction);
        return;
    }
    // Multiply encodings overlap the data-processing space.
    if (isArmMultiply(instruction)) {
        if (instruction >> 28 == 15) return error.UnsupportedInstruction;
        // The multiplier samples operands after the sequential fetch (R15 = PC + 12).
        _ = advanceArmPipeline(self, bus);
        if (executeArmMultiply(self, instruction)) |target| {
            self.instruction_address = target & ~@as(u32, 3);
            self.refillArmPipeline(bus);
        }
        return;
    }
    if (isArmExtraTransfer(instruction))
        return executeArmTransfer(self, bus, instruction, .extra);
    return error.UnsupportedInstruction;
}

inline fn stepArmDataProcessing(self: *Cpu, bus: anytype, decoded: ArmDataProcessing) void {
    if (decoded.condition != 0xE and !conditionPassed(decoded.condition, self.readFlags())) {
        _ = advanceArmPipeline(self, bus);
        return;
    }
    const redirect = executeArmDataProcessing(self, decoded);
    _ = advanceArmPipeline(self, bus);
    if (decoded.destination == program_counter) finishArmAluPc(self, bus, decoded.set_flags, redirect);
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
        _ = advanceArmPipeline(self, bus);
        return;
    }

    const base: u4 = @truncate(instruction >> 16);
    const destination: u4 = @truncate(instruction >> 12);
    const source: u4 = @truncate(instruction);
    // Both address and store data see PC + 12 after the sequential fetch.
    _ = advanceArmPipeline(self, bus);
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

fn executeArmBlockTransfer(
    self: *Cpu,
    bus: anytype,
    instruction: u32,
) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;
    if (!conditionPassed(condition, self.readFlags())) {
        _ = advanceArmPipeline(self, bus);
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
    _ = advanceArmPipeline(self, bus);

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

    // The active bank supplies SP and LR for ordinary ARM stack saves and restores.
    if (@hasDecl(@TypeOf(bus.*), "iwramRegisterBytes") and base_register == 13 and
        !special and !base_in_list and registers & (1 << program_counter) == 0 and count >= 2)
    {
        if (bus.iwramRegisterBytes(address, count)) |bytes| {
            var offset: usize = 0;
            while (registers != 0) : (offset += 4) {
                const reg: u4 = @intCast(@ctz(registers));
                registers &= registers - 1;
                const word = bytes[offset..][0..4];
                if (load) {
                    self.writeGeneralRegister(reg, std.mem.readInt(u32, word, .little));
                } else {
                    std.mem.writeInt(u32, word, self.readRegister(reg), .little);
                }
            }
            bus.noteIwramAccess(u32, address + count * 4 - 4, std.mem.readInt(u32, bytes[offset - 4 ..][0..4], .little));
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
        _ = advanceArmPipeline(self, bus);
        return;
    }

    const modifier = if (form == .immediate) .always_inline else .auto;
    const transfer = try @call(modifier, decodeArmTransfer, .{ self, instruction, form == .extra });
    _ = advanceArmPipeline(self, bus);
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
    operation: Cpu.TransferOperation,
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

    const operation: Cpu.TransferOperation = if (extra) switch (@as(u2, @truncate(instruction >> 5))) {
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
        const value = self.readRegister(offset_register);
        break :blk self.shiftByEncodedAmount(value, @truncate(instruction >> 5), @truncate(instruction >> 7)).value;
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

/// Check that the load address and compare operands are stable across a work RAM poll.
pub fn isStableRamPoll(cpu: *Cpu, load: u32, compare: u32) bool {
    const dest: u4 = @truncate(load >> 12);
    const test_op = (decodeArmDataProcessing(compare) catch return false) orelse return false;
    if (test_op.condition != 14 or test_op.destination != 0) return false;
    switch (test_op.operation) {
        .tst, .teq, .cmp, .cmn => {},
        else => return false,
    }
    if (!test_op.immediate and !test_op.registerShift() and test_op.operand & 0xff0 == 0x060)
        return false; // RRX reads the carry that the preceding iteration may have changed.
    if (test_op.source != dest and (test_op.immediate or @as(u4, @truncate(test_op.operand)) != dest))
        return false;

    // Pre-indexing without writeback keeps the effective address stable.
    const extra = isArmExtraTransfer(load) and load & 0xff30_0000 == 0xe110_0000;
    if (!extra and load & 0xfd30_0000 != 0xe510_0000) return false;
    const base: u4 = @truncate(load >> 16);
    if (base == dest or base == program_counter or dest == program_counter) return false;
    const indexed = if (extra) load & (1 << 22) == 0 else load & (1 << 25) != 0;
    if (indexed) {
        const index: u4 = @truncate(load);
        if (index == dest or index == program_counter) return false;
        // RRX uses carry, which the comparison can change on the next iteration.
        if (!extra and load & 0xff0 == 0x060) return false;
    }
    const transfer = decodeArmTransfer(cpu, load, extra) catch return false;
    return transfer.address >> 24 == 2 or transfer.address >> 24 == 3;
}

test "ARM poll replay rejects load addresses that can change on the next iteration" {
    var cpu: Cpu = .{};
    cpu.registers[1] = 0x0200_0000;
    const cmp = 0xe152_0000; // CMP r2, r0
    try std.testing.expect(!isStableRamPoll(&cpu, 0xe791_0000, cmp)); // LDR r0,[r1,r0]
    try std.testing.expect(!isStableRamPoll(&cpu, 0xe791_0063, cmp)); // LDR r0,[r1,r3,RRX]
    try std.testing.expect(!isStableRamPoll(&cpu, 0xe7b1_0003, cmp)); // LDR r0,[r1,r3]!
    try std.testing.expect(!isStableRamPoll(&cpu, 0xe591_0000, 0xe152_0060)); // CMP r2,r0,RRX
    try std.testing.expect(!isStableRamPoll(&cpu, 0xe591_0000, 0xe290_0001)); // ADDS r0,r0,#1
    try std.testing.expect(!isStableRamPoll(&cpu, 0xe591_0000, 0x1310_0001)); // TSTNE r0,#1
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
        if (transfer.writeback) writeTransferBase(self, bus, transfer.base_register, transfer.updated_base);
        return;
    }

    const value = switch (transfer.operation) {
        inline else => |op| op.loadValue(bus.readData(op.Data(), transfer.address), transfer.address),
    };
    // The load completes with an internal cycle before the result is available.
    self.internal_cycles += 1;
    if (transfer.writeback and transfer.base_register != transfer.data_register) {
        writeTransferBase(self, bus, transfer.base_register, transfer.updated_base);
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

// Each opcode shares the scalar ALU rules with its operation and flag behavior fixed.
const ArmAlu = struct {
    handlers: *const [512]Handler,

    /// The register bank stays fixed until an instruction leaves the batch.
    fn init(cpu: *Cpu, unbanked: bool) ArmAlu {
        const handlers = if (unbanked)
            table(.unbanked)
        else if (cpu.mode() == .irq)
            table(.irq)
        else
            &fallback;
        return .{ .handlers = handlers };
    }

    inline fn run(self: ArmAlu, cpu: *Cpu, word: u32) void {
        const key = ((word >> 17) & 0x1f8) | ((word >> 4) & 7);
        self.handlers[key](cpu, word);
    }

    const Handler = *const fn (*Cpu, u32) void;

    // Keep the same branch-free dispatch for all modes. Outside User, System
    // and IRQ, share the bank-aware ALU instead of specializing every shift.
    const fallback: [512]Handler = @splat(executeBanked);

    fn executeBanked(cpu: *Cpu, word: u32) void {
        _ = executeArmDataProcessing(cpu, @bitCast(word));
    }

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
        _ = executeArmAlu(cpu, decoded, bank);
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
                    // Reuse the mapped ALU handler without a second dispatch lookup.
                    @call(.never_inline, ArmAlu.handler(.unbanked, key, shift), .{ cpu, word });
                    return @intFromBool(key & 32 == 0 and shift & 1 != 0);
                }
            }.run;
        }
        fn transfer(comptime op: Cpu.TransferOperation, comptime load: bool, comptime up: bool, comptime split: bool) Handler {
            return &struct {
                fn run(cpu: *Cpu, bus: BusPtr, word: u32) ?u8 {
                    const reg: u4 = @truncate(word >> 12);
                    if (reg == program_counter) return null;
                    const base = aluRegister(cpu, .unbanked, @truncate(word >> 16), false);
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
        const prior_latch = bus.iwram_bus_word;
        if (@TypeOf(code).region == .iwram) bus.iwram_bus_word = next;
        const data = handler(self, bus, word) orelse {
            if (@TypeOf(code).region == .iwram) bus.iwram_bus_word = prior_latch;
            break;
        };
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
    return runMappedArmLoop(self, bus, code, limit, budget, indexed_jumps, !indexed_jumps, false, null);
}

pub fn runMappedArmAdaptive(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64, hint: *ArmDispatchHint) InstructionRun {
    const learning = hint.observations < ArmDispatchHint.sample_size;
    if (learning or hint.instructions >= ArmDispatchHint.sample_size * ArmDispatchHint.min_mean_steps)
        return runMappedArmLoop(self, bus, code, limit, budget, false, true, false, if (learning) hint else null);
    return runMappedArmLoop(self, bus, code, limit, budget, false, false, false, null);
}

pub const opcode_table_jump = 0xe383_f403; // ORR pc,r3,#0x03000000

pub fn runIwramOpcodeHandlers(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64) InstructionRun {
    return runMappedArmLoop(self, bus, code, limit, budget, true, false, true, null);
}

// Filter the first opcode before fetching more instructions or checking operands.
const IwramBatchChecks = packed struct(u8) {
    standard: bool = false,
    packed_audio: bool = false,
    masked_texture: bool = false,
    unrolled_voices: bool = false,
    pcm: bool = false,
    sprite_attributes: bool = false,
    padding: u2 = 0,
};

const iwram_batch_checks = blk: {
    const channel_mix = @import("arm_channel_mix.zig");
    const pack = @import("arm_vram_pack.zig");
    const entries = [_]u32{ @import("arm_bitmap_blit.zig").entry, @import("arm_adpcm_pair.zig").entry } ++
        @import("arm_stereo_accumulate.zig").mapped_entries ++
        @import("arm_vertex_transform.zig").mapped_entries ++
        @import("arm_dual_sample_mix.zig").mapped_entries ++
        @import("arm_byte_stream.zig").mapped_entries ++
        @import("arm_halfword_copy.zig").mapped_entries ++ pack.mapped_entries ++ channel_mix.mapped_entries;
    var checks: [256]IwramBatchChecks = @splat(.{});
    for (entries) |entry| checks[iwramBatchKey(entry)].standard = true;
    for (&checks, 0..) |*check, index| {
        const key: u8 = @intCast(index);
        if (key & iwramBatchKey(channel_mix.mixer_load_mask) == iwramBatchKey(channel_mix.mixer_load))
            check.standard = true;
    }
    checks[iwramBatchKey(@import("arm_packed_audio.zig").feedback_entry)].packed_audio = true;
    checks[iwramBatchKey(@import("arm_packed_audio.zig").entry)].packed_audio = true;
    checks[iwramBatchKey(@import("arm_sprite_attributes.zig").promote_entry)].sprite_attributes = true;
    checks[iwramBatchKey(@import("arm_sprite_attributes.zig").entry)].sprite_attributes = true;
    for (pack.masked_texture_entries) |entry| checks[iwramBatchKey(entry)].masked_texture = true;
    checks[iwramBatchKey(channel_mix.unrolled_voices_entry)].unrolled_voices = true;
    checks[iwramBatchKey(@import("arm_fractional_pcm.zig").signed_pcm_entry)].pcm = true;
    checks[iwramBatchKey(@import("arm_stereo_accumulate.zig").interpolated_entry)].pcm = true;
    checks[iwramBatchKey(@import("arm_stereo_accumulate.zig").phased_entry)].pcm = true;
    checks[iwramBatchKey(channel_mix.byte_voices_entry)].pcm = true;
    break :blk checks;
};

inline fn iwramBatchKey(word: u32) u8 {
    return @truncate(word >> 13);
}

noinline fn runMappedArmLoop(
    self: *Cpu,
    bus: anytype,
    code: anytype,
    limit: usize,
    budget: u64,
    comptime indexed_jumps: bool,
    comptime sequential: bool,
    comptime opcode_handlers: bool,
    hint: ?*ArmDispatchHint,
) InstructionRun {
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
    const alu = ArmAlu.init(self, unbanked);
    const jit = @import("jit/cache.zig");
    const bitmap_blit = @import("arm_bitmap_blit.zig");
    const stereo = @import("arm_stereo_accumulate.zig");
    const interpolation = @import("arm_interpolated_mix.zig");
    const packed_audio = @import("arm_packed_audio.zig");
    const channel_mix = @import("arm_channel_mix.zig");
    const dual_sample = @import("arm_dual_sample_mix.zig");
    const vertex = @import("arm_vertex_transform.zig");
    const byte_stream = @import("arm_byte_stream.zig");
    const fractional_pcm = @import("arm_fractional_pcm.zig");
    const division = @import("arm_bios_div.zig");
    const voices = @import("arm_stereo_voices.zig");
    const scanline_record = @import("arm_scanline_record.zig");
    const pack = @import("arm_vram_pack.zig");
    const bitmap_entry_mask = ~(bitmap_blit.entry ^ pack.raster_entry);
    const shell_pass = @import("arm_shell_pass.zig");
    const halfword_copy = @import("arm_halfword_copy.zig");
    const cache = if (@import("jit/target.zig").supported and region == .iwram and (unbanked or self.mode() == .irq)) jit.current() else null;
    if (region == .iwram and unbanked) {
        run = if (pack.startsRaster(queue))
            pack.rasterRows(self, bus, &queue, limit, budget)
        else if (pack.startsRasterCall(queue))
            pack.rasterCall(self, bus, &queue, limit, budget)
        else if (shell_pass.starts(queue))
            shell_pass.run(self, bus, &queue, limit, budget)
        else
            scanline_record.runFromQueue(self, bus, &queue, limit, budget);
    } else if (region == .ewram and interpolation.starts(queue)) {
        run = interpolation.repeat(self, bus, queue, limit, budget);
    } else if (region == .ewram and packed_audio.starts(queue)) {
        run = packed_audio.mix(.ewram, self, bus, &queue, limit, budget);
    }
    if (region == .iwram and run.steps != 0) bus.iwram_bus_word = run.last_iwram_bus orelse queue[1];
    while (run.steps < limit and budget - run.cycles >= fetch_cycles) {
        // Collapsed IWRAM groups retire at a queue refill or a final fetch.
        // Ordinary instructions publish their last access individually.
        var exact_steps = run.steps;
        var group_latch: ?u32 = null;
        defer if (region == .iwram and run.steps != exact_steps) {
            bus.iwram_bus_word = group_latch orelse queue[1];
        };
        const byte_ops = @import("arm_indexed_byte_ops.zig");
        if (indexed_jumps and region == .iwram and unbanked and byte_ops.starts(queue)) {
            const group = byte_ops.run(self, bus, &queue, limit - run.steps, budget - run.cycles);
            run.steps += group.steps;
            run.cycles += group.cycles;
            if (group.steps != 0) continue;
        }
        if (opcode_handlers and queue[0] & 0xffff_ff00 == 0xe319_0000 and queue[1] == 0xe3a0_0002) {
            const branch = runBytecodeBranch(self, bus, code, &queue, limit - run.steps, budget - run.cycles);
            if (branch.steps != 0) {
                run.steps += branch.steps;
                run.cycles += branch.cycles;
                continue;
            }
        }
        if (opcode_handlers and queue[0] & 0xffff_fffe == 0xe1a0_28a0 and
            queue[1] & 0xffef_ffff == 0xe20f_34ff and limit - run.steps >= 4 and
            budget - run.cycles >= word_dispatch_cycles and runWordDispatch(self, bus, code, &queue))
        {
            run.steps += 4;
            run.cycles += word_dispatch_cycles;
            continue;
        }
        if (opcode_handlers and queue[0] == 0xe5da_0000 and queue[1] == 0xe1a0_0080 and
            limit - run.steps >= 4)
        {
            const cycles = runBytecodeDispatch(self, bus, code, &queue, budget - run.cycles);
            if (cycles != 0) {
                run.steps += 4;
                run.cycles += cycles;
                continue;
            }
        }
        if (opcode_handlers and queue[0] == 0xe5da_0001 and
            queue[1] == 0xe5da_3002 and limit - run.steps >= 3)
        {
            const cycles = runPairedRomBytes(self, bus, code, &queue, budget - run.cycles);
            if (cycles != 0) {
                run.steps += 3;
                run.cycles += cycles;
                continue;
            }
        }
        iwram_batch: {
            if (region != .iwram) break :iwram_batch;
            const checks = iwram_batch_checks[iwramBatchKey(queue[0])];
            if (@as(u8, @bitCast(checks)) == 0) break :iwram_batch;
            const sprite = @import("arm_sprite_attributes.zig");
            if (unbanked and checks.sprite_attributes and queue[0] == sprite.promote_entry) {
                const promoted = sprite.promote(self, bus, &queue, limit - run.steps, budget - run.cycles);
                group_latch = promoted.last_iwram_bus;
                run.steps += promoted.steps;
                run.cycles += promoted.cycles;
                if (promoted.steps != 0) continue;
            }
            if (unbanked and checks.sprite_attributes and queue[0] == sprite.entry) {
                const packed_sprite = sprite.packVisible(self, bus, &queue, limit - run.steps, budget - run.cycles);
                run.steps += packed_sprite.steps;
                run.cycles += packed_sprite.cycles;
                if (packed_sprite.steps != 0) continue;
            }
            if (unbanked and checks.packed_audio and queue[0] == packed_audio.feedback_entry) {
                const mixed = packed_audio.feedback(self, bus, &queue, limit - run.steps, budget - run.cycles);
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
            if (unbanked and checks.packed_audio and packed_audio.starts(queue)) {
                const mixed = packed_audio.mix(.iwram, self, bus, &queue, limit - run.steps, budget - run.cycles);
                group_latch = mixed.last_iwram_bus;
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
            if (unbanked and checks.masked_texture and pack.startsMaskedTexture(queue)) {
                const drawn = pack.drawMaskedTexture(self, bus, &queue, limit - run.steps, budget - run.cycles);
                run.steps += drawn.steps;
                run.cycles += drawn.cycles;
                if (drawn.steps != 0) continue;
            }
            if (checks.unrolled_voices and channel_mix.startsUnrolledVoices(queue)) {
                const mixed = channel_mix.mixUnrolledVoices(self, bus, &queue, limit - run.steps, budget - run.cycles);
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
            if (unbanked and checks.pcm) {
                const mixed = if (fractional_pcm.startsSignedPcm(queue))
                    fractional_pcm.mixSignedPcm(self, bus, &queue, limit - run.steps, budget - run.cycles)
                else if (stereo.startsInterpolatedWords(queue))
                    stereo.mixInterpolatedWords(self, bus, &queue, limit - run.steps, budget - run.cycles)
                else if (stereo.startsPhasedStereo(queue))
                    stereo.repeatPhasedStereo(self, bus, self.instruction_address, queue, limit - run.steps, budget - run.cycles)
                else if (channel_mix.startsByteVoices(queue))
                    channel_mix.mixByteVoices(self, bus, &queue, limit - run.steps, budget - run.cycles)
                else
                    InstructionRun{};
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
            if (!checks.standard) break :iwram_batch;
            if (unbanked) {
                if (pack.startsByteTexture(queue)) {
                    const drawn = pack.drawByteTexture(self, bus, &queue, limit - run.steps, budget - run.cycles);
                    run.steps += drawn.steps;
                    run.cycles += drawn.cycles;
                    if (drawn.steps != 0) continue;
                }
                const adpcm = @import("arm_adpcm_pair.zig");
                if (adpcm.starts(queue)) {
                    const decoded = adpcm.decode(self, bus, &queue, limit - run.steps, budget - run.cycles);
                    group_latch = decoded.last_iwram_bus;
                    run.steps += decoded.steps;
                    run.cycles += decoded.cycles;
                    if (decoded.steps != 0) continue;
                }
                // Reject both bitmap sequences with one check on the common path.
                if (queue[0] & bitmap_entry_mask == bitmap_blit.entry & bitmap_entry_mask) {
                    const drawn = if (pack.startsRaster(queue))
                        pack.rasterRows(self, bus, &queue, limit - run.steps, budget - run.cycles)
                    else if (bitmap_blit.starts(queue))
                        bitmap_blit.repeat(self, bus, self.instruction_address, queue, limit - run.steps, budget - run.cycles)
                    else
                        InstructionRun{};
                    run.steps += drawn.steps;
                    run.cycles += drawn.cycles;
                    if (drawn.steps != 0) continue;
                }
                if (stereo.startsFractional(queue)) {
                    const mixed = stereo.fractional(
                        self,
                        bus,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                    if (mixed.steps != 0) continue;
                } else if (!indexed_jumps and vertex.starts(queue)) {
                    const transformed = vertex.transform(
                        self,
                        bus,
                        &queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += transformed.steps;
                    run.cycles += transformed.cycles;
                    if (transformed.steps != 0) continue;
                }
                if (!indexed_jumps) {
                    if (byte_stream.match(queue)) |operation| {
                        const consumed = byte_stream.run(
                            self,
                            bus,
                            &queue,
                            limit - run.steps,
                            budget - run.cycles,
                            operation,
                        );
                        run.steps += consumed.steps;
                        run.cycles += consumed.cycles;
                        if (consumed.steps != 0) continue;
                    } else if (stereo.startsSaturated(queue)) {
                        const mixed = stereo.saturated(
                            self,
                            bus,
                            queue,
                            limit - run.steps,
                            budget - run.cycles,
                        );
                        run.steps += mixed.steps;
                        run.cycles += mixed.cycles;
                        if (mixed.steps != 0) continue;
                    }
                }
            } else if (dual_sample.starts(queue)) {
                switch (self.mode()) {
                    .irq, .undefined_instruction => {
                        const mixed = dual_sample.repeat(self, bus, queue, limit - run.steps, budget - run.cycles);
                        run.steps += mixed.steps;
                        run.cycles += mixed.cycles;
                        if (mixed.steps != 0) continue;
                    },
                    else => {},
                }
            } else if (stereo.startsWave(queue) and self.mode() == .irq) {
                const wave = stereo.generateWave(self, bus, queue, limit - run.steps, budget - run.cycles);
                run.steps += wave.steps;
                run.cycles += wave.cycles;
                if (wave.steps != 0) continue;
            }
            if (halfword_copy.starts(queue) or pack.starts(queue)) {
                const copied = if (halfword_copy.starts(queue))
                    halfword_copy.copy(self, bus, &queue, limit - run.steps, budget - run.cycles)
                else
                    pack.copy(self, bus, &queue, limit - run.steps, budget - run.cycles);
                run.steps += copied.steps;
                run.cycles += copied.cycles;
                if (copied.steps != 0) continue;
            }
            if ((stereo.startsPlanar(queue) or channel_mix.startsBytes(queue) or
                channel_mix.mayStartMixerLoop(queue[0])) and
                (unbanked or self.mode() == .irq))
            {
                const mixed = if (stereo.startsPlanar(queue))
                    stereo.planar(self, bus, queue, limit - run.steps, budget - run.cycles)
                else if (channel_mix.startsBytes(queue))
                    channel_mix.repeatBytes(self, bus, queue, limit - run.steps, budget - run.cycles)
                else
                    channel_mix.mixLoop(self, bus, &queue, limit - run.steps, budget - run.cycles);
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
        }
        if (cache) |native| {
            if (jit.execute(native, self, bus, &queue, limit - run.steps, budget - run.cycles)) |part| {
                group_latch = part.last_iwram_bus;
                run.steps += part.steps;
                run.cycles += part.cycles;
                continue;
            }
        }
        // The indexed-jump runner handles short, frequently redirected sequences itself.
        if (sequential and unbanked) {
            const straight = runArmSequential(self, bus, code, &queue, limit - run.steps, budget - run.cycles);
            // Very short remaining budgets give little information about the code.
            if (hint != null and budget - run.cycles >= 10 * fetch_cycles + max_sequential_data_cycles and limit - run.steps >= 10)
                hint.?.record(straight.steps);
            run.steps += straight.steps;
            run.cycles += straight.cycles;
            exact_steps = run.steps;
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
        const prior_latch = bus.iwram_bus_word;
        const steps_before = run.steps;
        if (region == .iwram) bus.iwram_bus_word = next;
        defer if (region == .iwram and run.steps == steps_before) {
            bus.iwram_bus_word = prior_latch;
        };
        const immediate_branch = word & 0x0E00_0000 == 0x0A00_0000;
        if (immediate_branch or word & 0x0FFF_FFF0 == 0x012F_FF10) {
            if (execute) {
                const target = if (immediate_branch) armBranchTarget(pc, word) else target: {
                    const address = self.readRegister(@truncate(word));
                    if (address & 1 != 0) {
                        if (region != .iwram or limit - run.steps < 2 or budget - run.cycles < 6) break;
                        const stub = address & ~@as(u32, 1);
                        if (!code.contains(stub) or !code.contains(stub +% 4)) break;
                        const op = code.read(u16, stub);
                        // A Thumb BX can redirect straight back to ARM. Both refills must fit.
                        if (op & 0xff87 != 0x4700) break;
                        const reg: u4 = @truncate(op >> 3);
                        if (reg == program_counter) break;
                        const dest = self.readRegister(reg);
                        const arm_pc = dest & ~@as(u32, 3);
                        if (dest & 1 != 0 or !code.contains(arm_pc) or !code.contains(arm_pc +% 4)) break;
                        run.steps += 1;
                        run.cycles += 3;
                        break :target arm_pc;
                    }
                    break :target address & ~@as(u32, 3);
                };
                if (!code.contains(target) or !code.contains(target +% 4) or budget - run.cycles < 3 * fetch_cycles) break;
                if (immediate_branch and word & (1 << 24) != 0) self.writeGeneralRegister(link_register, pc + 4);
                queue = .{ code.read(u32, target), code.read(u32, target + 4) };
                self.instruction_address = target;
                run.cycles += 3 * fetch_cycles;
                run.steps += 1;
                if (region == .iwram and unbanked and word == stereo.backedge) {
                    const mixed = stereo.repeat(
                        self,
                        bus,
                        target,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                } else if (region == .iwram and (word == stereo.double_backedge or word == stereo.word_mix_backedge) and
                    self.mode() != .fiq)
                {
                    const mixed = if (word == stereo.double_backedge)
                        stereo.doubleAndClip(self, bus, queue, limit - run.steps, budget - run.cycles)
                    else
                        stereo.mixWords(self, bus, queue, limit - run.steps, budget - run.cycles);
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                } else if (region == .iwram and unbanked and word == stereo.clamp_backedge) {
                    const clamped = stereo.clampToBytes(
                        self,
                        bus,
                        target,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += clamped.steps;
                    run.cycles += clamped.cycles;
                } else if (region == .iwram and word == @import("arm_byte_copy.zig").backedge) {
                    const copied = @import("arm_byte_copy.zig").repeat(
                        self,
                        bus,
                        target,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += copied.steps;
                    run.cycles += copied.cycles;
                } else if (region == .iwram and unbanked and
                    word == @import("arm_phase_mix.zig").backedge)
                {
                    const mixed = @import("arm_phase_mix.zig").repeat(
                        self,
                        bus,
                        target,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                } else if (region == .iwram and unbanked and division.startsUnrolled(queue)) {
                    const part = division.unrolled(
                        self,
                        bus,
                        &queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += part.steps;
                    run.cycles += part.cycles;
                } else if (region == .iwram and unbanked and scanline_record.isEntryBranch(word)) {
                    const lines = scanline_record.runFromQueue(self, bus, &queue, limit - run.steps, budget - run.cycles);
                    run.steps += lines.steps;
                    run.cycles += lines.cycles;
                } else if (region == .iwram and unbanked and
                    (word == pack.raster_backedge or pack.startsRasterCall(queue)))
                {
                    const lines = if (word == pack.raster_backedge)
                        pack.rasterRows(self, bus, &queue, limit - run.steps, budget - run.cycles)
                    else
                        pack.rasterCall(self, bus, &queue, limit - run.steps, budget - run.cycles);
                    run.steps += lines.steps;
                    run.cycles += lines.cycles;
                } else if (region == .iwram and unbanked and word == pack.texture_backedge and pack.startsTexture(queue)) {
                    const drawn = pack.texture(self, bus, &queue, limit - run.steps, budget - run.cycles);
                    run.steps += drawn.steps;
                    run.cycles += drawn.cycles;
                } else if (region == .iwram and unbanked and
                    (word == shell_pass.inner_backedge or word == shell_pass.outer_backedge))
                {
                    const sorted = shell_pass.run(self, bus, &queue, limit - run.steps, budget - run.cycles);
                    run.steps += sorted.steps;
                    run.cycles += sorted.cycles;
                } else if (region == .ewram and word == interpolation.backedge) {
                    const mixed = interpolation.repeat(
                        self,
                        bus,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                } else if (region == .ewram and word == packed_audio.backedge) {
                    const mixed = packed_audio.mix(
                        .ewram,
                        self,
                        bus,
                        &queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                }
                continue;
            }
        } else if (word & 0x0C00_0000 == 0x0400_0000) {
            if (execute) {
                if (region == .iwram and unbanked and voices.starts(queue)) {
                    const mixed = voices.mix(self, bus, limit - run.steps, budget - run.cycles);
                    run.steps += mixed.steps;
                    run.cycles += mixed.cycles;
                    if (mixed.steps != 0) continue;
                }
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
                if ((region == .iwram or region == .ewram) and
                    (isPreindexedByteLoad(word) or word & 0x0f70_0000 == 0x0450_0000))
                {
                    const read = loadMappedByte(self, bus, word, .byte, data_budget) orelse break;
                    run.cycles += read.cycles;
                    if (read.next_address) |address| {
                        rom_step = run.steps + 1;
                        next_rom_address = address;
                    }
                } else {
                    // Preserve inlining for IWRAM and long sequential EWRAM runs.
                    // Share the decoder across the remaining mapped loops.
                    const inline_transfer = region == .iwram or (region == .ewram and sequential);
                    run.cycles += @call(if (inline_transfer) .always_inline else .never_inline, runArmRamTransfer, .{
                        self, bus, word, false, data_budget,
                    }) orelse break;
                }
            }
        } else if (decodeArmDataProcessing(word) catch break) |decoded| {
            if (execute) {
                if (decoded.destination == program_counter) {
                    // These unflagged PC writes refill ARM in the same instruction set.
                    const indexed = word & 0x0fff_ff70 == 0x008f_f100;
                    const raw = if (indexed)
                        (pc +% 8) +% (self.readRegister(@truncate(word)) << @as(u5, @truncate(word >> 7)))
                    else if (word & 0x0fff_fff0 == 0x01a0_f000)
                        self.readRegister(@truncate(word))
                    else switch (word & 0x0fff_f000) {
                        0x028f_f000 => (pc +% 8) +% armImmediateValue(@truncate(word)),
                        0x024f_f000 => (pc +% 8) -% armImmediateValue(@truncate(word)),
                        else => break,
                    };
                    const target = raw & ~@as(u32, 3);
                    if (budget - run.cycles < 3 * fetch_cycles) break;
                    if (!code.contains(target) or !code.contains(target +% 4)) break;
                    queue = .{ code.read(u32, target), code.read(u32, target + 4) };
                    self.instruction_address = target;
                    run.cycles += 3 * fetch_cycles;
                    run.steps += 1;
                    if (region == .iwram and indexed) {
                        const span = if (pack.startsFill(queue))
                            pack.fill(self, bus, &queue, limit - run.steps, budget - run.cycles)
                        else if (halfword_copy.startsAny(queue))
                            halfword_copy.copy(self, bus, &queue, limit - run.steps, budget - run.cycles)
                        else if (unbanked and pack.startsTexture(queue))
                            pack.texture(self, bus, &queue, limit - run.steps, budget - run.cycles)
                        else
                            Cpu.InstructionRun{};
                        run.cycles += span.cycles;
                        run.steps += span.steps;
                    }
                    continue;
                }
                const extra: u64 = @intFromBool(decoded.registerShift());
                if (budget - run.cycles - fetch_cycles < extra) break;
                alu.run(self, word);
                run.cycles += extra;
            }
        } else if (word & 0x0E00_0000 == 0x0800_0000) {
            if (region == .iwram and unbanked and fractional_pcm.starts(queue)) {
                const mixed = fractional_pcm.mix(
                    self,
                    bus,
                    &queue,
                    limit - run.steps,
                    budget - run.cycles,
                );
                group_latch = mixed.last_iwram_bus;
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
            if (region == .iwram and channel_mix.isChannelLoad(word) and (unbanked or self.mode() == .irq)) {
                const mixed = channel_mix.mix(self, bus, &queue, limit - run.steps, budget - run.cycles);
                group_latch = mixed.last_iwram_bus;
                run.steps += mixed.steps;
                run.cycles += mixed.cycles;
                if (mixed.steps != 0) continue;
            }
            if (execute) {
                const remaining = budget - run.cycles - fetch_cycles;
                if (runArmRamBlock(self, bus, word, remaining)) |cycles| {
                    run.cycles += cycles;
                } else if (region == .iwram) {
                    const burst = runArmCartridgeBlock(self, bus, word, remaining) orelse break;
                    run.cycles += burst.cycles;
                    rom_step = run.steps + 1;
                    next_rom_address = burst.next_address;
                } else break;
            }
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
                        const tail = runIwramProducts(
                            self,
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
                } else if (region == .iwram and unbanked and word & 0x00b0_0000 == 0x0020_0000 and
                    left != program_counter and right != program_counter and (word >> 12) & 15 != program_counter)
                {
                    const operand = self.registers[right];
                    const cycles = timing.multiplyCycles(operand, true) + 1;
                    const accumulator = self.registers[@as(u4, @truncate(word >> 12))];
                    self.registers[@as(u4, @truncate(word >> 16))] = self.registers[left] *% operand +% accumulator;
                    self.internal_cycles += cycles;
                    run.cycles += cycles;
                } else {
                    self.instruction_address = pc + 4;
                    const before = self.internal_cycles;
                    _ = executeArmMultiply(self, word);
                    run.cycles += self.internal_cycles - before;
                }
            }
        } else if (isArmExtraTransfer(word)) {
            if (execute) {
                const data_budget = budget - run.cycles - fetch_cycles;
                if (word & 0x0010_0060 == 0x0010_0040) {
                    const signed = loadMappedByte(self, bus, word, .signed_byte, data_budget) orelse break;
                    run.cycles += signed.cycles;
                    if (signed.next_address) |next_address| {
                        rom_step = run.steps + 1;
                        next_rom_address = next_address;
                    }
                } else {
                    run.cycles += @call(.never_inline, runArmRamTransfer, .{
                        self, bus, word, true, data_budget,
                    }) orelse {
                        if (region != .iwram) break;
                        if (unbanked and word & halfword_copy.postindexed_load_mask == halfword_copy.postindexed_load) {
                            const copied = halfword_copy.repeat(
                                self,
                                bus,
                                queue,
                                limit - run.steps,
                                budget - run.cycles,
                            );
                            if (copied.steps != 0) {
                                run.steps += copied.steps;
                                run.cycles += copied.cycles;
                                continue;
                            }
                        }
                        const vcount_poll = @import("arm_vcount_poll.zig");
                        if (word & vcount_poll.load_mask != vcount_poll.load_opcode) break;
                        const polled = vcount_poll.repeat(
                            self,
                            bus,
                            pc,
                            queue,
                            limit - run.steps,
                            budget - run.cycles,
                        );
                        if (polled.steps == 0) break;
                        run.steps += polled.steps;
                        run.cycles += polled.cycles;
                        continue;
                    };
                }
            }
        } else if (region == .iwram and word & 0x0fbf_0fff == 0x010f_0000) {
            if (execute) {
                const destination: u4 = @truncate(word >> 12);
                if (destination == program_counter) break;
                const value = if (word & (1 << 22) != 0) self.readSpsr() else self.cpsr;
                self.writeGeneralRegister(destination, value);
            }
        } else break;
        queue = .{ queue[1], next };
        self.instruction_address = pc + 4;
        run.cycles += fetch_cycles;
        run.steps += 1;
        exact_steps = run.steps;
    }
    if (run.steps != 0) {
        self.pipeline = queue;
        const internal = self.internal_cycles - internal_before;
        bus.finishRamCodeRun(run.cycles - internal, internal, queue[1]);
        if (rom_step == run.steps) bus.next_rom_data_address = next_rom_address;
    }
    return run;
}

// TST r9,#mask; MOV r0,#2; SUB{EQ,NE} pc,r12,#4. The other path
// adds a signed byte displacement to the bytecode cursor and returns via r12.
noinline fn runBytecodeBranch(cpu: *Cpu, bus: anytype, code: anytype, queue: *[2]u32, limit: usize, budget: u64) InstructionRun {
    const pc = cpu.instruction_address;
    if (limit < 3 or budget < 5 or !code.contains(pc +% 16)) return .{};
    const branch = code.read(u32, pc + 8);
    if (branch & 0xefff_ffff != 0x024c_f004) return .{};
    const zero = cpu.readRegister(9) & (queue[0] & 0xff) == 0;
    const skip = zero == (branch == 0x024c_f004);
    const target = (cpu.readRegister(12) -% @as(u32, if (skip) 4 else 0)) & ~@as(u32, 3);
    if (!code.contains(target) or !code.contains(target +% 4)) return .{};
    var run = InstructionRun{ .steps = 3, .cycles = 5 };
    if (!skip) {
        if (limit < 8 or !code.contains(pc +% 36) or bus.matrix != null or bus.dma_active or
            bus.immediate_dma_at != null or bus.observed_read != null) return .{};
        const tail = [_]u32{ 0xe5da_1001, 0xe1a0_1c01, 0xe080_1c41, 0xe08a_a001, 0xe1a0_f00c };
        inline for (tail, 0..) |word, i| if (code.read(u32, pc + 12 + @as(u32, @intCast(4 * i))) != word) return .{};
        const cursor = cpu.readRegister(10);
        const address = cursor +% 1;
        const offset = address & 0x01ff_ffff;
        if (address < 0x0800_0000 or address >= 0x0d00_0000 or offset >= bus.rom.len or bus.gpioRegister(address)) return .{};
        // Eight fetches, two refill beats, one load completion, and a Game Pak read.
        run = .{ .steps = 8, .cycles = 11 + timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25)) };
        if (run.cycles > budget) return .{};
        const delta = 2 +% signExtendByte(bus.rom[offset]);
        cpu.registers[1] = delta;
        cpu.writeGeneralRegister(10, cursor +% delta);
        cpu.internal_cycles += 1;
    }
    cpu.registers[0] = 2;
    var flags = cpu.readFlags();
    flags.zero = zero;
    flags.negative = false;
    cpu.writeFlags(flags);
    cpu.instruction_address = target;
    queue.* = .{ code.read(u32, target), code.read(u32, target + 4) };
    return run;
}

// Read an opcode and its halfword jump-table entry before refilling ARM in IWRAM.
noinline fn runBytecodeDispatch(
    cpu: *Cpu,
    bus: anytype,
    code: anytype,
    queue: *[2]u32,
    budget: u64,
) u8 {
    const pc = cpu.instruction_address;
    if (!code.contains(pc +% 20) or bus.dma_active or bus.immediate_dma_at != null or
        bus.observed_read != null) return 0;
    // The live queue supplies LDRB r0,[r10] and LSL r0,r0,#1.
    if (code.read(u32, pc +% 8) != 0xe19b_30b0 or // LDRH r3,[r11,r0]
        code.read(u32, pc +% 12) != opcode_table_jump) return 0;

    const address = cpu.readRegister(10);
    const region: u8 = @truncate(address >> 24);
    const byte: u8, const byte_cycles: u8 = if (region >= 8 and region < 13) rom: {
        const offset = address & 0x01ff_ffff;
        if (offset >= bus.rom.len or bus.matrix != null or bus.gpioRegister(address)) return 0;
        break :rom .{
            bus.rom[offset],
            timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25)),
        };
    } else .{
        (bus.workRamBytes(u8, address) orelse return 0)[0],
        timing.ramAccessCycles(u8, region),
    };
    const index = @as(u32, byte) * 2;
    const entry = cpu.readRegister(11) +% index;
    if (entry & 1 != 0 or !code.contains(entry)) return 0;
    const handler = code.read(u16, entry);
    const target = 0x0300_0000 | (@as(u32, handler) & ~@as(u32, 3));
    if (!code.contains(target + 4)) return 0;

    // Four instruction fetches, a two-word refill, two data beats and two load completions.
    const cycles = 9 + byte_cycles;
    if (cycles > budget) return 0;
    cpu.registers[0] = index;
    cpu.registers[3] = handler;
    cpu.internal_cycles += 2;
    bus.iwram_data_cycles += 1 + @as(u8, @intFromBool(region == 3));
    cpu.instruction_address = target;
    queue.* = .{ code.read(u32, target), code.read(u32, target + 4) };
    return cycles;
}

const word_dispatch_cycles = 3 + iwram_load_pc_cycles;

// Form an IWRAM table address, preserve the shifter carry, and load PC.
noinline fn runWordDispatch(cpu: *Cpu, bus: anytype, code: anytype, queue: *[2]u32) bool {
    const pc = cpu.instruction_address;
    if (!code.contains(pc +% 20) or bus.dma_active or bus.immediate_dma_at != null) return false;
    const source = queue[0] & 1;
    const and_sets_flags = queue[1] & (1 << 20) != 0;
    const orr = 0xe383_3c71 + source * 2 + (@as(u32, @intFromBool(!and_sets_flags)) << 20);
    if (code.read(u32, pc +% 8) != orr or code.read(u32, pc +% 12) != 0xe793_f102)
        return false;

    const index = cpu.registers[source] >> 17;
    const base = 0x0300_7100 + source * 512;
    const target = iwramJumpTarget(bus, base + index * 4) orelse return false;
    cpu.registers[2] = index;
    cpu.registers[3] = base;
    cpu.writeFlags(.{ .carry = and_sets_flags, .overflow = cpu.readFlags().overflow });
    cpu.internal_cycles += 1;
    bus.iwram_data_cycles += 1;
    cpu.instruction_address = target;
    queue.* = .{ code.read(u32, target), code.read(u32, target + 4) };
    return true;
}

// Both loads fetch their next ARM instruction from IWRAM before reading the cartridge.
noinline fn runPairedRomBytes(
    cpu: *Cpu,
    bus: anytype,
    code: anytype,
    queue: *[2]u32,
    budget: u64,
) u8 {
    const pc = cpu.instruction_address;
    if (!code.contains(pc +% 16) or code.read(u32, pc +% 8) != 0xe180_0403 or
        bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null or
        bus.observed_read != null) return 0;
    const address = cpu.readRegister(10) +% 1;
    const offset = address & 0x01ff_ffff;
    if (address < 0x0800_0000 or address >= 0x0d00_0000 or offset == 0x01ff_ffff or
        offset + 2 > bus.rom.len or bus.gpioRegister(address) or bus.gpioRegister(address + 1))
        return 0;
    const wait = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(address >> 25));
    const cycles = 5 + 2 * wait;
    if (cycles > budget) return 0;

    const upper = bus.rom[offset + 1];
    cpu.registers[0] = @as(u32, upper) << 8 | bus.rom[offset];
    cpu.registers[3] = upper;
    cpu.internal_cycles += 2;
    cpu.instruction_address = pc +% 12;
    queue.* = .{ code.read(u32, pc +% 12), code.read(u32, pc +% 16) };
    return cycles;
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

inline fn isPreindexedByteLoad(word: u32) bool {
    // LDRB with an immediate or shifted register offset and no writeback.
    return word & 0x0d70_0000 == 0x0550_0000;
}

/// Decode the address once for either a Game Pak sample or a work RAM read.
fn loadMappedByte(self: *Cpu, bus: anytype, word: u32, comptime op: Cpu.TransferOperation, budget: u64) ?struct { cycles: u8, next_address: ?u32 } {
    const transfer = @call(.always_inline, decodeArmTransfer, .{ self, word, op == .signed_byte }) catch return null;
    if (transfer.data_register == program_counter or
        (transfer.writeback and transfer.base_register == program_counter)) return null;
    const rom = self.readCartridgeFromRam(bus, op, transfer.address, transfer.data_register, budget);
    const cycles = if (rom) |read| read.cycles else self.accessRam(bus, .work, op, transfer.address, transfer.data_register, true, budget) orelse return null;
    if (transfer.writeback and transfer.base_register != transfer.data_register)
        self.writeGeneralRegister(transfer.base_register, transfer.updated_base);
    return .{ .cycles = cycles, .next_address = if (rom) |read| read.next_address else null };
}

// Continue on the destination mapping up to the next event or unsupported
// instruction. A short return stub can redirect straight back to the caller.
pub noinline fn runArmAfterCrossing(self: *Cpu, bus: anytype, source: anytype, limit: usize, budget: u64) InstructionRun {
    if (limit == 0) return .{};
    const destination = bus.codeMapping(if (@TypeOf(source).region == .iwram) .vram else .iwram);
    if (tryMappedArmRedirect(self, bus, destination, budget, .cross_only)) |cycles|
        return .{ .steps = 1, .cycles = cycles };
    var run = runMappedArmLoop(self, bus, destination, limit, budget, false, false, false, null);
    if (run.steps != 0 and run.steps < limit) {
        if (tryMappedArmRedirect(self, bus, destination, budget - run.cycles, .cross_only)) |cycles| {
            run.steps += 1;
            run.cycles += cycles;
        }
    }
    return run;
}

const RedirectScope = enum { iwram_only, cross_only, either };
pub const iwram_load_pc_cycles = 5;

pub fn tryIwramLoadPc(self: *Cpu, bus: anytype, budget: u64) bool {
    return tryMappedArmRedirect(self, bus, bus.codeMapping(.iwram), budget, .iwram_only) != null;
}

// Read the live table and charge the source fetch, data beat, load completion
// and destination refill before committing the redirect.
pub noinline fn tryMappedArmRedirect(self: *Cpu, bus: anytype, source: anytype, budget: u64, comptime scope: RedirectScope) ?u8 {
    if (@TypeOf(source).region == .vram and bus.videoTimingMayStall(@import("bus.zig").vram_base)) return null;
    const word = (self.pipeline orelse return null)[0];
    if (word & 0xf000 != 0xf000 or !source.contains(self.instruction_address +% 8)) return null;
    const condition: u4 = @truncate(word >> 28);
    if (condition != 14 and !conditionPassed(condition, self.readFlags())) return null;
    const source_pc = self.instruction_address;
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
        if (scope == .iwram_only or !video.contains(address) or bus.videoTimingMayStall(address)) return null;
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
                if (region == .vram and bus.videoTimingMayStall(@import("bus.zig").vram_base)) return null;
                const cost = source_fetch + data_cycles + internal + 2 * @TypeOf(code).fetchCycles(u32);
                if (cost > budget) return null;
                self.pipeline = .{ code.read(u32, target), code.read(u32, target + 4) };
                self.instruction_address = target;
                self.internal_cycles += internal;
                bus.iwram_data_cycles += iwram_data;
                if (@TypeOf(source).region == .iwram) {
                    // The source pipeline fetched one word before the redirect.
                    bus.iwram_bus_word = source.read(u32, source_pc +% 8);
                }
                if (iwram_data != 0) bus.iwram_bus_word = raw;
                if (region == .iwram) bus.iwram_bus_word = self.pipeline.?[1];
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
// The caller has excluded the base register and PC. R8–R12 switch banks in
// FIQ, and SP/LR can be banked in other modes. Keep those lists on the scalar path.
inline fn registerBytes(cpu: *Cpu, mask: u16, count: u32) ?[]u8 {
    if (@import("builtin").target.cpu.arch.endian() != .little or count < 4 or
        mask & 0xe000 != 0 or cpu.mode() == .fiq) return null;
    const first: u4 = @intCast(@ctz(mask));
    if (mask >> first != (@as(u16, 1) << @intCast(count)) - 1) return null;
    return std.mem.sliceAsBytes(cpu.registers[first..][0..count]);
}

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

    if (registerBytes(self, registers, count)) |data| {
        if (load) {
            @memcpy(data, bytes);
        } else if (region == 6) {
            bus.copyMappedVram(u32, range.address & ~@as(u32, 3), bytes, data);
        } else {
            @memcpy(bytes, data);
        }
    } else for (0..count) |i| {
        const register: u4 = @intCast(@ctz(registers));
        registers &= registers - 1;
        const location = bytes[i * 4 ..][0..4];
        if (load) {
            self.writeGeneralRegister(register, std.mem.readInt(u32, location, .little));
        } else if (region == 6) {
            const aligned = range.address & ~@as(u32, 3);
            const address = aligned + @as(u32, @intCast(i)) * 4;
            bus.storeMappedVram(u32, address, location, self.readRegister(register));
        } else {
            std.mem.writeInt(u32, location, self.readRegister(register), .little);
        }
    }
    if (word & (1 << 21) != 0) self.writeGeneralRegister(base, range.updated_base);
    if (region == 3) {
        bus.iwram_data_cycles += data_cycles;
        bus.noteIwramAccess(u32, range.address + count * 4 - 4, std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little));
    }
    self.internal_cycles += @intFromBool(load);
    return cycles;
}

// An IWRAM fetch breaks the previous Game Pak sequence. Each remaining load
// in the register list can continue it within the same cartridge page.
noinline fn runArmCartridgeBlock(
    self: *Cpu,
    bus: anytype,
    word: u32,
    budget: u64,
) ?struct { cycles: u64, next_address: u32 } {
    const base: u4 = @truncate(word >> 16);
    var registers: u16 = @truncate(word);
    if (word & 0x0050_0000 != 0x0010_0000 or base == program_counter or registers == 0 or
        registers & ((@as(u16, 1) << base) | (1 << program_counter)) != 0 or
        bus.matrix != null or bus.observed_read != null or bus.immediate_dma_at != null or
        bus.dma_active) return null;
    const count: u32 = @popCount(registers);
    const range = blockTransferRange(word, self.readRegister(base), count);
    const address = range.address & ~@as(u32, 3);
    if (address < 0x0800_0000 or address >= 0x0d00_0000) return null;
    const offset = address & 0x01ff_ffff;
    const size = count * 4;
    if (offset + size > bus.rom.len or (address & 0x1_ffff) + size > 0x2_0000 or
        (bus.hasCartridgeGpio() and offset < 0xca and offset + size > 0xc4)) return null;
    const window: u2 = @truncate(address >> 25);
    const first = timing.gamePakAccessCycles(u32, .nonsequential, bus.waitcnt, window);
    const rest = timing.gamePakAccessCycles(u32, .sequential, bus.waitcnt, window);
    const cycles = @as(u64, first) + (count - 1) * rest + 1;
    if (cycles > budget) return null;
    if (registerBytes(self, registers, count)) |data| {
        @memcpy(data, bus.rom[offset..][0..size]);
    } else for (0..count) |i| {
        const register: u4 = @intCast(@ctz(registers));
        registers &= registers - 1;
        const bytes = bus.rom[offset + i * 4 ..][0..4];
        self.writeGeneralRegister(register, std.mem.readInt(u32, bytes, .little));
    }
    if (word & (1 << 21) != 0) self.writeGeneralRegister(base, range.updated_base);
    self.internal_cycles += 1;
    return .{ .cycles = cycles, .next_address = address + size };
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
        const target = if (pre) next else address;
        const cycles = self.accessRam(bus, .work_and_video, .halfword, target, reg, load, budget) orelse blk: {
            const io_cycles = timing.ramAccessCycles(u16, 4);
            if (load or target >> 24 != 4 or budget < io_cycles or
                !bus.writeQuietIrqHalfword(target, @truncate(self.readRegister(reg)))) return null;
            break :blk io_cycles;
        };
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

/// Classify single ARM transfers using the same two encoding families as the timed decoder.
pub inline fn isSingleTransfer(word: u32) bool {
    return word & 0x0c00_0000 == 0x0400_0000 or isArmExtraTransfer(word);
}

test {
    _ = @import("arm_bios_backref.zig");
    _ = @import("arm_bios_mix.zig");
    _ = @import("arm_byte_copy.zig");
    _ = @import("arm_fade_wait.zig");
    _ = @import("arm_scanline_scroll.zig");
    _ = @import("arm_stereo_accumulate.zig");
    _ = @import("arm_interpolated_mix.zig");
}

/// Specialize the common immediate word form while sharing the address and writeback rules.
fn transferFromRom(
    cpu: *Cpu,
    bus: anytype,
    word: u32,
    comptime immediate_word: bool,
    comptime display_transfers: bool,
) ?u8 {
    const instruction = if (immediate_word) word & ~@as(u32, 0x0240_0000) else word;
    const extra = !immediate_word and word & 0x0c00_0000 == 0;
    const transfer = @call(.always_inline, decodeArmTransfer, .{ cpu, instruction, extra }) catch return null;
    if (transfer.data_register == program_counter or transfer.base_register == program_counter) return null;
    const region = transfer.address >> 24;
    // The caller budgets the complete instruction before the next display or device edge.
    if (display_transfers and region == 4 and transfer.operation == .halfword and !transfer.writeback and
        bus.rtc == null and !bus.readEndsBatch(transfer.address))
    {
        const address = transfer.address;
        if (transfer.load and address == @import("bus.zig").vcount_address) {
            cpu.writeGeneralRegister(transfer.data_register, bus.vcount);
            cpu.internal_cycles += 1;
            return 2;
        }
        if (!transfer.load and address & 1 == 0 and
            (address >= 0x0400_0010 and address <= 0x0400_001e or
                address >= 0x0400_0050 and address <= 0x0400_0054))
        {
            bus.display_registers.write(address, @truncate(cpu.readRegister(transfer.data_register)));
            return 1;
        }
    }
    if (region != 2 and region != 3 and region != 6 and (region != 7 or transfer.load)) return null;
    const width = if (immediate_word) .word else transfer.operation;
    const cycles = switch (width) {
        .byte => if (transfer.load)
            cpu.accessRam(bus, .video_byte_load, .byte, transfer.address, transfer.data_register, true, 63) orelse return null
        else
            cpu.accessRam(bus, .work_and_video, .byte, transfer.address, transfer.data_register, false, 63) orelse return null,
        inline else => |op| cpu.accessRam(bus, .work_and_video, op, transfer.address, transfer.data_register, transfer.load, 63) orelse return null,
    };
    if (transfer.writeback and (!transfer.load or transfer.data_register != transfer.base_register))
        cpu.writeGeneralRegister(transfer.base_register, transfer.updated_base);
    return cycles;
}

/// Run single transfers, arithmetic and local branches while all bus beats fit before the deadline.
pub inline fn runRomTransfers(cpu: *Cpu, bus: anytype, limit: usize, budget: u64) InstructionRun {
    // Enter the display span on a VCOUNT load. Keep its additional decode work
    // out of ordinary cartridge transfer spans.
    const display = runRomDisplayTransfers(cpu, bus, limit, budget);
    if (display.steps != 0) return display;
    return runRomTransferSpan(cpu, bus, limit, budget, false);
}

pub inline fn runRomDisplayTransfers(cpu: *Cpu, bus: anytype, limit: usize, budget: u64) InstructionRun {
    const word = (cpu.pipeline orelse return .{})[0];
    if (word & 0x0e50_00f0 != 0x0050_00b0) return .{};
    const transfer = decodeArmTransfer(cpu, word, true) catch unreachable;
    if (transfer.address != @import("bus.zig").vcount_address or transfer.writeback) return .{};
    const scroll = @import("arm_scanline_scroll.zig").run(cpu, bus, limit, budget);
    if (scroll.steps != 0) return scroll;
    return runRomTransferSpan(cpu, bus, limit, budget, true);
}

fn runRomTransferSpan(
    cpu: *Cpu,
    bus: anytype,
    limit: usize,
    budget: u64,
    comptime display_transfers: bool,
) InstructionRun {
    var queue = cpu.pipeline orelse return .{};
    if (bus.matrix != null or bus.observed_read != null or bus.immediate_dma_at != null or bus.dma_active) return .{};
    const alu = ArmAlu.init(cpu, cpu.mode() == .system or cpu.mode() == .user);
    var run: InstructionRun = .{};
    const window: u2 = @truncate(cpu.instruction_address >> 25);
    const first = timing.gamePakAccessCycles(u32, .nonsequential, bus.waitcnt, window);
    const sequential = timing.gamePakAccessCycles(u32, .sequential, bus.waitcnt, window);
    const half = sequential / 2;
    const prefetch = bus.prefetchEnabled();
    var fifo = bus.cartridge_prefetch;
    var nonsequential = bus.next_fetch_nonsequential;
    var fetch_total: u64 = 0;
    const start_internal = cpu.internal_cycles;
    var next_rom_data: ?u32 = null;
    // Three cartridge word fetches at the slowest WAITCNT fit in 64 cycles.
    while (run.steps < limit and budget - run.cycles >= 64) {
        const pc = cpu.instruction_address;
        const offset = pc & 0x01ff_ffff;
        if (offset + 12 > bus.rom.len or offset + 12 > 0x0200_0000) break;
        const word = queue[0];
        const cond: u4 = @truncate(word >> 28);
        if (cond == 15) break;
        const execute = cond == 14 or conditionPassed(cond, cpu.readFlags());
        var next_pc = pc + 4;
        var branch = false;
        var data_cycles: u8 = 0;
        var internal: u8 = 0;
        var literal: ?u32 = null;
        var cartridge_byte: ?u32 = null;
        if (display_transfers and word & 0x0f7f_0000 == 0x051f_0000) {
            if (execute) {
                const address = if (word & (1 << 23) != 0)
                    pc +% 8 +% (word & 0xfff)
                else
                    pc +% 8 -% (word & 0xfff);
                const destination: u4 = @truncate(word >> 12);
                if (destination == program_counter or address & 3 != 0 or
                    (address ^ pc) >> 25 != 0 or
                    (address & 0x01ff_ffff) + 4 > bus.rom.len or bus.gpioRegister(address)) break;
                literal = address;
                internal = 1;
            }
        } else if (word & 0x0e40_0000 == 0x0400_0000) {
            if (execute) {
                const cycles = @call(.always_inline, transferFromRom, .{
                    cpu, bus, word, true, display_transfers,
                }) orelse break;
                internal = @intFromBool(word & (1 << 20) != 0);
                data_cycles = cycles - internal;
            }
        } else if (word & 0x0f00_0000 == 0x0a00_0000) {
            if (execute) {
                const target = armBranchTarget(pc, word);
                const display_poll = display_transfers and word | 0x1000_0000 == 0x1aff_fffc;
                if ((pc ^ target) >> 25 != 0 or (target & 0x01ff_ffff) + 8 > bus.rom.len or
                    target & 0x1ffff == 0x1fffc or (target +% 8 == pc and !display_poll)) break;
                next_pc = target;
                branch = true;
            }
        } else if (isSingleTransfer(word)) {
            if (execute) {
                // A backed cartridge byte can be read after the queued instruction fetch.
                if (word & 0x0ff0_0000 == 0x05d0_0000) {
                    const base: u4 = @truncate(word >> 16);
                    const dest: u4 = @truncate(word >> 12);
                    if (base == program_counter or dest == program_counter) break;
                    const address = cpu.readRegister(base) +% (word & 0xfff);
                    if ((address ^ pc) >> 25 == 0 and address < 0x0d00_0000) {
                        if (address & 0x01ff_ffff >= bus.rom.len or bus.gpioRegister(address)) break;
                        cartridge_byte = address;
                    }
                }
                if (cartridge_byte == null) {
                    const cycles = @call(.never_inline, transferFromRom, .{
                        cpu, bus, word, false, display_transfers,
                    }) orelse break;
                    internal = @intFromBool(word & (1 << 20) != 0);
                    data_cycles = cycles - internal;
                }
            }
        } else if (word & 0x0e00_0000 == 0x0800_0000) {
            if (execute) {
                // Reserve the slowest opcode fetch before the block touches RAM.
                const fetch_budget = @max(first, sequential) + @as(u8, @intFromBool(prefetch));
                const cycles = runArmRamBlock(cpu, bus, word, budget - run.cycles - fetch_budget) orelse break;
                internal = @intFromBool(word & (1 << 20) != 0);
                data_cycles = @intCast(cycles - internal);
            }
        } else {
            const decoded = (decodeArmDataProcessing(word) catch break) orelse break;
            if (decoded.registerShift() or decoded.destination == program_counter) break;
            if (execute) alu.run(cpu, word);
        }
        const fetch_address = pc + 8;
        const miss = if (nonsequential or fetch_address & 0x1ffff == 0) first else sequential;
        var fetch = if (prefetch) fifo.fetch(u32, fetch_address, .sequential, miss, half, first, nonsequential) else miss;
        if (branch) {
            fetch += if (prefetch) fifo.refill(u32, next_pc, first, sequential) else first + sequential;
            const target_offset = next_pc & 0x01ff_ffff;
            const pair = std.mem.readInt(u64, bus.rom[target_offset..][0..8], .little);
            queue = .{ @truncate(pair), @truncate(pair >> 32) };
        } else queue = .{ queue[1], std.mem.readInt(u32, bus.rom[offset + 8 ..][0..4], .little) };
        next_rom_data = null;
        if (literal) |address| {
            // The instruction fetch precedes the literal's nonsequential Game Pak access.
            const data_offset = address & 0x01ff_ffff;
            cpu.writeGeneralRegister(
                @truncate(word >> 12),
                std.mem.readInt(u32, bus.rom[data_offset..][0..4], .little),
            );
            cpu.internal_cycles += 1;
            data_cycles = first + fifo.stop();
            next_rom_data = address + 4;
        } else if (cartridge_byte) |address| {
            cpu.writeGeneralRegister(@truncate(word >> 12), bus.rom[address & 0x01ff_ffff]);
            cpu.internal_cycles += 1;
            internal = 1;
            data_cycles = first - half + fifo.stop();
            next_rom_data = (address & ~@as(u32, 1)) + 2;
        }
        nonsequential = data_cycles != 0;
        fifo.advance(data_cycles + internal);
        cpu.instruction_address = next_pc;
        run.steps += 1;
        fetch_total += fetch;
        run.cycles += @as(u64, fetch) + data_cycles + internal;
        if (branch) {
            const fade = @import("arm_fade_wait.zig");
            switch (word) {
                0x1afffffb => {
                    const extra = @import("arm_word_copy.zig").repeat(cpu, bus, next_pc, queue, limit - run.steps, budget - run.cycles, first, sequential, fifo);
                    run.steps += extra.steps;
                    run.cycles += extra.cycles;
                    fetch_total += extra.fetch;
                },
                0x0aff_fffa => {
                    const extra = repeatSpilledRamPoll(cpu, bus, queue, limit - run.steps, budget - run.cycles, first, sequential, fifo);
                    run.steps += extra.steps;
                    run.cycles += extra.cycles;
                    fetch_total += extra.fetch;
                },
                0x0aff_fffc, 0x1aff_fffc, 0x0aff_fff8, 0x1aff_fff8 => if (display_transfers) {
                    const extra = @import("arm_vcount_poll.zig").repeatCartridge(
                        cpu,
                        bus,
                        queue,
                        word,
                        limit - run.steps,
                        budget - run.cycles,
                        first,
                        sequential,
                        fifo,
                    );
                    run.steps += extra.steps;
                    run.cycles += extra.cycles;
                },
                fade.fade_in_branch, fade.fade_out_branch => {
                    const extra = if (word == fade.fade_in_branch)
                        fade.repeat(cpu, bus, queue, limit - run.steps, budget - run.cycles, first, sequential, fifo, true)
                    else
                        fade.repeat(cpu, bus, queue, limit - run.steps, budget - run.cycles, first, sequential, fifo, false);
                    run.steps += extra.steps;
                    run.cycles += extra.cycles;
                },
                else => {},
            }
        }
    }
    if (run.steps != 0) {
        const internal = cpu.internal_cycles - start_internal;
        bus.bus_cycles += run.cycles - internal;
        bus.cpu_internal_cycles += internal;
        bus.rom_fetch_cycles += fetch_total;
        bus.cartridge_prefetch = fifo;
        bus.next_fetch_nonsequential = nonsequential;
        bus.next_rom_data_address = next_rom_data;
        bus.prefetch_word = queue[1];
        bus.dma_bus_word = null;
        cpu.pipeline = queue;
    }
    return run;
}

// Repeat a word poll whose load is stored and reloaded through a work RAM slot.
noinline fn repeatSpilledRamPoll(cpu: *Cpu, bus: anytype, queue: [2]u32, limit: usize, budget: u64, first: u8, sequential: u8, fifo: timing.CartridgePrefetch) @import("arm_word_copy.zig").Run {
    const pc = cpu.instruction_address;
    const offset = pc & 0x01ff_ffff;
    const steps = 5;
    const load = queue[0];
    const spill = queue[1];
    if (limit < steps or budget < steps or offset + 28 > bus.rom.len or
        bus.rtcMinuteIrqEnabled() or load & 0xff70_0000 != 0xe510_0000 or
        spill & 0xff70_0000 != 0xe500_0000 or (load ^ spill) & 0xf000 != 0) return .{};
    const reload = std.mem.readInt(u32, bus.rom[offset + 8 ..][0..4], .little);
    const compare = std.mem.readInt(u32, bus.rom[offset + 12 ..][0..4], .little);
    const loaded: u4 = @truncate(load >> 12);
    const restored: u4 = @truncate(reload >> 12);
    const source_base: u4 = @truncate(load >> 16);
    const scratch_base: u4 = @truncate(spill >> 16);
    const expected: u4 = @truncate(compare);
    if ((reload ^ spill) & 0xffff_0fff != 0x0010_0000 or
        std.mem.readInt(u32, bus.rom[offset + 16 ..][0..4], .little) != 0x0aff_fffa or
        compare & 0xfff0_fff0 != 0xe150_0000 or (compare >> 16) & 15 != restored or
        loaded == program_counter or restored == program_counter) return .{};
    for ([_]u4{ source_base, scratch_base, expected }) |reg| {
        if (reg == loaded or reg == restored or reg == program_counter) return .{};
    }
    const source = (decodeArmTransfer(cpu, load, false) catch unreachable).address;
    const scratch = (decodeArmTransfer(cpu, spill, false) catch unreachable).address;
    if ((source | scratch) & 3 != 0) return .{};
    const from = bus.workRamBytes(u32, source) orelse return .{};
    const to = bus.workRamBytes(u32, scratch) orelse return .{};
    const value = std.mem.readInt(u32, from, .little);
    if (value != cpu.readRegister(expected)) return .{};
    const sr: u8 = @truncate(source >> 24);
    const dr: u8 = @truncate(scratch >> 24);
    const read = timing.ramAccessCycles(u32, sr);
    const write = timing.ramAccessCycles(u32, dr);
    const fetch = timing.armCartridgeBackedgeFetchCycles(pc, first, sequential, bus.prefetchEnabled(), fifo, steps, .{ read + 1, write, write + 1, 0, 0 }) orelse return .{};
    const cycles = fetch + read + 2 * write + 2;
    const count: usize = @intCast(@min(limit / steps, budget / cycles));
    if (count == 0) return .{};

    std.mem.writeInt(u32, to, value, .little);
    cpu.writeGeneralRegister(loaded, value);
    cpu.writeGeneralRegister(restored, value);
    cpu.writeFlags(.{ .negative = false, .zero = true, .carry = true, .overflow = false });
    cpu.internal_cycles += 2 * @as(u64, count);
    bus.iwram_data_cycles += (@as(u64, @intFromBool(sr == 3)) + 2 * @as(u64, @intFromBool(dr == 3))) * count;
    if (sr == 3 or dr == 3) bus.iwram_bus_word = value;
    return .{ .steps = count * steps, .cycles = count * cycles, .fetch = count * fetch };
}

/// Each BIOS fetch costs one cycle. Work from the live queue, publishing the
/// final fetch latch and bus state when a budget or unsupported opcode ends the span.
pub fn runBiosArm(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64) InstructionRun {
    var queue = self.pipeline orelse return .{};
    var run: InstructionRun = .{};
    const alu = ArmAlu.init(self, self.mode() == .system or self.mode() == .user);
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
        const multiply = word & 0x0ff0_00f0 == 0x0000_0090;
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
                const backref = @import("arm_bios_backref.zig");
                if (word == backref.backedge) {
                    const copied = backref.repeat(
                        self,
                        bus,
                        target,
                        queue,
                        limit - run.steps,
                        budget - run.cycles,
                    );
                    run.steps += copied.steps;
                    run.cycles += copied.cycles;
                } else if (word == @import("arm_bios_div.zig").normalize_backedge or
                    word == @import("arm_bios_div.zig").divide_backedge)
                {
                    const division = @import("arm_bios_div.zig");
                    const reduced = if (word == division.normalize_backedge)
                        division.normalize(self, code, target, queue, limit - run.steps, budget - run.cycles)
                    else
                        division.divide(self, code, target, queue, limit - run.steps, budget - run.cycles);
                    run.steps += reduced.steps;
                    run.cycles += reduced.cycles;
                } else {
                    const mixer = @import("arm_bios_mix.zig");
                    if (word == mixer.backedge and self.readRegister(8) == 0) {
                        const mixed = mixer.repeatFixedPhase(
                            self,
                            bus,
                            target,
                            queue,
                            limit - run.steps,
                            budget - run.cycles,
                        );
                        run.steps += mixed.steps;
                        run.cycles += mixed.cycles;
                    }
                }
                continue;
            }
        } else if (word & 0x0e00_0000 == 0x0800_0000) {
            if (execute) {
                extra = runArmRamBlock(self, bus, word, budget - run.cycles - 1) orelse break;
            }
        } else if (multiply) {
            if (execute) {
                const destination: u4 = @truncate(word >> 16);
                const left: u4 = @truncate(word);
                const right: u4 = @truncate(word >> 8);
                if (destination == program_counter or
                    left == program_counter or right == program_counter) break;
                const operand = self.readRegister(right);
                extra = timing.multiplyCycles(operand, true);
                if (budget - run.cycles <= extra) break;
                self.writeGeneralRegister(destination, self.readRegister(left) *% operand);
                self.internal_cycles += extra;
            }
        } else if (word & 0x0e50_00f0 == 0x0050_00d0) {
            if (execute) {
                extra = biosTransfer(self, bus, word, budget - run.cycles - 1, &rom_after, true) orelse break;
            }
        } else if (word & 0x0c40_0000 == 0x0440_0000 or word & 0x0e40_00f0 == 0x0040_00b0) {
            if (execute) {
                extra = biosTransfer(self, bus, word, budget - run.cycles - 1, &rom_after, false) orelse break;
            }
        } else if (word != 0xe1a0_0000) { // MOV r0,r0 only advances the pipeline.
            const decoded = (decodeArmDataProcessing(word) catch break) orelse break;
            if (decoded.destination == program_counter) break;
            if (execute) {
                extra = @intFromBool(decoded.registerShift());
                if (budget - run.cycles <= extra) break;
                alu.run(self, word);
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

// Keep ordinary RAM and backed BIOS or cartridge transfers inside the device interval.
fn biosTransfer(
    self: *Cpu,
    bus: anytype,
    word: u32,
    budget: u64,
    rom_after: *?u32,
    comptime signed_byte: bool,
) ?u8 {
    const halfword = word & (1 << 26) == 0;
    const transfer = decodeArmTransfer(self, word, halfword) catch return null;
    if (transfer.data_register == program_counter or (transfer.writeback and transfer.base_register == program_counter)) return null;
    const address = transfer.address;
    const reg = transfer.data_register;
    const byte_op: Cpu.TransferOperation = if (signed_byte) .signed_byte else .byte;
    const cycles = if (halfword and !signed_byte) halfword_access: {
        const cycles = if (transfer.load)
            self.accessRam(bus, .work, .halfword, address, reg, true, budget)
        else
            self.accessRam(bus, .work_and_video, .halfword, address, reg, false, budget);
        break :halfword_access cycles orelse return null;
    } else if (!transfer.load and address == @import("bus.zig").ime_address) irq_master: {
        // A write that exposes a pending interrupt must go through timed dispatch.
        const enable = self.readRegister(reg) & 1 != 0;
        if (budget == 0 or (enable and bus.irq_enable & bus.irq_flags != 0)) return null;
        bus.ime_enabled = enable;
        break :irq_master 1;
    } else if (!transfer.load)
        self.accessRam(bus, .work, .byte, address, reg, false, budget) orelse return null
    else if (address < @import("bus.zig").bios_size_bytes) read: {
        // Execution is inside BIOS, so this access sees the image rather than the fetch latch.
        const bios = bus.bios orelse return null;
        if (budget < 2) return null;
        self.writeGeneralRegister(reg, byte_op.loadValue(bios[address], address));
        self.internal_cycles += 1;
        break :read 2;
    } else if (address >= 0x0800_0000 and address < 0x0d00_0000) read: {
        const offset = address & 0x01ff_ffff;
        if (bus.matrix != null or offset >= bus.rom.len or bus.gpioRegister(address)) return null;
        // The intervening BIOS instruction fetch ends any Game Pak sequence.
        const window: u2 = @truncate(address >> 25);
        const cost = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, window) + 1;
        if (cost > budget) return null;
        self.writeGeneralRegister(reg, byte_op.loadValue(bus.rom[offset], address));
        self.internal_cycles += 1;
        rom_after.* = (address & ~@as(u32, 1)) + 2;
        break :read cost;
    } else self.accessRam(bus, .video_byte_load, byte_op, address, reg, true, budget) orelse return null;
    if (transfer.writeback and (!transfer.load or reg != transfer.base_register))
        self.writeGeneralRegister(transfer.base_register, transfer.updated_base);
    return cycles;
}

fn executeArmBx(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    if (condition == 0xF) return error.UnsupportedInstruction;
    const source: u4 = @truncate(instruction);
    const taken = conditionPassed(condition, self.readFlags());
    const target = if (taken) self.readRegister(source) else 0;
    // The old instruction stream still supplies the sequential ARM fetch.
    _ = advanceArmPipeline(self, bus);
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

test "SMLALS includes the original high accumulator in the carry flag" {
    var cpu: Cpu = .{};
    cpu.registers[0] = 0x8000_0000;
    cpu.registers[1] = 0x1234_5678;
    for ([_]u32{ 0x4000_0000, 0 }, [_]bool{ true, false }) |high, expected_carry| {
        cpu.registers[2] = 0;
        cpu.registers[3] = high;
        try std.testing.expectEqual(@as(?u32, null), executeArmMultiply(&cpu, 0xE0F3_2190)); // SMLALS r2, r3, r0, r1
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
    try std.testing.expectEqual(@as(?u32, null), executeArmMultiply(&cpu, 0xE024_0194)); // MLA r4, r4, r1, r0
    try std.testing.expectEqual(@as(u32, 18_296), cpu.registers[4]);
    try std.testing.expectEqual(@as(u64, 2), cpu.internal_cycles);

    // Both words of the long accumulator and the aliased multiplicand use their old values.
    cpu.registers[0] = 0xFFFF_FFFF;
    cpu.registers[1] = 7;
    cpu.registers[2] = 2;
    try std.testing.expectEqual(@as(?u32, null), executeArmMultiply(&cpu, 0xE0A1_0290)); // UMLAL r0, r1, r0, r2
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), cpu.registers[0]);
    try std.testing.expectEqual(@as(u32, 9), cpu.registers[1]);

    cpu.registers[0] = 0xFFFF_FFFF;
    cpu.registers[1] = 7;
    try std.testing.expectEqual(@as(?u32, null), executeArmMultiply(&cpu, 0xE0A1_0291)); // UMLAL r0, r1, r1, r2
    try std.testing.expectEqual(@as(u32, 13), cpu.registers[0]);
    try std.testing.expectEqual(@as(u32, 8), cpu.registers[1]);
}

fn executeArmBranch(self: *Cpu, bus: anytype, instruction: u32, condition: u4) void {
    const address = self.instruction_address;
    // The sequential fetch happens even if a taken branch discards it.
    _ = advanceArmPipeline(self, bus);
    if (!conditionPassed(condition, self.readFlags())) return;

    if (instruction & (1 << 24) != 0) {
        self.writeGeneralRegister(link_register, address +% 4);
    }
    self.instruction_address = armBranchTarget(address, instruction);
    self.refillArmPipeline(bus);
}

pub fn armBranchTarget(address: u32, instruction: u32) u32 {
    const words: i24 = @bitCast(@as(u24, @truncate(instruction)));
    const offset: u32 = @bitCast(@as(i32, words) * 4);
    return address +% 8 +% offset;
}

fn executeArmSwi(self: *Cpu, bus: anytype, condition: u4) void {
    // Advance first so the current address becomes the return address.
    _ = advanceArmPipeline(self, bus);
    if (!conditionPassed(condition, self.readFlags())) return;

    self.enterSoftwareInterrupt(bus);
}

fn executeArmMrs(self: *Cpu, bus: anytype, instruction: u32) error{UnsupportedInstruction}!void {
    const condition: u4 = @truncate(instruction >> 28);
    const destination: u4 = @truncate(instruction >> 12);
    if (condition == 0xF) return error.UnsupportedInstruction;
    _ = advanceArmPipeline(self, bus);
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
    _ = advanceArmPipeline(self, bus);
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

    pub fn registerShift(self: ArmDataProcessing) bool {
        return !self.immediate and self.operand & 0x10 != 0;
    }
};

/// Decode the rotated immediate operand used by ARM data-processing instructions.
pub inline fn armImmediateValue(operand: u12) u32 {
    const rotation: u5 = @as(u5, @intCast(operand >> 8)) * 2;
    return std.math.rotr(u32, @as(u8, @truncate(operand)), rotation);
}

pub inline fn decodeArmDataProcessing(instruction: u32) error{UnsupportedInstruction}!?ArmDataProcessing {
    const decoded: ArmDataProcessing = @bitCast(instruction);
    if (decoded.family != 0) return null;
    // Test opcodes with S clear share space with status transfers and BX.
    switch (decoded.operation) {
        .tst, .teq, .cmp, .cmn => if (!decoded.set_flags) return null,
        else => {},
    }
    if (decoded.registerShift() and decoded.operand & 0x80 != 0) return null; // Multiply or extra transfer.
    if (decoded.condition == 0xF) return error.UnsupportedInstruction;
    // MOV and MVN ignore the Rn field.
    return decoded;
}

// Return a redirect instead of writing PC so step can preserve fetch ordering.
pub inline fn executeArmDataProcessing(self: *Cpu, decoded: ArmDataProcessing) ?u32 {
    return executeArmAlu(self, decoded, .current);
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
        .value = aluRegister(self, bank, @truncate(decoded.operand), false),
        .carry = old_flags.carry,
    } else shiftedOperand(self, bank, .{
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
                .and_, .tst => aluRegister(self, bank, source, register_shift) & value,
                .eor, .teq => aluRegister(self, bank, source, register_shift) ^ value,
                .orr => aluRegister(self, bank, source, register_shift) | value,
                .bic => aluRegister(self, bank, source, register_shift) & ~value,
                else => unreachable,
            };
            switch (decoded.operation) {
                .tst, .teq => {},
                else => {
                    if (destination == program_counter) {
                        redirect = result;
                    } else writeAluRegister(self, bank, destination, result);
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
            const left = aluRegister(self, bank, source, register_shift);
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
                    } else writeAluRegister(self, bank, destination, result.value);
                },
            }
            if (decoded.set_flags) self.writeFlags(result.flags);
        },
    }
    return redirect;
}

pub fn shiftedRegisterOperand(self: *Cpu, shift: ArmDataProcessing.RegisterShift) ShifterResult {
    return shiftedOperand(self, .current, shift);
}

inline fn shiftedOperand(self: *Cpu, comptime bank: ArmAluBank, shift: ArmDataProcessing.RegisterShift) ShifterResult {
    const register_shift = switch (shift.amount) {
        .immediate => false,
        .register => true,
    };
    const value = aluRegister(self, bank, shift.register, register_shift);
    const kind = shift.kind;
    const amount = switch (shift.amount) {
        .immediate => |count| count,
        .register => |register| blk: {
            const count: u8 = @truncate(aluRegister(self, bank, register, false));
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

inline fn advanceArmPipeline(self: *Cpu, bus: anytype) u32 {
    std.debug.assert(self.cpsr & thumb_bit == 0);
    const address = self.instruction_address;
    const queued = self.pipeline.?;
    const fetched = bus.fetch32(address +% 8, .sequential);
    self.pipeline.? = .{ queued[1], fetched };
    self.instruction_address = address +% 4;
    return queued[0];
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

test "ARM ALU PC operand depends on the shift encoding" {
    var cpu: Cpu = .{ .instruction_address = 0x0800_0000 };
    // MOV r0, pc; MOV r0, pc, LSL r1 (r1 contains zero).
    _ = executeArmDataProcessing(&cpu, (try decodeArmDataProcessing(0xE1A0_000F)).?);
    try std.testing.expectEqual(@as(u32, 0x0800_0008), cpu.registers[0]);
    _ = executeArmDataProcessing(&cpu, (try decodeArmDataProcessing(0xE1A0_011F)).?);
    try std.testing.expectEqual(@as(u32, 0x0800_000C), cpu.registers[0]);
    // MOV r0, pc, LSL pc reads the count at PC + 8 and the value at PC + 12.
    const before = cpu.internal_cycles;
    _ = executeArmDataProcessing(&cpu, (try decodeArmDataProcessing(0xE1A0_0F1F)).?);
    try std.testing.expectEqual(@as(u32, 0xC00), cpu.registers[0]);
    try std.testing.expectEqual(before + 1, cpu.internal_cycles);
}

test "ARM pipeline refill and advance fetch words in address order" {
    const TestBus = struct {
        addresses: [3]u32 = @splat(0),
        fetch_count: usize = 0,

        pub fn fetch32(self: *@This(), address: u32, _: FetchAccess) u32 {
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
    try std.testing.expectEqual(@as(u32, 0x0800_0100), advanceArmPipeline(&cpu, &bus));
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

/// Accept a final ALU instruction that cannot redirect execution.
pub fn nativeAluTail(word: u32) bool {
    const decoded = (decodeArmDataProcessing(word) catch return false) orelse return false;
    return !decoded.registerShift() and decoded.destination != program_counter;
}
pub fn nativeCondition(cpu: *const Cpu, word: u32) bool {
    const cond: u4 = @truncate(word >> 28);
    return cond == 14 or conditionPassed(cond, cpu.readFlags());
}
pub fn nativeAlu(cpu: *Cpu, word: u32) void {
    if (nativeCondition(cpu, word)) ArmAlu.init(cpu, cpu.mode() == .system or cpu.mode() == .user).run(cpu, word);
}
pub fn nativeLoad(cpu: *Cpu, bus: anytype, word: u32, budget: u64) ?u8 {
    if (!nativeCondition(cpu, word)) return 0;
    if (word & 0x0c000000 != 0) {
        if (isPreindexedByteLoad(word)) {
            const read = loadMappedByte(cpu, bus, word, .byte, budget) orelse return null;
            return read.cycles;
        }
        return runArmRamTransfer(cpu, bus, word, false, budget);
    }
    return runArmRamTransfer(cpu, bus, word, true, budget);
}

test "IWRAM ARM cartridge register loads match the timed bus burst" {
    const Bus = @import("bus.zig");
    const Machine = @import("machine.zig");
    const Fixture = struct { opcode: u32, address: u32, steps: usize };
    const fixtures = [_]Fixture{
        .{ .opcode = 0xe8b0_0078, .address = Bus.rom_base + 0x100, .steps = 1 },
        .{ .opcode = 0xe8b0_0048, .address = Bus.rom_base + 0x103, .steps = 2 },
    };
    for (fixtures) |fixture| {
        var rom: [0x120]u8 = @splat(0);
        for (rom[0x100..], 0..) |*byte, index| byte.* = @truncate(index * 31);
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        bus.waitcnt = 0x401c;
        bus.writeData(u32, pc, fixture.opcode);
        bus.writeData(u32, pc + 4, 0xe3a0_2067); // MOV r2, #103.
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0] = fixture.address;
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        for (0..fixture.steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const code = bus.codeMapping(.iwram);
        const run = machine.cpu.runMappedArm(bus, code, fixture.steps, budget, false);
        try std.testing.expectEqual(fixture.steps, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

test "Mapped ARM PC-relative addition and subtraction refill at the timed target" {
    const Bus = @import("bus.zig");
    const Machine = @import("machine.zig");
    const Case = struct { word: u32, flags: u32, target: u32 };
    const cases = [_]Case{
        .{ .word = 0x228f_f004, .flags = 1 << 29, .target = 0x10c },
        .{ .word = 0x324f_f00c, .flags = 0, .target = 0x0fc },
        .{ .word = 0x324f_f00c, .flags = 1 << 29, .target = 0x104 },
    };
    for (cases) |case| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        bus.writeData(u32, pc, case.word);
        bus.writeData(u32, Bus.iwram_base + case.target, 0xe3a0_1001);
        machine.cpu.cpsr = 0x1f | case.flags;
        machine.cpu.instruction_address = pc;
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const mapping = bus.codeMapping(.iwram);
        const run = machine.cpu.runMappedArm(bus, mapping, 1, budget, false);
        try std.testing.expectEqual(1, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqual(Bus.iwram_base + case.target, machine.cpu.instruction_address);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}
