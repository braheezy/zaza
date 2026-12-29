//! Thumb instruction decoding, execution and cycle-budgeted dispatch.

const Cpu = @import("cpu.zig");
const std = @import("std");
const timing = @import("timing.zig");
const arm = @import("arm.zig");
const halfword_copy = @import("thumb_halfword_copy.zig");
const halfword_fill = @import("thumb_halfword_fill.zig");
const counter_wait = @import("thumb_counter_wait.zig");
const byte_scan = @import("thumb_byte_scan.zig");
const word_copy = @import("thumb_word_copy.zig");
const native_loop = @import("jit/thumb_loop.zig");
const conditional_loop = @import("jit/conditional_loop.zig");
const remainder_loop = @import("thumb_remainder.zig");
const rng_wait_candidate = 4;
comptime {
    std.debug.assert(word_copy.cartridge_bytes < 2 * native_loop.min_ops);
    std.debug.assert(halfword_fill.cartridge_candidate < 2 * native_loop.min_ops);
    std.debug.assert(halfword_fill.cartridge_candidate != word_copy.cartridge_bytes);
    std.debug.assert(remainder_loop.cartridge_candidate < 2 * native_loop.min_ops);
    std.debug.assert(remainder_loop.cartridge_candidate != word_copy.cartridge_bytes);
    std.debug.assert(remainder_loop.cartridge_candidate != halfword_fill.cartridge_candidate);
    std.debug.assert(rng_wait_candidate < 2 * native_loop.min_ops);
    std.debug.assert(rng_wait_candidate != remainder_loop.cartridge_candidate);
    std.debug.assert(rng_wait_candidate != halfword_fill.cartridge_candidate);
    std.debug.assert(rng_wait_candidate != word_copy.cartridge_bytes);
    std.debug.assert(counter_wait.cartridge_candidate < 2 * native_loop.min_ops);
    std.debug.assert(counter_wait.cartridge_candidate != rng_wait_candidate);
    std.debug.assert(counter_wait.cartridge_candidate != remainder_loop.cartridge_candidate);
    std.debug.assert(counter_wait.cartridge_candidate != halfword_fill.cartridge_candidate);
    std.debug.assert(counter_wait.cartridge_candidate != word_copy.cartridge_bytes);
}
const stack_pointer = Cpu.stack_pointer;
const link_register = Cpu.link_register;
const program_counter = Cpu.program_counter;
const thumb_bit = Cpu.thumb_bit;
const InstructionRun = Cpu.InstructionRun;
const signedHalfwordValue = Cpu.signedHalfwordValue;
const signExtendByte = Cpu.signExtendByte;
const addWithCarry = Cpu.addWithCarry;
const conditionPassed = Cpu.conditionPassed;
const evaluateCondition = Cpu.evaluateCondition;

pub fn stepQueuedThumb(self: *Cpu, bus: anytype) error{PipelineNotReady}!void {
    const queued = self.pipeline orelse return error.PipelineNotReady;
    return stepThumb(self, bus, @truncate(queued[0]));
}

// Bits 15..6 identify every Thumb operation. Ignore operand bits within that
// index so entries for different registers or offsets share the same handler.
pub fn thumbOpcode(bits: u16) u16 {
    return switch (bits) {
        0x1800...0x1fff, 0x5000...0x5fff => bits & 0xfe00,
        0x4000...0x43ff => bits & 0xffc0,
        0x4400...0x47ff, 0xb000...0xbfff, 0xd000...0xdfff => bits & 0xff00,
        else => bits & 0xf800,
    };
}

fn ThumbDispatch(comptime BusPtr: type) type {
    return struct {
        const Handler = *const fn (*Cpu, BusPtr, u16) void;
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
                fn run(cpu: *Cpu, bus: BusPtr, instruction: u16) void {
                    return stepThumbDecoded(cpu, bus, opcode, instruction);
                }
            }.run;
        }
    };
}

/// Run mapped Thumb instructions, fetching lookahead before a store can overwrite RAM.
pub fn runMappedThumb(self: *Cpu, bus: anytype, code: anytype, limit: usize, budget: u64) InstructionRun {
    const region = @TypeOf(code).region;
    const work_ram = region == .iwram or region == .ewram;
    const fetch_cycles = @TypeOf(code).fetchCycles(u16);
    var run: InstructionRun = .{};
    var pc = self.instruction_address;
    var queue = self.pipeline orelse return run;
    var latch = bus.prefetch_word;
    var last_cartridge_end: ?u32 = null;
    var nonsequential = false;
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
        const prior_latch = bus.iwram_bus_word;
        const steps_before = run.steps;
        if (region == .iwram) bus.noteIwramAccess(u16, fetch, next);
        defer if (region == .iwram and run.steps == steps_before) {
            bus.iwram_bus_word = prior_latch;
        };
        var extra: u8 = 0;
        var cartridge_end: ?u32 = null;
        const available = budget - run.cycles - fetch_cycles;
        const branch = op >= 0xD000 and op < 0xDE00 or op >> 11 == 0x1C;
        if (op < 0x4000 or op & 0xFFC0 == 0x4280) {
            executeThumbLowAlu(self, op, op) catch unreachable;
        } else if (op >> 12 == 7) {
            const address = self.registers[@as(u3, @truncate(op >> 3))] +% @as(u5, @truncate(op >> 6));
            const reg: u3 = @truncate(op);
            const load = op & 0x0800 != 0;
            extra = self.accessRam(bus, .work, .byte, address, reg, load, available) orelse blk: {
                if (work_ram and load) {
                    if (self.readCartridgeFromRam(bus, .byte, address, reg, available)) |read| {
                        cartridge_end = read.next_address;
                        break :blk read.cycles;
                    }
                }
                // The opcode fetch has already stopped cartridge prefetch.
                const cycles = timing.saveAccessCycles(bus.waitcnt) + 1;
                if (!load or cycles > available) break;
                finishThumbLoad(self, reg, bus.stableSaveByte(address) orelse break);
                break :blk cycles;
            };
        } else if (branch) {
            const unconditional = op >> 11 == 0x1C;
            if (unconditional or evaluateCondition(@truncate(op >> 8), self.readFlags())) {
                next_pc = thumbBranchTarget(fetch, op, unconditional);
                if (available < 2 * fetch_cycles or !code.contains(next_pc) or !code.contains(next_pc +% 2)) break;
                next_queue = .{ code.read(u16, next_pc), code.read(u16, next_pc + 2) };
                const pair = next_queue[0] | (next_queue[1] << 16);
                next_latch = if (region != .iwram) next_queue[1] * 0x0001_0001 else if (next_pc & 2 == 0) pair else std.math.rotl(u32, pair, 16);
                if (region == .iwram) bus.iwram_bus_word = next_latch;
                extra = 2 * fetch_cycles;
                if (region == .bios) {
                    const steps = limit - run.steps - 1;
                    const cycles = available - extra;
                    const copies: InstructionRun = switch (op) {
                        halfword_copy.back_edge => halfword_copy.repeat(self, bus, code, next_pc, next_queue, steps, cycles),
                        word_copy.copy_branch, word_copy.fill_branch => if (op == halfword_fill.bios_back_edge and next_queue[0] & 0xf8ff == 0x3002)
                            halfword_fill.repeatBios(self, bus, code, next_pc, next_queue, steps, cycles)
                        else
                            word_copy.repeat(self, bus, code, next_pc, next_queue, op, steps, cycles),
                        else => .{},
                    };
                    run.steps += copies.steps;
                    run.cycles += copies.cycles;
                } else if ((region == .iwram or region == .ewram) and (op == 0xd0f9 or op == 0xd1f9)) {
                    const scan = byte_scan.repeat(self, bus, code, next_pc, next_queue, op, limit - run.steps - 1, available - extra);
                    run.steps += scan.steps;
                    run.cycles += scan.cycles;
                }
            }
        } else if (work_ram) {
            extra = workRamThumbOperation(
                self,
                bus,
                op,
                fetch,
                available,
                &cartridge_end,
                region == .iwram,
            ) orelse break;
        } else if (region == .bios) {
            extra = biosThumbOperation(self, bus, code, op, fetch, available) orelse break;
        } else break;
        if (region == .bios) nonsequential = extra != 0 and !branch;
        last_cartridge_end = cartridge_end;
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
        // BIOS fetches drive the entire aligned word, including on a branch refill.
        if (region == .bios) latch = code.read(u32, (pc + 2) & ~@as(u32, 3));
        bus.finishRamCodeRun(run.cycles - internal, internal, latch);
        if (work_ram) bus.next_rom_data_address = last_cartridge_end;
        if (region == .bios) {
            bus.bios_fetch_word = latch;
            bus.next_fetch_nonsequential = nonsequential;
        }
    }
    return run;
}

