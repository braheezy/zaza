const std = @import("std");
const Bus = @import("../core/bus.zig");
const Cpu = @import("../core/cpu.zig");
const Machine = @import("../core/machine.zig");
const timing = @import("../core/timing.zig");

/// Select the idle-loop optimization only for a verified cartridge revision.
pub const Profile = enum {
    standard,
    advance_wars_2_usa,
    advance_wars_usa,

    // This read ends an ordinary batch so the scheduler can inspect the next guest PC.
    pub fn observedRead(profile: Profile) ?u32 {
        return switch (profile) {
            .standard => null,
            .advance_wars_usa, .advance_wars_2_usa => Bus.keyinput_address,
        };
    }

    pub fn detect(rom: []const u8) Profile {
        for (revisions) |revision| {
            if (rom.len != revision.size or !std.mem.eql(u8, rom[0xAC..0xB0], revision.code))
                continue;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(rom, &digest, .{});
            if (std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), revision.sha256)) return revision.profile;
        }
        return .standard;
    }
};

const Revision = struct {
    profile: Profile,
    code: *const [4]u8,
    size: usize,
    sha256: *const [64]u8,
};

const revisions = [_]Revision{ .{
    .profile = .advance_wars_2_usa,
    .code = "AW2E",
    .size = 8 * 1024 * 1024,
    .sha256 = "ef3cc89273f9df88020f07751ea6306b25c39df01893822fe431550eedf9b134",
}, .{
    .profile = .advance_wars_usa,
    .code = "AWRE",
    .size = 4 * 1024 * 1024,
    .sha256 = "72f5ad9283aa709ee9c5f2cc277a281753a86cd73c920d93e7e0f656d1261cdb",
} };

const max_steps = 31;
const max_cycles = 156;

const PollLayout = struct {
    key_sampled: u32,
    key_return: u32,
    literal_load: u16,
    flag_offset: usize,
    callback_offset: u32,
    stack_offset: u32,
};

fn pollLayout(comptime profile: Profile) PollLayout {
    return switch (profile) {
        .advance_wars_usa => .{
            .key_sampled = 0x0803_87fe,
            .key_return = 0x0803_87ed,
            .literal_load = 0x4a06,
            .flag_offset = 0x4434,
            .callback_offset = 0x4478,
            .stack_offset = 4,
        },
        .advance_wars_2_usa => .{
            .key_sampled = 0x0803_6e1e,
            .key_return = 0x0803_6e0d,
            .literal_load = 0x4a0b,
            .flag_offset = 0x4094,
            .callback_offset = 0x40ec,
            .stack_offset = 0,
        },
        .standard => unreachable,
    };
}

const Loop = struct {
    steps: u8,
    cycles: u8,
    callback: u32,
    flag: u8,
    keys: u32,
    sp: u32,
    r5: u32,
    cpsr: u32,
};

// The busy callback returns immediately while its flag is set. The keypad
// call restores the saved LR after each pass. Check the stack slots both use.
pub fn advanceWarsLoop(comptime profile: Profile, cpu: *const Cpu, bus: *const Bus) ?Loop {
    const layout = pollLayout(profile);
    if (cpu.instruction_address != layout.key_sampled) return null;
    const regs = &cpu.registers;
    const keys: u32 = @as(u10, ~bus.pressed_buttons);
    const flag = bus.iwram[layout.flag_offset];
    if (flag == 0 or keys & 0xF == 0 or
        cpu.cpsr & 0xF000_003F != 0x2000_003F or
        regs[0] != Bus.keyinput_address or regs[1] != keys or regs[2] != 0x03FF or
        regs[4] != Bus.iwram_base + layout.callback_offset or regs[14] != layout.key_return)
        return null;
    const sp = regs[13];
    if (sp & 3 != 0 or sp < 0x0300_7008 or sp > 0x0300_7FFC or
        bus.iwramWord(sp) != regs[14] or
        bus.iwramWord(sp - (8 - layout.stack_offset)) != regs[4] or
        (layout.stack_offset == 0 and bus.iwramWord(sp - 4) != regs[5])) return null;

    // Measured and checked against single stepping at this WAITCNT and FIFO
    // phase. Both paths restore the same instruction queue, latches and flags.
    const queue = cpu.pipeline orelse return null;
    const fifo = bus.cartridge_prefetch;
    if (bus.waitcnt != 0x45B7 or fifo.next_address != layout.key_sampled + 4 or
        fifo.halfword_cycles != 2 or fifo.progress != 2 or !fifo.started or fifo.paused or !bus.next_fetch_nonsequential or
        queue[0] != layout.literal_load or queue[1] != 0x1C10 or
        bus.prefetch_word != 0x1C10_1C10 or
        bus.next_rom_data_address != null or bus.dma_bus_word != null or
        bus.sound_dma_requests != 0 or bus.timer_elapsed != 0) return null;

    const callback = bus.iwramWord(regs[4]);
    const steps: u8, const cycles: u8 = switch (profile) {
        .advance_wars_usa => if (callback == 0x0803_83cd or callback == 0x0803_8539)
            .{ 29, 141 }
        else
            return null,
        .advance_wars_2_usa => switch (callback) {
            0x0803_68e9 => .{ 29, 143 },
            0x0803_69bd => .{ 31, 156 },
            else => return null,
        },
        .standard => unreachable,
    };
    return .{
        .steps = steps,
        .cycles = cycles,
        .callback = callback,
        .flag = flag,
        .keys = keys,
        .sp = sp,
        .r5 = regs[5],
        .cpsr = cpu.cpsr,
    };
}