/// Continue register operations and RAM transfers that fit before the next device event.
inline fn workRamThumbOperation(
    self: *Cpu,
    bus: anytype,
    op: u16,
    fetch: u32,
    budget: u64,
    cartridge_end: *?u32,
    comptime allow_irq: bool,
) ?u8 {
    switch (op) {
        0x4000...0x43FF => return executeThumbRegisterAlu(self, op, op, budget),
        0x4400...0x46FF => {
            // The stream keeps PC local. Leave PC operands and redirects to the timed step.
            const source: u4 = @truncate(op >> 3);
            if (source == program_counter or op & 0x87 == 0x87) return null;
            _ = executeThumbHighAlu(self, op, op);
            return 0;
        },
        0x4800...0x9FFF => {
            const transfer = decodeThumbTransfer(self, op, op, fetch).?;
            return switch (transfer.width()) {
                inline else => |width| self.accessRam(bus, .work, width, transfer.address, transfer.register, transfer.isLoad(), budget) orelse blk: {
                    if (allow_irq and width == .halfword and transfer.address >> 24 == 4 and
                        transfer.address & 1 == 0)
                    {
                        const cycles: u8 = 1 + @as(u8, @intFromBool(transfer.isLoad()));
                        if (budget < cycles) return null;
                        if (transfer.isLoad()) {
                            const value = bus.readQuietIrqHalfword(transfer.address) orelse
                                return null;
                            finishThumbLoad(self, transfer.register, value);
                        } else {
                            const value: u16 = @truncate(self.registers[transfer.register]);
                            if (!bus.writeQuietIrqHalfword(transfer.address, value)) return null;
                        }
                        break :blk cycles;
                    }
                    if (!transfer.isLoad()) return null;
                    const read = self.readCartridgeFromRam(bus, width, transfer.address, transfer.register, budget) orelse return null;
                    cartridge_end.* = read.next_address;
                    break :blk read.cycles;
                },
            };
        },
        0xc000...0xc7ff => return mappedRegisterTransfer(self, bus, op, false, false, budget),
        0xc800...0xcfff => return mappedRegisterTransfer(self, bus, op, false, true, budget),
        else => return null,
    }
}

/// Stream BIOS Thumb arithmetic and mapped memory transfers within the device budget.
inline fn biosThumbOperation(
    self: *Cpu,
    bus: anytype,
    code: anytype,
    op: u16,
    fetch: u32,
    budget: u64,
) ?u8 {
    if (op == 0x46C0) return 0; // MOV r8, r8.
    if (op & 0xff00 == 0x4500) {
        // PC reads need the current pipeline address, which the runner keeps local.
        if (@as(u4, @truncate(op >> 3)) == program_counter or op & 0x87 == 0x87) return null;
        _ = executeThumbHighAlu(self, op, op);
        return 0;
    }
    switch (op & 0xffc0) {
        0x4080 => {
            return executeThumbRegisterAlu(self, 0x4080, op, budget); // LSL by register.
        },
        0x4300 => {
            return executeThumbRegisterAlu(self, 0x4300, op, budget); // ORR.
        },
        else => {},
    }
    if (op & 0xf800 == 0x4800) {
        const address = thumbLiteralAddress(fetch, op);
        if (budget < 2 or !code.contains(address)) return null;
        finishThumbLoad(self, @truncate(op >> 8), code.read(u32, address));
        return 2;
    }
    switch (op & 0xfe00) {
        0x5200, 0x5a00 => {
            const transfer = decodeThumbTransfer(self, op, op, fetch).?;
            return self.accessRam(bus, .work_and_video, .halfword, transfer.address, transfer.register, transfer.isLoad(), budget);
        },
        else => {},
    }
    switch (op & 0xf800) {
        0x9800, 0x8000 => {
            const transfer = decodeThumbTransfer(self, op, op, fetch).?;
            if (transfer.operation == .ldr)
                return self.accessRam(bus, .work, .word, transfer.address, transfer.register, true, budget);
            return self.accessRam(bus, .work_and_video, .halfword, transfer.address, transfer.register, false, budget);
        },
        else => return null,
    }
}

const ThumbStep = packed struct(u8) {
    // The runner charges Game Pak cycles after the handler returns.
    // ROM loads carry the number of halfword transfers. Taken branches carry
    // a loop candidate (a native byte length or a reserved value).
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
                        executeThumbLowAlu(cpu, prefix, prefix | (op & 0x3f)) catch unreachable;
                        return .{};
                    }
                    return executeRomThumb(cpu, bus, thumbOpcode(prefix), op);
                }
            }.run;
        }
    };
}

inline fn executeRomThumb(self: *Cpu, bus: anytype, comptime opcode: u16, op: u16) ThumbStep {
    // The runner checks its deadline after the complete instruction.
    const budget = std.math.maxInt(u8);
    if (opcode >= 0xD000 and opcode < 0xDE00 or opcode == 0xE000) {
        if (opcode != 0xE000 and !evaluateCondition(@truncate(opcode >> 8), self.readFlags())) return .{};
        const target = thumbBranchTarget(self.instruction_address + 4, op, opcode == 0xE000);
        var branch = branchRomThumb(self, bus, target);
        const counted = opcode == 0xd100 or opcode == 0xdb00 or opcode == 0xd300 or opcode == 0xdd00 or opcode == 0xd900;
        if (branch.flow != .branch) return branch;
        if (opcode == 0xd100 and op == word_copy.copy_branch and word_copy.startsCartridge(bus.rom, target)) {
            branch.cost = word_copy.cartridge_bytes;
        } else if (opcode == 0xd100 and op == halfword_fill.back_edge and halfword_fill.startsCartridge(bus.rom, target)) {
            branch.cost = halfword_fill.cartridge_candidate;
        } else if ((opcode == 0xe000 and op == remainder_loop.back_edge or
            opcode == 0xd200 and (op == 0xd202 or op == 0xd204)) and
            remainder_loop.starts(bus.rom, target))
        {
            branch.cost = remainder_loop.cartridge_candidate;
        } else if (opcode == 0xd000 and op == rng_wait_branch and startsRngWait(bus.rom, target)) {
            branch.cost = rng_wait_candidate;
        } else if (opcode == 0xd000 and op == counter_wait.back_edge and counter_wait.startsCartridge(bus.rom, target)) {
            branch.cost = counter_wait.cartridge_candidate;
        } else if (@import("jit/target.zig").supported and counted) {
            branch.cost = nativeLoopBytes(bus.rom, target, op, opcode == 0xd100);
        }
        return branch;
    }
    if (opcode == 0xF000) {
        thumbLinkPrefix(self, op);
        return .{};
    }
    if (opcode == 0xF800) {
        const link = (self.instruction_address +% 2) | 1;
        const branch = branchRomThumb(self, bus, thumbLinkTarget(self, op));
        if (branch.flow == .branch) self.writeGeneralRegister(link_register, link);
        return branch;
    }
    if (opcode == 0x4700) {
        const target = self.readRegister(@truncate(op >> 3));
        if (target & 1 == 0) return .{ .flow = .handoff };
        return branchRomThumb(self, bus, target & ~@as(u32, 1));
    }
    if (opcode == 0xB400 or opcode == 0xB500 or opcode == 0xBC00) {
        const cost = mappedRegisterTransfer(self, bus, op, true, opcode == 0xBC00, budget) orelse return .{ .flow = .handoff };
        return .{ .cost = @intCast(cost) };
    }
    if (opcode >= 0x4400 and opcode < 0x4700) {
        // High-register ADD and MOV may write PC. CMP only updates flags.
        if (opcode != 0x4500 and op & 0x87 == 0x87) return .{ .flow = .handoff };
        _ = executeThumbHighAlu(self, opcode, op);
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
    if (opcode == 0xC000 or opcode == 0xC800) {
        const load = opcode == 0xC800;
        if (mappedRegisterTransfer(self, bus, op, false, load, budget)) |cost| return .{ .cost = @intCast(cost) };
        // A single-register cartridge load uses the same fetch timing as LDR.
        const list: u8 = @truncate(op);
        if (!load or @popCount(list) != 1) return .{ .flow = .handoff };
        const destination: u3 = @intCast(@ctz(list));
        const base: u3 = @truncate(op >> 8);
        const address = self.registers[base];
        const result = loadCartridge(self, bus, .word, address & ~@as(u32, 3), destination);
        if (result.flow != .handoff and base != destination) self.registers[base] = address +% 4;
        return result;
    }
    if (opcode >= 0xB100) return .{ .flow = .handoff };
    if (opcode == 0x4800) {
        const address = thumbLiteralAddress(self.instruction_address + 4, op);
        return loadCartridge(self, bus, .word, address, @truncate(op >> 8));
    }
    if (decodeThumbTransfer(self, opcode, op, self.instruction_address +% 4)) |transfer| {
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
        const load = transfer.isLoad();
        const cycles = switch (transfer.width()) {
            inline else => |width| self.accessRam(
                bus,
                .work_and_video,
                width,
                transfer.address,
                transfer.register,
                load,
                budget,
            ) orelse {
                if (width == .halfword and transfer.address >> 24 == 5 and !bus.videoTimingMayStall(transfer.address)) {
                    const offset = transfer.address & 0x3fe;
                    if (load) {
                        const value = std.mem.readInt(u16, bus.palette[offset..][0..2], .little);
                        finishThumbLoad(self, transfer.register, width.loadValue(value, transfer.address));
                    } else {
                        bus.storePalette(u16, offset, @truncate(self.registers[transfer.register]));
                    }
                    return .{ .cost = 1 + @as(u6, @intFromBool(load)) };
                }
                if (width == .halfword and !load and !bus.videoTimingMayStall(transfer.address) and bus.tryWriteOam(u16, transfer.address, @truncate(self.registers[transfer.register])))
                    return .{ .cost = @intCast(timing.ramAccessCycles(u16, 7)) };
                if (load) return loadCartridge(self, bus, width, transfer.address, transfer.register);
                return .{ .flow = .handoff };
            },
        };
        return .{ .cost = @intCast(cycles) };
    }
    const before = self.internal_cycles;
    executeThumbLowAlu(self, opcode, op) catch return .{ .flow = .handoff };
    return .{ .cost = @intCast(self.internal_cycles - before) };
}

/// Return the backed loop length when a taken Thumb branch can enter a native loop.
inline fn nativeLoopBytes(rom: []const u8, target: u32, op: u16, comptime arithmetic: bool) u6 {
    const halfwords = 255 - @as(u8, @truncate(op));
    if (halfwords < native_loop.min_ops or halfwords > native_loop.max_ops) return 0;
    const len: u6 = @intCast(2 * halfwords);
    const off = target & 0x01ff_ffff;
    if (off + len > rom.len) return 0;
    const bytes = rom[off..][0..len];
    const candidate = if (arithmetic)
        std.mem.readInt(u16, bytes[bytes.len - 4 ..][0..2], .little) & 0xf8ff == 0x2800
    else
        conditional_loop.candidate(bytes);
    return if (candidate) len else 0;
}

inline fn branchRomThumb(self: *Cpu, bus: anytype, target: u32) ThumbStep {
    // The streamed refill needs two backed halfwords with the same wait states.
    if ((target ^ self.instruction_address) >> 25 != 0 or
        (target & 0x01FF_FFFF) + 4 > bus.rom.len or target & 0x1_FFFF == 0x1_FFFE)
        return .{ .flow = .handoff };
    self.instruction_address = target;
    return .{ .flow = .branch };
}

/// Transfer a complete register list within one RAM bank, or store it to video memory.
fn mappedRegisterTransfer(self: *Cpu, bus: anytype, op: u16, comptime stack: bool, comptime load: bool, budget: u64) ?u8 {
    var list: u8 = @truncate(op);
    const link = stack and op & 0x100 != 0;
    const count: u32 = @as(u32, @popCount(list)) + @intFromBool(link);
    if (count == 0) return null; // An empty list transfers PC.
    const base_reg: u4 = if (stack) stack_pointer else @as(u3, @truncate(op >> 8));
    const base = self.readRegister(base_reg);
    const push = stack and !load;
    const start = if (push) base -% (count * 4) else base;
    const region: u8 = @truncate(start >> 24);
    const vram = !stack and !load and region == 6;
    const oam = !stack and !load and region == 7;
    if (region != 2 and region != 3 and !vram and !oam) return null;
    const data_cycles = count * timing.ramAccessCycles(u32, region);
    const cycles = data_cycles + @intFromBool(load);
    if (cycles > budget) return null;
    const writeback = if (push) start else base +% (count * 4);
    if (oam and bus.videoTimingMayStall(start)) return null;
    if (oam and count == 1) {
        const reg: u3 = @intCast(@ctz(list));
        if (!bus.tryWriteOam(u32, start, self.registers[reg])) return null;
        self.writeGeneralRegister(base_reg, writeback);
        return @intCast(cycles);
    }
    const bytes = (if (oam) bus.mappedWordSpan(start & ~@as(u32, 3), count) else bus.ramWordSpan(start, count)) orelse return null;
    const update_base = !load or stack or list & (@as(u8, 1) << @as(u3, @truncate(base_reg))) == 0;
    var offset: usize = 0;
    while (list != 0) : (list &= list - 1) {
        const reg = @ctz(list);
        const word = bytes[offset..][0..4];
        if (load) {
            self.registers[reg] = std.mem.readInt(u32, word, .little);
        } else {
            const value = if (!stack and reg == base_reg and offset != 0) writeback else self.registers[reg];
            if (vram) {
                bus.storeMappedVram(u32, (start & ~@as(u32, 3)) + @as(u32, @intCast(offset)), word, value);
            } else {
                std.mem.writeInt(u32, word, value, .little);
            }
        }
        offset += 4;
    }
    if (link) std.mem.writeInt(u32, bytes[offset..][0..4], self.readRegister(link_register), .little);
    if (oam) bus.noteWordWrites(start);
    if (update_base) self.writeGeneralRegister(base_reg, writeback);
    if (region == 3) {
        bus.iwram_data_cycles += data_cycles;
        bus.noteIwramAccess(u32, start + count * 4 - 4, std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little));
    }
    self.internal_cycles += @intFromBool(load);
    return @intCast(cycles);
}

inline fn loadCartridge(
    self: *Cpu,
    bus: anytype,
    comptime op: Cpu.TransferOperation,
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
    finishThumbLoad(self, destination, op.loadValue(value, address));
    bus.next_rom_data_address = (aligned & ~@as(u32, 1)) + @max(2, @sizeOf(T));
    return .{ .flow = .rom_load, .cost = if (T == u32) 2 else 1 };
}

const ThumbRun = struct { loop_candidate: u6 = 0, backedge: bool = false, steps: usize = 0, cycles: u64 = 0, edge_cycles: u64 = 0 };

/// Sample a CPU halfword status read wholly inside the current device interval.
inline fn streamStatusRead(self: *Cpu, bus: anytype, op: u16, elapsed: u64, remaining: u64) ?ThumbStep {
    if (op & 0xF800 != 0x8800 and op & 0xFE00 != 0x5A00) return null;
    // Two Game Pak beats can each cost nine clocks plus a prefetch stop, followed by one internal clock.
    if (remaining <= 21) return null;
    const transfer = decodeThumbTransfer(self, op, op, self.instruction_address + 4).?;
    const address = transfer.address & ~@as(u32, 1);
    if (bus.readEndsBatch(address)) return null;
    const lcd = address == @TypeOf(bus.*).vcount_address;
    const value: u16 = if (lcd)
        @intCast(bus.peekPollOperand(address))
    else blk: {
        if (!bus.save.containsEeprom(bus.rom.len, address)) return null;
        // Timed CPU reads sample readiness after prior instructions have advanced the cartridge.
        bus.next_rom_data_address = address + 2;
        break :blk bus.save.eepromReadyAfter(bus.deferred_cycles + elapsed);
    };
    finishThumbLoad(self, transfer.register, Cpu.TransferOperation.halfword.loadValue(value, transfer.address));
    return if (lcd) .{ .cost = 2 } else .{ .flow = .rom_load, .cost = 1 };
}

/// Stream immutable cartridge instructions while fetch timing is predictable.
/// RAM operands can change on every visit. An access that can observe devices,
/// a complex control transfer or an unsupported opcode stays queued for step.
pub fn runRomThumb(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64) ThumbRun {
    var rng: RngWaitCache = .{};
    return runRomThumbToBackedge(self, bus, code, limit, deadline, &rng, false);
}