// These are all the CPU and memory locations written by either busy loop.
// The three adjacent stack words can also be observed by DMA midway through a pass.
const Phase = struct {
    registers: [7]u32,
    pc: u32,
    cpsr: u32,
    queue: [2]u32,
    stack: [12]u8,
    fifo: timing.CartridgePrefetch,
    next_data: ?u32,
    open_bus: u32,
    iwram_lanes: @import("../core/irq_memory.zig").IwramLanes,
    nonsequential: bool,
    // Cumulative bus, internal, ROM fetch and IWRAM data cycles at this boundary.
    cost: @Vector(4, u8),

    const written = [_]usize{ 0, 1, 2, 4, 5, 13, 14 };
    fn counters(cpu: *const Cpu, bus: *const Bus) @Vector(4, u64) {
        return .{ bus.bus_cycles, cpu.internal_cycles, bus.rom_fetch_cycles, bus.iwram_data_cycles };
    }

    fn capture(cpu: *const Cpu, bus: *const Bus, stack: usize, base: @Vector(4, u64), lanes: @import("../core/irq_memory.zig").IwramLanes) Phase {
        var registers: [written.len]u32 = undefined;
        inline for (written, 0..) |r, i| registers[i] = cpu.registers[r];
        return .{
            .registers = registers,
            .pc = cpu.instruction_address,
            .cpsr = cpu.cpsr,
            .queue = cpu.pipeline.?,
            .stack = bus.iwram[stack..][0..12].*,
            .fifo = bus.cartridge_prefetch,
            .next_data = bus.next_rom_data_address,
            .open_bus = bus.prefetch_word,
            .iwram_lanes = lanes,
            .nonsequential = bus.next_fetch_nonsequential,
            .cost = @intCast(counters(cpu, bus) - base),
        };
    }

    fn apply(self: *const Phase, cpu: *Cpu, bus: *Bus, stack: usize, comptime offset: u32) void {
        inline for (written, 0..) |r, i| cpu.registers[r] = self.registers[i];
        cpu.instruction_address = self.pc;
        cpu.cpsr = self.cpsr;
        cpu.pipeline = self.queue;
        bus.iwram[stack + offset ..][0 .. 12 - offset].* = self.stack[offset..].*;
        bus.cartridge_prefetch = self.fifo;
        bus.next_rom_data_address = self.next_data;
        bus.prefetch_word = self.open_bus;
        bus.next_fetch_nonsequential = self.nonsequential;
    }

    fn elapsed(self: *const Phase) u8 {
        return self.cost[0] + self.cost[1];
    }
};