/// Optionally hand control back to the machine at a loop entry with a coherent pipeline.
pub fn runRomThumbToBackedge(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64, rng: *RngWaitCache, comptime probe: bool) ThumbRun {
    var total: ThumbRun = .{};
    while (true) {
        const part = streamRomThumb(self, bus, code, limit - total.steps, deadline - total.cycles, probe, false);
        total.steps += part.steps;
        total.cycles += part.cycles;
        total.edge_cycles = part.edge_cycles;
        total.backedge = part.backedge;
        if (part.loop_candidate == 0) return total;
        if (part.loop_candidate == rng_wait_candidate) {
            const extra = repeatRngWait(self, bus, code, limit - total.steps, deadline - total.cycles, rng);
            total.steps += extra.steps;
            total.cycles += extra.cycles;
            total.edge_cycles = extra.edge_cycles;
            total.backedge = false;
            if (total.steps == limit or extra.edge_cycles != 0) return total;
            continue;
        }
        const pc = self.instruction_address;
        const fifo = bus.cartridge_prefetch;
        const window: u2 = @truncate(pc >> 25);
        const sequential = timing.gamePakAccessCycles(u16, .sequential, bus.waitcnt, window);
        const prefetch = bus.prefetchEnabled();
        if ((!prefetch and fifo.next_address == null) or (prefetch and fifo.progress == 0 and !fifo.paused and !fifo.started and fifo.next_address == pc + 4 and fifo.halfword_cycles == sequential)) {
            const offset = @TypeOf(code).offset(pc);
            const internal_before = self.internal_cycles;
            const first = timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, window);
            const room = deadline - total.cycles;
            const left = limit - total.steps;
            const extra = if (part.loop_candidate == word_copy.cartridge_bytes) copy: {
                const copied = word_copy.repeatCartridge(self, bus, pc, left, room - 1, .{
                    .first = first,
                    .sequential = sequential,
                    .fifo = fifo,
                });
                break :copy native_loop.Run{ .steps = copied.steps, .cycles = copied.cycles, .fetch = copied.fetch };
            } else if (part.loop_candidate == halfword_fill.cartridge_candidate) fill: {
                const filled = halfword_fill.repeatCartridge(self, bus, pc, left, room - 1, first, sequential);
                break :fill native_loop.Run{ .steps = filled.steps, .cycles = filled.cycles, .fetch = filled.fetch };
            } else if (part.loop_candidate == counter_wait.cartridge_candidate) wait: {
                const repeated = counter_wait.repeatCartridge(self, bus, pc, left, room - 1, first, sequential);
                break :wait native_loop.Run{ .steps = repeated.steps, .cycles = repeated.cycles, .fetch = repeated.fetch };
            } else if (part.loop_candidate == remainder_loop.cartridge_candidate) remainder: {
                const reduced = remainder_loop.run(self, bus.rom, left, room - 1, .{
                    .first = first,
                    .sequential = sequential,
                    .prefetch = if (prefetch) &bus.cartridge_prefetch else null,
                });
                if (self.instruction_address != pc) {
                    const pair = code.read(u32, self.instruction_address);
                    self.pipeline = .{ @as(u16, @truncate(pair)), pair >> 16 };
                    bus.prefetch_word = (pair >> 16) * 0x0001_0001;
                }
                break :remainder native_loop.Run{ .steps = reduced.steps, .cycles = reduced.cycles, .fetch = reduced.fetch };
            } else if (@import("jit/target.zig").supported) native: {
                const bytes = code.bytes[offset..][0..part.loop_candidate];
                break :native if (bytes[bytes.len - 1] == 0xd1)
                    native_loop.run(self, bus, pc, bytes, left, room, first, sequential)
                else
                    conditional_loop.run(self, bus, pc, bytes, left, room, first, sequential);
            } else unreachable;
            const internal = self.internal_cycles - internal_before;
            bus.cpu_internal_cycles += internal;
            bus.bus_cycles += extra.cycles - internal;
            bus.rom_fetch_cycles += extra.fetch;
            total.steps += extra.steps;
            total.cycles += extra.cycles;
        }
        if (total.steps == limit or part.backedge) return total;
    }
}

const rng_wait_branch: u16 = 0xd0f2;
const rng_wait_tail = [_]u16{
    0x0400, 0x0b80, 0x2180, 0x0509, 0x1840, 0x6800, 0x9000, // Store the indexed ROM word on the stack.
    0x4805, 0x8800, 0x2800, rng_wait_branch, // Wait for a halfword flag written by an interrupt.
};
const rng_advance = [_]u16{
    0x4904, 0x880a, 0x206d, 0x4350, 0x4a03, 0x1880, 0x8008, 0x8808, 0x4770,
};
const rng_multiplier: u16 = 109;

pub const RngWaitCache = struct {
    key: u32 = 0,
    entry: Entry = undefined,

    const Entry = struct {
        waitcnt: u16,
        stack_region: u8,
        fifo: timing.CartridgePrefetch,
        latch: u32,
        nonsequential: bool,
        rom_data: ?u32,
        registers: [3]u32,
        cpsr: u32,
        link: u32,
        cycles: u64,
        bus_cycles: u64,
        internal: u64,
        rom_cycles: u64,
        iwram: u64,
    };
};

inline fn startsRngWait(rom: []const u8, pc: u32) bool {
    const offset = pc -% @import("bus.zig").rom_base;
    if (offset >= 0x0200_0000 or offset + 8 > rom.len) return false;
    return std.mem.readInt(u32, rom[offset + 4 ..][0..4], .little) == 0x0b80_0400;
}

fn thumbCodeMatches(rom: []const u8, offset: u32, comptime expected: []const u16) bool {
    const encoded = comptime blk: {
        var bytes: [expected.len * 2]u8 = undefined;
        for (expected, 0..) |op, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], op, .little);
        break :blk bytes;
    };
    return offset + encoded.len <= rom.len and std.mem.eql(u8, rom[offset..][0..encoded.len], &encoded);
}

/// Fold a wait that writes its updated random seed and an indexed ROM word every iteration.
noinline fn repeatRngWait(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64, cache: *RngWaitCache) ThumbRun {
    const steps = 2 + rng_wait_tail.len + rng_advance.len;
    const rom_base = @TypeOf(bus.*).rom_base;
    const pc = self.instruction_address;
    const offset = pc -% rom_base;
    const cached = cache.key == pc;
    if (limit < steps or (if (cached) deadline <= cache.entry.cycles else limit < 2 * steps or deadline < 256) or
        bus.rom.len < 0x40000 or
        bus.matrix != null or bus.observed_read != null or bus.immediate_dma_at != null or
        bus.dma_active or bus.rtcMinuteIrqEnabled() or offset >= 0x0200_0000 or
        !thumbCodeMatches(bus.rom, offset + 4, &rng_wait_tail)) return .{};
    const queue = self.pipeline orelse return .{};
    if (queue[0] & 0xf800 != 0xf000 or queue[1] & 0xf800 != 0xf800 or
        std.mem.readInt(u16, bus.rom[offset..][0..2], .little) != queue[0] or
        std.mem.readInt(u16, bus.rom[offset + 2 ..][0..2], .little) != queue[1]) return .{};
    const upper: i11 = @bitCast(@as(u11, @truncate(queue[0])));
    const target = pc +% 4 +% @as(u32, @bitCast(@as(i32, upper) << 12)) +% (queue[1] & 0x07ff) * 2;
    const target_offset = target -% rom_base;
    if (target_offset >= 0x0200_0000 or !thumbCodeMatches(bus.rom, target_offset, &rng_advance)) return .{};

    const flag_literal = thumbLiteralAddress(pc + 22, rng_wait_tail[7]) -% rom_base;
    const seed_literal = thumbLiteralAddress(target + 4, rng_advance[0]) -% rom_base;
    const increment_literal = thumbLiteralAddress(target + 12, rng_advance[4]) -% rom_base;
    if (@max(flag_literal, seed_literal, increment_literal) >= 0x0200_0000 or
        @max(flag_literal, seed_literal, increment_literal) + 4 > bus.rom.len) return .{};
    if (bus.gpioRegister(rom_base + flag_literal) or bus.gpioRegister(rom_base + seed_literal) or
        bus.gpioRegister(rom_base + increment_literal)) return .{};
    const flag_addr = std.mem.readInt(u32, bus.rom[flag_literal..][0..4], .little);
    const seed_addr = std.mem.readInt(u32, bus.rom[seed_literal..][0..4], .little);
    const increment: u16 = @truncate(std.mem.readInt(u32, bus.rom[increment_literal..][0..4], .little));
    const stack_addr = self.readRegister(stack_pointer);
    if ((flag_addr | seed_addr) & 1 != 0 or stack_addr & 3 != 0) return .{};
    const flag = bus.workRamBytes(u16, flag_addr) orelse return .{};
    const seed = bus.workRamBytes(u16, seed_addr) orelse return .{};
    const stack = bus.workRamBytes(u32, stack_addr) orelse return .{};
    if (seed == flag or std.mem.readInt(u16, flag, .little) != 0 or
        @intFromPtr(seed) & ~@as(usize, 3) == @intFromPtr(stack) or
        @intFromPtr(flag) & ~@as(usize, 3) == @intFromPtr(stack)) return .{};
    const state_before = std.mem.readInt(u16, seed, .little);
    const stack_region: u8 = @truncate(stack_addr >> 24);
    const entry = &cache.entry;
    if (cached and entry.waitcnt == bus.waitcnt and entry.stack_region == stack_region and
        entry.nonsequential == bus.next_fetch_nonsequential and entry.latch == bus.prefetch_word and
        entry.rom_data == bus.next_rom_data_address and std.meta.eql(entry.fifo, bus.cartridge_prefetch) and
        self.cpsr == entry.cpsr and self.readRegister(link_register) == entry.link and
        std.mem.eql(u32, self.registers[0..3], &entry.registers))
    {
        return applyRngWait(self, bus, seed, stack, seed_addr, flag_addr, state_before, increment, @min(limit / steps, (deadline - 1) / entry.cycles), entry);
    }
    if (limit < 2 * steps or deadline < 256) return .{};
    const next_seed = state_before *% rng_multiplier +% increment;
    if (bus.gpioRegister(rom_base + 4 * @as(u32, next_seed))) return .{};
    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const latch = bus.prefetch_word;
    const rom_data = bus.next_rom_data_address;
    const before = bus.bus_cycles;
    const before_internal = self.internal_cycles;
    const before_rom = bus.rom_fetch_cycles;
    const before_iwram = bus.iwram_data_cycles;
    const registers = self.registers[0..3].*;
    const cpsr = self.cpsr;
    const link = self.readRegister(link_register);
    var run = streamRomThumb(self, bus, code, steps, deadline, false, false);
    if (run.steps != steps or run.edge_cycles != 0 or self.instruction_address != pc or
        bus.next_fetch_nonsequential != nonsequential or bus.prefetch_word != latch or
        bus.next_rom_data_address != rom_data or !std.meta.eql(bus.cartridge_prefetch, fifo)) return run;

    const measured: RngWaitCache.Entry = .{
        .waitcnt = bus.waitcnt,
        .stack_region = stack_region,
        .fifo = fifo,
        .latch = latch,
        .nonsequential = nonsequential,
        .rom_data = rom_data,
        .registers = self.registers[0..3].*,
        .cpsr = self.cpsr,
        .link = self.readRegister(link_register),
        .cycles = run.cycles,
        .bus_cycles = bus.bus_cycles - before,
        .internal = self.internal_cycles - before_internal,
        .rom_cycles = bus.rom_fetch_cycles - before_rom,
        .iwram = bus.iwram_data_cycles - before_iwram,
    };
    if (std.mem.eql(u32, &registers, &measured.registers) and cpsr == measured.cpsr and link == measured.link) {
        cache.key = pc;
        entry.* = measured;
    }
    const capacity = @min((limit - steps) / steps, (deadline - 1 - run.cycles) / run.cycles);
    const extra = applyRngWait(self, bus, seed, stack, seed_addr, flag_addr, next_seed, increment, capacity, &measured);
    run.steps += extra.steps;
    run.cycles += extra.cycles;
    return run;
}

/// Each table lookup uses the same wait-state window. A GPIO access stays timed.
fn applyRngWait(self: *Cpu, bus: anytype, seed: *[2]u8, stack: *[4]u8, seed_addr: u32, flag_addr: u32, initial: u16, increment: u16, capacity: usize, measured: *const RngWaitCache.Entry) ThumbRun {
    const steps = 2 + rng_wait_tail.len + rng_advance.len;
    const rom_base = @TypeOf(bus.*).rom_base;
    var state = initial;
    var count: usize = 0;
    for (0..capacity) |_| {
        const next = state *% rng_multiplier +% increment;
        if (bus.gpioRegister(rom_base + 4 * @as(u32, next))) break;
        state = next;
        count += 1;
    }
    if (count == 0) return .{};

    const word_offset = 4 * @as(u32, state);
    std.mem.writeInt(u16, seed, state, .little);
    stack.* = bus.rom[word_offset..][0..4].*;
    if (seed_addr >> 24 == 3) bus.noteIwramAccess(u16, seed_addr, state);
    if (measured.stack_region == 3) bus.iwram_bus_word = std.mem.readInt(u32, stack, .little);
    if (flag_addr >> 24 == 3) bus.noteIwramAccess(u16, flag_addr, 0);
    const internal = measured.internal * count;
    self.internal_cycles += internal;
    bus.cpu_internal_cycles += internal;
    bus.bus_cycles += measured.bus_cycles * count;
    bus.rom_fetch_cycles += measured.rom_cycles * count;
    bus.iwram_data_cycles += measured.iwram * count;
    bus.dma_bus_word = null;
    return .{ .steps = steps * count, .cycles = measured.cycles * count };
}