// Local to one frame run. Only verified callbacks can enter this trace.
pub const AdvanceWarsPollTrace = struct {
    loop: ?Loop = null,
    next: ?u8 = null,
    check_fetch: bool = false,
    phases: [max_steps + 1]Phase = undefined,
    // For each cycle, the first instruction boundary at or after it.
    boundary: [max_cycles]u8 = undefined,

    const Run = struct { instructions: usize, cycles: u64 = 0, edge_cycles: u8 = 0 };

    // A DMA stall leaves the CPU registers and instruction queue untouched,
    // but the transfer can replace any RAM input and disturb Game Pak timing.
    pub fn afterDma(
        self: *AdvanceWarsPollTrace,
        comptime profile: Profile,
        bus: *const Bus,
        phase: u8,
    ) void {
        const loop = self.loop.?;
        const stack = loop.sp - Bus.iwram_base - 8;
        const layout = pollLayout(profile);
        const offset = layout.stack_offset;
        if (bus.waitcnt != 0x45B7 or @as(u10, ~bus.pressed_buttons) != loop.keys or
            bus.iwram[layout.flag_offset] != loop.flag or
            bus.iwramWord(Bus.iwram_base + layout.callback_offset) != loop.callback or
            !std.mem.eql(u8, bus.iwram[stack + offset ..][0 .. 12 - offset], self.phases[phase].stack[offset..])) return;
        self.next = phase;
        self.check_fetch = true;
    }

    fn recordPass(self: *AdvanceWarsPollTrace, machine: *Machine, loop: Loop) !void {
        // Learn one uninterrupted pass using the same timed instructions as
        // the reference runner. All subsequent uses share its checked inputs.
        self.loop = loop;
        const stack = loop.sp - Bus.iwram_base - 8;
        const base = Phase.counters(&machine.cpu, &machine.bus);
        const memory = @import("../core/irq_memory.zig");
        var recorder: memory.Recorder = .{ .bus = &machine.bus };
        self.phases[0] = Phase.capture(&machine.cpu, &machine.bus, stack, base, .{});
        for (1..@as(usize, loop.steps) + 1) |i| {
            recorder.step = @intCast(i - 1);
            try machine.recordIrqInstruction(&recorder);
            const lanes = memory.IwramLanes.fromLog(recorder.log[0..recorder.len]);
            self.phases[i] = Phase.capture(&machine.cpu, &machine.bus, stack, base, lanes);
            @memset(self.boundary[self.phases[i - 1].elapsed()..self.phases[i].elapsed()], @intCast(i));
        }
        std.debug.assert(self.phases[loop.steps].elapsed() == loop.cycles);
        self.next = 0;
    }

    pub fn run(
        self: *AdvanceWarsPollTrace,
        comptime profile: Profile,
        machine: *Machine,
        next: ?u8,
        limit: usize,
        interval: u64,
    ) !?Run {
        const start = next orelse blk: {
            self.check_fetch = false;
            const loop = advanceWarsLoop(profile, &machine.cpu, &machine.bus) orelse return null;
            if (self.loop == null or !std.meta.eql(loop, self.loop.?)) {
                if (interval <= loop.cycles or limit < loop.steps) return null;
                try self.recordPass(machine, loop);
                return .{ .instructions = loop.steps };
            }
            break :blk 0;
        };

        const loop = self.loop.?;
        const origin = &self.phases[start];
        const display_dma = machine.bus.hasDisplayDmaEnabled();
        if (self.check_fetch) {
            const bus = &machine.bus;
            if (bus.dma_bus_word != null or bus.prefetch_word != origin.open_bus or
                bus.next_fetch_nonsequential != origin.nonsequential or
                bus.next_rom_data_address != origin.next_data or
                !std.meta.eql(bus.cartridge_prefetch, origin.fifo))
            {
                // Pay the real refill cost until the ordinary fetch stream rejoins
                // the recorded phase. The scheduler still handles every intervening event.
                const before = machine.elapsed_cycles;
                try machine.stepTimed();
                if (!display_dma or machine.elapsed_cycles - before < interval) {
                    self.next = if (start + 1 == loop.steps) 0 else start + 1;
                }
                return .{ .instructions = 1 };
            }
            self.check_fetch = false;
        }
        // Round the deadline up to the instruction that observes it. Treat the
        // repeated passes as one sequence, then clip to the caller's step limit.
        const last_cycle = origin.elapsed() + interval - 1;
        const cycle_in_loop: usize = @intCast(last_cycle % loop.cycles);
        const edge_step = (last_cycle / loop.cycles) * loop.steps + self.boundary[cycle_in_loop];
        // A display request can interrupt the crossing instruction before retirement.
        const stop_step = edge_step - @intFromBool(display_dma);
        if (stop_step == start) return null;
        const absolute_step = start + @min(limit, stop_step - start);
        const laps = absolute_step / loop.steps;
        // Each lap ends with the KEYINPUT load at the sampling boundary.
        if (laps != 0) machine.bus.input_polled = true;
        const end: u8 = @intCast(absolute_step % loop.steps);
        const dest = &self.phases[end];
        const Costs = @Vector(4, u64);
        const lap_cost: Costs = self.phases[loop.steps].cost;
        const total = lap_cost * @as(Costs, @splat(laps)) +
            @as(Costs, dest.cost) - @as(Costs, origin.cost);
        dest.apply(
            &machine.cpu,
            &machine.bus,
            loop.sp - Bus.iwram_base - 8,
            pollLayout(profile).stack_offset,
        );
        if (laps != 0) {
            const tail = self.phases[loop.steps].iwram_lanes.since(if (laps == 1) start else 0);
            tail.apply(&machine.bus);
            dest.iwram_lanes.apply(&machine.bus);
        } else {
            dest.iwram_lanes.since(start).apply(&machine.bus);
        }
        machine.bus.bus_cycles += total[0];
        machine.cpu.internal_cycles += total[1];
        machine.bus.cpu_internal_cycles += total[1];
        machine.bus.rom_fetch_cycles += total[2];
        machine.bus.iwram_data_cycles += total[3];
        self.next = end;
        const i = if (end == 0) loop.steps else end;
        // Advance the final instruction separately so device service observes
        // the same bus beat and timer state as timed execution.
        return .{
            .instructions = @intCast(absolute_step - start),
            .cycles = total[0] + total[1],
            .edge_cycles = if (absolute_step == edge_step) self.phases[i].elapsed() - self.phases[i - 1].elapsed() else 0,
        };
    }
};

test "a modified cartridge with the same size and game code keeps standard execution" {
    const rom = try std.testing.allocator.alloc(u8, revisions[0].size);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    @memcpy(rom[0xAC..0xB0], revisions[0].code);
    try std.testing.expectEqual(Profile.standard, Profile.detect(rom));
    try std.testing.expectEqual(Profile.standard, Profile.detect(rom[0..4]));
}