test "Thumb RNG waits preserve stack writes and cartridge timing" {
    const Bus = @import("bus.zig");
    const Machine = @import("machine.zig");
    const pc = Bus.rom_base + 0x100;
    const seed = Bus.iwram_base + 0x800;
    const flag = seed + 6;
    const stack = Bus.ewram_base + 0x800;
    const increment = 0x3fd;
    const caller = [_]u16{ 0xf000, 0xf87e } ++ rng_wait_tail;
    const steps = 5 * (caller.len + rng_advance.len);
    var rom: [0x40000]u8 = undefined;
    for (&rom, 0..) |*byte, index| byte.* = @truncate(index ^ (index >> 8));
    for (caller, 0..) |op, i| std.mem.writeInt(u16, rom[0x100 + 2 * i ..][0..2], op, .little);
    for (rng_advance, 0..) |op, i| std.mem.writeInt(u16, rom[0x200 + 2 * i ..][0..2], op, .little);
    std.mem.writeInt(u32, rom[0x128..0x12c], flag, .little);
    std.mem.writeInt(u32, rom[0x214..0x218], seed, .little);
    std.mem.writeInt(u32, rom[0x218..0x21c], increment, .little);
    for ([_]u16{ 0, 1 << 14 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        bus.waitcnt = waitcnt;
        bus.writeData(u16, seed, 1234);
        machine.cpu.instruction_address = pc;
        machine.cpu.cpsr = 0x3f;
        machine.cpu.registers[stack_pointer] = stack;
        machine.cpu.refillThumbPipeline(bus);

        var reference = machine;
        for (0..steps) |_| try reference.stepTimed();
        const run = runRomThumb(&machine.cpu, bus, bus.codeMapping(.rom), steps, reference.elapsed_cycles + 1);
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
        var rng: RngWaitCache = .{};
        const folded = repeatRngWait(&machine.cpu, bus, bus.codeMapping(.rom), steps, reference.elapsed_cycles + 1, &rng);
        try std.testing.expectEqual(steps, folded.steps);
        try std.testing.expectEqual(pc, rng.key);
        var uncached: RngWaitCache = .{};
        var control = machine;
        const warm = repeatRngWait(&machine.cpu, bus, bus.codeMapping(.rom), steps, reference.elapsed_cycles + 1, &rng);
        const cold = repeatRngWait(&control.cpu, &control.bus, control.bus.codeMapping(.rom), steps, reference.elapsed_cycles + 1, &uncached);
        try std.testing.expectEqual(steps, warm.steps);
        try std.testing.expectEqualDeep(cold, warm);
        try std.testing.expectEqualDeep(control.cpu, machine.cpu);
        try std.testing.expectEqualDeep(control.bus, bus.*);
        const iteration_cycles = rng.entry.cycles;
        const iteration_steps = caller.len + rng_advance.len;
        const edge = repeatRngWait(&machine.cpu, bus, bus.codeMapping(.rom), iteration_steps, iteration_cycles, &rng);
        try std.testing.expectEqual(0, edge.steps);
        const timed = streamRomThumb(&control.cpu, &control.bus, control.bus.codeMapping(.rom), iteration_steps, iteration_cycles + 1, false, false);
        const single = repeatRngWait(&machine.cpu, bus, bus.codeMapping(.rom), iteration_steps, iteration_cycles + 1, &rng);
        try std.testing.expectEqual(iteration_steps, single.steps);
        try std.testing.expectEqual(iteration_cycles, single.cycles);
        try std.testing.expectEqualDeep(timed, single);
        try std.testing.expectEqualDeep(control.cpu, machine.cpu);
        try std.testing.expectEqualDeep(control.bus, bus.*);
    }
}

/// Continue past a status load when an EEPROM write has sent guest code into a polling loop.
pub noinline fn runEepromPoll(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64) ThumbRun {
    if (bus.rtcMinuteIrqEnabled()) return .{};
    const wait = [_]u8{
        0x08, 0x88, // LDRH r0,[r1].
        0x18, 0x40, // ANDS r0,r3.
        0x00, 0x28, // CMP r0,#0.
        0x08, 0xd1, // BNE to the ready handler.
        0x10, 0x78, // LDRB r0,[r2] reads the abort flag.
        0x00, 0x28, // CMP r0,#0.
        0xf8, 0xd0, // BEQ to the status read.
    };
    const steps = wait.len / 2;
    const offset = @TypeOf(code).offset(self.instruction_address);
    if (limit >= 2 * steps and bus.observed_read == null and
        offset + wait.len + 4 <= code.bytes.len and
        std.mem.eql(u8, code.bytes[offset..][0..wait.len], &wait))
    {
        const status = self.registers[1] & ~@as(u32, 1);
        const flag_region = self.registers[2] >> 24;
        if ((flag_region == 2 or flag_region == 3) and bus.save.containsEeprom(bus.rom.len, status))
            return repeatEepromWait(self, bus, code, limit, deadline, steps);
    }
    return streamRomThumb(self, bus, code, limit, deadline, false, true);
}

// The EEPROM flag and the RAM abort flag are stable through the bounded wait.
noinline fn repeatEepromWait(
    self: *Cpu,
    bus: anytype,
    code: anytype,
    limit: usize,
    deadline: u64,
    comptime steps: usize,
) ThumbRun {
    const pc = self.instruction_address;
    const initial_r0 = self.registers[0];
    const flags = self.cpsr;
    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const latch = bus.prefetch_word;
    const rom_data = bus.next_rom_data_address;
    const before_bus = bus.bus_cycles;
    const before_internal = self.internal_cycles;
    const before_rom = bus.rom_fetch_cycles;
    const before_iwram = bus.iwram_data_cycles;
    const before_ready = bus.save.eeprom.busy_cycles -| bus.deferred_cycles;
    var run = streamRomThumb(self, bus, code, steps, deadline, false, true);
    if (run.steps != steps or run.edge_cycles != 0 or run.cycles >= before_ready or
        self.instruction_address != pc or
        self.registers[0] != initial_r0 or self.cpsr != flags or
        bus.next_fetch_nonsequential != nonsequential or bus.prefetch_word != latch or
        bus.next_rom_data_address != rom_data or !std.meta.eql(bus.cartridge_prefetch, fifo))
    {
        return run;
    }
    const remaining = (@min(deadline, before_ready) -| 1) -| run.cycles;
    const repeats = @min((limit - steps) / steps, remaining / run.cycles);
    const internal = (self.internal_cycles - before_internal) * repeats;
    self.internal_cycles += internal;
    bus.cpu_internal_cycles += internal;
    bus.bus_cycles += (bus.bus_cycles - before_bus) * repeats;
    bus.rom_fetch_cycles += (bus.rom_fetch_cycles - before_rom) * repeats;
    bus.iwram_data_cycles += (bus.iwram_data_cycles - before_iwram) * repeats;
    run.cycles += run.cycles * repeats;
    run.steps += steps * repeats;
    return run;
}

// A cartridge Thumb instruction can fetch for ten clocks and push nine EWRAM
// words for another 54. Near a display DMA edge, use the timed bus for every beat.
const display_dma_thumb_guard = 64;

inline fn streamRomThumb(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64, comptime probe: bool, comptime save_pending: bool) ThumbRun {
    const stop_at = if (bus.hasDisplayDmaEnabled()) deadline -| display_dma_thumb_guard else deadline;
    if (stop_at == 0) return .{};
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
    // Keep sequential fetches independent of writes made by a branch handler.
    var cursor = pc;
    while (run.steps < limit and cursor <= last) {
        self.instruction_address = cursor;
        const address = cursor + 4;
        const op = std.mem.readInt(u16, code.bytes[cursor - base ..][0..2], .little);
        var executed = RomThumbDispatch(@TypeOf(bus)).table[op >> 6](self, bus, op);
        var data_first = first;
        if (executed.flow == .handoff) {
            if (!save_pending) break;
            executed = streamStatusRead(self, bus, op, run.cycles, deadline - run.cycles) orelse break;
            // EEPROM always uses Game Pak wait-state window 2, wherever the code executes.
            if (executed.flow == .rom_load) data_first = timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, 2);
        }
        const miss = if (nonsequential or address & 0x1_FFFF == 0) first else sequential;
        var fetch = if (!prefetch) miss else if (continues and address & 0x1_FFFF != 0)
            fifo.consume(u16, address, first)
        else
            fifo.fetch(u16, address, .sequential, miss, sequential, first, nonsequential);
        if (executed.flow == .branch) {
            cursor = self.instruction_address;
            const refill = first + sequential;
            fetch += if (prefetch) fifo.refill(u16, self.instruction_address, first, sequential) else refill;
            if (executed.cost != 0) {
                if (!save_pending and run.cycles + fetch < deadline and run.steps + 1 < limit) {
                    // Retire the taken branch and publish its refill before batching the loop.
                    run.loop_candidate = executed.cost;
                    run.backedge = probe and !prefetch;
                    fetch_total += fetch;
                    run.cycles += fetch;
                    run.steps += 1;
                    nonsequential = false;
                    continues = true;
                    break;
                }
                executed.cost = 0;
            }
        } else cursor += 2;
        var other: u8 = executed.cost;
        continues = executed.flow != .rom_load;
        if (!continues) {
            // After the opcode fetch, ROM data starts a new sequence on the 16-bit bus.
            other = 1 + fifo.stop() + data_first + (if (executed.cost == 2) sequential else 0);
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
        if (run.cycles >= stop_at) break;
        if (probe and executed.flow == .branch and cursor < address - 4 and !prefetch) {
            run.backedge = true;
            break;
        }
    }

    self.instruction_address = cursor;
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

// Each slot watches an aligned RAM word or the individual LCD register read by the loop.
const PollOperands = struct {
    addresses: [2]u32 = .{ 0, 0 },
    high_register: ?u4 = null,
    writes_link: bool = false,
    cacheable: bool = true,

    fn observe(self: *PollOperands, address: u32) void {
        for (&self.addresses) |*slot| {
            if (slot.* == address) return;
            if (slot.* == 0) {
                slot.* = address;
                return;
            }
        }
        self.cacheable = false;
    }

    fn observeHigh(self: *PollOperands, register: u4) void {
        if (self.high_register) |previous| {
            if (previous != register) self.cacheable = false;
        } else {
            self.high_register = register;
        }
    }

    inline fn sample(address: u32, bus: anytype) u32 {
        return if (address == 0) 0 else bus.peekPollOperand(address);
    }
};

// Local to one frame run so the ROM and the watched RAM cannot be replaced.
pub const PollCache = struct {
    const slot_count = 8;
    const Slot = std.math.IntFittingRange(0, slot_count - 1);

    // The frame runner sets the VBlank boundary. An isolated batch stays within one edge.
    frame_end: u64 = 0,
    rng_wait: RngWaitCache = .{},
    // Most frames visit few slots. Only the PC tags need initialization.
    pcs: [slot_count]u32 = @splat(0),
    // Thumb PCs are even. Bit zero marks a literal-load path proven to end before a back edge.
    literal_paths: [16]u32 = @splat(0),
    entries: [slot_count]Entry = undefined,

    pub const Entry = struct {
        const HighOperand = struct { register: u4, value: u32 };

        registers: [8]u32,
        high_operand: ?HighOperand,
        flags: u32,
        pipeline: ?[2]u32,
        fifo: timing.CartridgePrefetch,
        latch: u32,
        nonsequential: bool,
        next_rom_data_address: ?u32,
        waitcnt: u16,
        addresses: [2]u32,
        values: [2]u32,
        steps: usize,
        cycles: u64,
        internal: u64,
        rom: u64,
        iwram: u64,
        iwram_bus_word: u32,

        /// A complete cached iteration restores the CPU and fetch state and only advances counters.
        pub inline fn repeat(entry: *const Entry, cpu: *Cpu, bus: anytype, n: u64) void {
            const internal = entry.internal * n;
            cpu.internal_cycles += internal;
            bus.cpu_internal_cycles += internal;
            bus.bus_cycles += entry.cycles * n - internal;
            bus.rom_fetch_cycles += entry.rom * n;
            bus.iwram_data_cycles += entry.iwram * n;
        }

        fn watchesOnlyRam(entry: *const Entry) bool {
            // Zero is the unused second operand. Any LCD register requires the normal edge.
            return entry.addresses[0] != 0 and
                entry.addresses[0] < 0x0400_0000 and
                entry.addresses[1] < 0x0400_0000;
        }
    };
};

const PollRun = struct {
    instructions: usize = 0,
    cycles: u64 = 0,
    edge_cycles: u64 = 0,
    repeating_branch: bool = false,
    ram_slot: ?PollCache.Slot = null,
};

/// Run Thumb arithmetic, stable reads and short branches up to a device event.
/// The admitted instructions can change PC, the pipeline, flags and low registers.
pub fn runReadOnlyThumbUntil(self: *Cpu, bus: anytype, code: anytype, limit: usize, deadline: u64, cache: *PollCache) PollRun {
    const start_pc = self.instruction_address;
    const slot = (start_pc >> 1) % cache.entries.len;
    const entry = &cache.entries[slot];
    if (cache.pcs[slot] == start_pc and self.cpsr == entry.flags and bus.waitcnt == entry.waitcnt and
        bus.next_fetch_nonsequential == entry.nonsequential and bus.prefetch_word == entry.latch and
        bus.next_rom_data_address == entry.next_rom_data_address and (entry.iwram == 0 or bus.iwram_bus_word == entry.iwram_bus_word) and
        std.meta.eql(self.pipeline, entry.pipeline) and std.meta.eql(bus.cartridge_prefetch, entry.fifo) and
        std.mem.eql(u32, self.registers[0..8], &entry.registers) and
        (if (entry.high_operand) |operand|
            self.readRegister(operand.register) == operand.value
        else
            true) and
        (entry.addresses[0] == 0 or bus.peekPollOperand(entry.addresses[0]) == entry.values[0]) and
        (entry.addresses[1] == 0 or bus.peekPollOperand(entry.addresses[1]) == entry.values[1]))
    {
        const before_edge = (deadline - 1) / entry.cycles;
        // A one-instruction loop with no data reads can retire the crossing branch as well.
        const crosses = entry.steps == 1 and entry.addresses[0] == 0 and limit > before_edge and !bus.hasDisplayDmaEnabled();
        if (crosses) std.debug.assert(entry.rom == entry.cycles);
        const n = @min(limit / entry.steps, before_edge + @intFromBool(crosses));
        if (n != 0) {
            entry.repeat(self, bus, n);
            bus.dma_bus_word = null;
            return .{
                .instructions = entry.steps * n,
                .cycles = entry.cycles * n,
                .edge_cycles = if (crosses) entry.cycles else 0,
                .repeating_branch = crosses,
                .ram_slot = if (entry.watchesOnlyRam()) @intCast(slot) else null,
            };
        }
    }
    const queue = self.pipeline orelse return .{};
    const op: u16 = @truncate(queue[0]);
    const operation = pollOperation(op);
    if (operation == .other) return .{};
    if (operation == .link and !pollLinkInCartridge(self, code, op)) return .{};
    if (queue[0] & 0xf800 == 0x4800) {
        const tag = &cache.literal_paths[(start_pc >> 1) % cache.literal_paths.len];
        if (tag.* & ~@as(u32, 1) != start_pc) {
            const off = @TypeOf(code).offset(start_pc);
            const forward = off < code.bytes.len and onlyForwardPollPaths(code.bytes[off..]);
            tag.* = start_pc | @intFromBool(forward);
        }
        if (tag.* & 1 != 0 and !pollCallReturnsTo(code, self.readRegister(link_register))) {
            return .{};
        }
    }
    return learnThumbPoll(self, bus, code, limit, deadline, cache, slot);
}

/// A read-only path that must reach a handoff before any back edge cannot repeat.
fn onlyForwardPollPaths(bytes: []const u8) bool {
    const scan_limit = 32;
    var furthest: usize = 0;
    for (0..@min(bytes.len / 2, scan_limit)) |i| {
        const op = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
        const operation = pollOperation(op);
        if (operation == .other or operation == .link) {
            // A previous forward branch may skip this store or return.
            if (i >= furthest) return true;
        } else if (op >= 0xd000) {
            const target = thumbBranchTarget(@as(u32, @intCast(i * 2)) + 4, op, op >= 0xe000) / 2;
            if (target <= i or target >= scan_limit) return false;
            furthest = @max(furthest, target);
        }
    }
    return false;
}

// Keep the register and timing snapshots off the common cache-hit path.
noinline fn learnThumbPoll(
    self: *Cpu,
    bus: anytype,
    code: anytype,
    limit: usize,
    deadline: u64,
    cache: *PollCache,
    slot: usize,
) PollRun {
    const start_pc = self.instruction_address;
    const entry = &cache.entries[slot];
    var watched: PollOperands = .{};
    var registers = self.registers[0..8].*;
    var link = self.readRegister(link_register);
    var flags = self.cpsr;
    var pipeline = self.pipeline;
    var fifo = bus.cartridge_prefetch;
    var latch = bus.prefetch_word;
    var nonsequential = bus.next_fetch_nonsequential;
    var next_rom_data_address = bus.next_rom_data_address;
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
    var ram_slot: ?PollCache.Slot = null;
    const stop_at = if (bus.hasDisplayDmaEnabled()) deadline -| display_dma_thumb_guard else deadline;
    while (count < limit and cycles < stop_at) {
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
        if (!stepReadOnlyThumb(self, bus, code, op, deadline - cycles, &watched)) break;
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
            (!watched.writes_link or link == self.readRegister(link_register)) and
            std.meta.eql(self.pipeline, pipeline) and std.meta.eql(bus.cartridge_prefetch, fifo) and
            bus.next_fetch_nonsequential == nonsequential and bus.prefetch_word == latch and
            bus.next_rom_data_address == next_rom_data_address)
        {
            const iteration_cycles = cycles - loop_cycles;
            const iteration_steps = count - loop_steps;
            const repeats = @min((deadline - 1 - cycles) / iteration_cycles, (limit - count) / iteration_steps);
            if (repeats != 0 and watched.cacheable) {
                cache.pcs[slot] = start_pc;
                entry.* = .{
                    .registers = registers,
                    .high_operand = if (watched.high_register) |register|
                        .{ .register = register, .value = self.readRegister(register) }
                    else
                        null,
                    .flags = flags,
                    .pipeline = pipeline,
                    .fifo = fifo,
                    .latch = latch,
                    .nonsequential = nonsequential,
                    .next_rom_data_address = next_rom_data_address,
                    .waitcnt = bus.waitcnt,
                    .addresses = watched.addresses,
                    .values = .{
                        PollOperands.sample(watched.addresses[0], bus),
                        PollOperands.sample(watched.addresses[1], bus),
                    },
                    .steps = iteration_steps,
                    .cycles = iteration_cycles,
                    .internal = self.internal_cycles - loop_internal,
                    .rom = bus.rom_fetch_cycles - loop_rom,
                    .iwram = bus.iwram_data_cycles - loop_iwram,
                    .iwram_bus_word = bus.iwram_bus_word,
                };
                if (cache.frame_end != 0 and entry.watchesOnlyRam()) ram_slot = @intCast(slot);
            }
            bus.bus_cycles += (bus.bus_cycles - loop_bus) * repeats;
            bus.rom_fetch_cycles += (bus.rom_fetch_cycles - loop_rom) * repeats;
            bus.iwram_data_cycles += (bus.iwram_data_cycles - loop_iwram) * repeats;
            self.internal_cycles += (self.internal_cycles - loop_internal) * repeats;
            count += iteration_steps * repeats;
            cycles += iteration_cycles * repeats;
            if (ram_slot != null) break;
        }
        if (self.instruction_address == start_pc) {
            // Only the next complete iteration contributes operands to a new entry.
            watched = .{};
            // Entry flags and prefetch state may settle during the first iteration.
            registers = self.registers[0..8].*;
            link = self.readRegister(link_register);
            flags = self.cpsr;
            pipeline = self.pipeline;
            fifo = bus.cartridge_prefetch;
            latch = bus.prefetch_word;
            nonsequential = bus.next_fetch_nonsequential;
            next_rom_data_address = bus.next_rom_data_address;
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
    return .{
        .instructions = count,
        .cycles = cycles,
        .edge_cycles = if (cycles >= deadline) last else 0,
        .ram_slot = ram_slot,
    };
}

// Calls and returns are checked separately before changing the link register or PC.
inline fn pollOperation(op: u16) enum { compute, move_high, load, link, other } {
    return switch (op) {
        0x0000...0x43FF, 0x46C0, 0xD000...0xDDFF, 0xE000...0xE7FF => .compute,
        0x4640...0x4677 => .move_high, // MOV low register, r8-r14.
        0x4770, 0xF000...0xFFFF => .link, // BX LR and the halves of BL.
        0x4800...0x4FFF, 0x5600...0x5FFF, 0x6800...0x6FFF, 0x7800...0x7FFF, 0x8800...0x8FFF => .load,
        else => .other,
    };
}

// A tested subroutine result must branch back to the call on one of the outcomes.
fn pollCallReturnsTo(code: anytype, address: u32) bool {
    if (address & 1 == 0) return false;
    const pc = address & ~@as(u32, 1);
    if (!code.contains(pc -% 4) or !code.contains(pc +% 4)) return false;
    const compare = code.read(u16, pc);
    const branch = code.read(u16, pc + 2);
    return compare & 0xf800 == 0x2800 and (branch == 0xd0fb or branch == 0xd1fb);
}

fn pollLinkInCartridge(self: *Cpu, code: anytype, op: u16) bool {
    const pc = self.instruction_address;
    return switch (op >> 11) {
        0b11110 => self.pipeline.?[1] & 0xf800 == 0xf800 and pollCallReturnsTo(code, (pc +% 4) | 1),
        0b11111 => blk: {
            const target = thumbLinkTarget(self, op);
            break :blk pollCallReturnsTo(code, (pc +% 2) | 1) and
                code.contains(target) and code.contains(target +% 2);
        },
        else => pollCallReturnsTo(code, self.readRegister(link_register)),
    };
}

// RAM and display status remain stable until the deadline in this read-only run.
// A rejected instruction is left queued for the normal timed interpreter.
inline fn stepReadOnlyThumb(
    self: *Cpu,
    bus: anytype,
    code: anytype,
    op: u16,
    cycles_left: u64,
    watched: *PollOperands,
) bool {
    switch (pollOperation(op)) {
        .link => {
            if (!pollLinkInCartridge(self, code, op)) return false;
            watched.observeHigh(link_register);
            if (op != 0x4770) watched.writes_link = true;
            stepThumb(self, bus, op);
        },
        .move_high => {
            watched.observeHigh(@truncate(op >> 3));
            stepThumb(self, bus, op);
        },
        .compute => {
            // BLE and BLS encode the ordered backedges accepted by the record scanner.
            // Other branches and loop lengths stay on the normal poll-learning path.
            const ordered = op & 0xfbff;
            if (@import("jit/target.zig").supported and
                ordered >= 0xd9ff - native_loop.max_ops and ordered <= 0xd9ff - native_loop.min_ops)
            {
                const target = thumbBranchTarget(self.instruction_address + 4, op, false);
                if (nativeLoopBytes(bus.rom, target, op, false) != 0) return false;
            }
            stepThumb(self, bus, op);
        },
        .load => {
            const transfer = decodeThumbTransfer(self, op, op, self.instruction_address +% 4).?;
            const region = transfer.address >> 24;
            if (op & 0xf800 == 0x4800) {
                // A backed ROM literal is immutable. Keep the timed bus read, including prefetch.
                const offset = transfer.address & 0x01ff_ffff;
                if (region < 8 or region >= 0x0d or offset + 4 > bus.rom.len or
                    bus.matrix != null or bus.gpioRegister(transfer.address)) return false;
            } else if (region == 2 or region == 3) {
                watched.observe(transfer.address & ~@as(u32, 3));
            } else {
                if (transfer.operation != .ldrh and transfer.operation != .ldrb) return false;
                if (!@TypeOf(bus.*).canReadStableDisplay(transfer.address, cycles_left)) return false;
                watched.observe(transfer.address);
                advanceThumbPipeline(self, bus, self.instruction_address + 4);
                const value = if (transfer.operation == .ldrb)
                    bus.readStableDisplay(u8, transfer.address)
                else
                    bus.readStableDisplay(u16, transfer.address);
                finishThumbLoad(self, transfer.register, value);
                return true;
            }
            advanceThumbPipeline(self, bus, self.instruction_address + 4);
            executeThumbTransfer(self, bus, transfer);
        },
        .other => return false,
    }
    return true;
}

fn stepThumb(self: *Cpu, bus: anytype, instruction: u16) void {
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

pub inline fn stepThumbDecoded(self: *Cpu, bus: anytype, comptime opcode: u16, instruction: u16) void {
    const pc = self.instruction_address +% 4;
    if (decodeThumbTransfer(self, opcode, instruction, pc)) |transfer| {
        advanceThumbPipeline(self, bus, pc);
        executeThumbTransfer(self, bus, transfer);
        return;
    }
    const stack_transfer = opcode & 0xF600 == 0xB400;
    if (stack_transfer or opcode >> 12 == 0xC) {
        advanceThumbPipeline(self, bus, pc);
        executeThumbBlockTransfer(self, bus, instruction, stack_transfer);
        return;
    }
    var target: ?u32 = null;
    const software_interrupt = opcode >> 8 == 0xDF;
    // BX consumes only the source register field in the Thumb high-register format.
    const exchange = opcode >> 8 == 0x47;
    // The DE01 hardware trace records LR_und at the next Thumb halfword.
    if (opcode == 0xDE00) {
        advanceThumbPipeline(self, bus, pc);
        self.enterException(bus, .undefined_instruction, 0x04, self.instruction_address);
        return;
    }
    if (software_interrupt) {
        // Exception entry runs after the sequential Thumb fetch.
    } else if (exchange) {
        const source: u4 = @truncate(instruction >> 3);
        target = self.readRegister(source);
    } else if (opcode >> 10 == 0b010001) {
        target = executeThumbHighAlu(self, opcode, instruction);
    } else if (opcode >> 12 == 0xD) {
        const condition: u4 = @truncate(opcode >> 8);
        if (conditionPassed(condition, self.readFlags())) {
            target = thumbBranchTarget(pc, instruction, false);
        }
    } else switch (opcode >> 11) {
        0b11100 => target = thumbBranchTarget(pc, instruction, true),
        0b11110 => thumbLinkPrefix(self, instruction),
        0b11111 => {
            target = thumbLinkTarget(self, instruction);
            // Bit zero marks the return address as Thumb for BX.
            self.writeGeneralRegister(link_register, (self.instruction_address +% 2) | 1);
        },
        else => executeThumbLowAlu(self, opcode, instruction) catch {
            advanceThumbPipeline(self, bus, pc);
            self.enterException(bus, .undefined_instruction, 0x04, self.instruction_address);
            return;
        },
    }

    // A taken branch still performs the sequential fetch before refilling.
    advanceThumbPipeline(self, bus, pc);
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

    fn width(self: ThumbTransfer) Cpu.TransferOperation {
        return switch (self.operation) {
            .str, .ldr => .word,
            .strh, .ldrh => .halfword,
            .strb, .ldrb => .byte,
            .ldrsb => .signed_byte,
            .ldrsh => .signed_halfword,
        };
    }

    fn isLoad(self: ThumbTransfer) bool {
        return switch (self.operation) {
            .str, .strb, .strh => false,
            else => true,
        };
    }
};

inline fn thumbLiteralAddress(pc: u32, instruction: u16) u32 {
    return (pc & ~@as(u32, 3)) +% (@as(u32, @as(u8, @truncate(instruction))) * 4);
}

inline fn decodeThumbTransfer(self: *Cpu, opcode: u16, instruction: u16, pc: u32) ?ThumbTransfer {
    const low_register: u3 = @truncate(instruction);
    const high_register: u3 = @truncate(instruction >> 8);
    const base_register: u3 = @truncate(instruction >> 3);
    const offset: u32 = @as(u5, @truncate(instruction >> 6));
    const load = opcode & (1 << 11) != 0;
    const offset_word = @as(u32, @as(u8, @truncate(instruction))) * 4;
    return switch (opcode >> 12) {
        4 => if (load) .{
            .operation = .ldr,
            .address = thumbLiteralAddress(pc, instruction),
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
    finishThumbLoad(self, register, result);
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

inline fn executeThumbHighAlu(self: *Cpu, opcode: u16, instruction: u16) ?u32 {
    const operation: u2 = @truncate(opcode >> 8);
    std.debug.assert(operation != 3); // BX is dispatched separately.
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

pub inline fn executeThumbLowAlu(self: *Cpu, opcode: u16, instruction: u16) error{UnsupportedInstruction}!void {
    if (opcode >> 10 == 0b010000) {
        _ = executeThumbRegisterAlu(self, opcode, instruction, std.math.maxInt(u64)).?;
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

inline fn executeThumbRegisterAlu(self: *Cpu, opcode: u16, instruction: u16, budget: u64) ?u8 {
    const operation: u4 = @truncate(opcode >> 6);
    const source: u3 = @truncate(instruction >> 3);
    const destination: u3 = @truncate(instruction);
    const left = self.readRegister(destination);
    const right = self.readRegister(source);
    var internal: u8 = 0;
    var flags = self.readFlags();
    const result: u32 = switch (operation) {
        0, 8 => left & right, // AND, TST.
        1 => left ^ right, // EOR.
        2, 3, 4, 7 => blk: {
            if (budget < 1) return null;
            internal = 1;
            const kind: u2 = if (operation == 7) 3 else @intCast(operation - 2);
            const shifted = arm.shiftedRegisterOperand(self, .{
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
            internal = timing.multiplyCycles(left, true);
            if (internal > budget) return null;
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
    self.internal_cycles += internal;
    return internal;
}
