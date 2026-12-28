//! Reuses the verified effects of a recurring IRQ vector prefix across device intervals.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const memory = @import("irq_memory.zig");

const word_update = @import("irq_word_update.zig");

const minimum = 6;
const maximum = 96;

const BusState = struct {
    prefetch: @FieldType(Bus, "cartridge_prefetch"),
    next_data: ?u32,
    nonsequential: bool,
    fetch: u32,
    bios_fetch: u32,
    dma_word: ?u32,
    cpu_data_latch: ?u32,
    ie: u16,
    flags: u16,
    ime: bool,
    irq_release_mask: u3,

    fn get(bus: *const Bus) BusState {
        return .{
            .prefetch = bus.cartridge_prefetch,
            .next_data = bus.next_rom_data_address,
            .nonsequential = bus.next_fetch_nonsequential,
            .fetch = bus.prefetch_word,
            .bios_fetch = bus.bios_fetch_word,
            .dma_word = bus.dma_bus_word,
            .cpu_data_latch = bus.cpu_data_latch,
            .ie = bus.irq_enable,
            .flags = bus.irq_flags,
            .ime = bus.ime_enabled,
            .irq_release_mask = bus.irq_release_mask,
        };
    }

    fn apply(self: BusState, bus: *Bus, cycles: u64) void {
        bus.cartridge_prefetch = self.prefetch;
        bus.next_rom_data_address = self.next_data;
        bus.next_fetch_nonsequential = self.nonsequential;
        bus.prefetch_word = self.fetch;
        bus.bios_fetch_word = self.bios_fetch;
        bus.dma_bus_word = self.dma_word;
        bus.cpu_data_latch = self.cpu_data_latch;
        bus.irq_enable = self.ie;
        bus.irq_flags = self.flags;
        bus.ime_enabled = self.ime;
        bus.deferred_cycles = cycles;
        // The pulse is the state at the end of the replay, so materialize the
        // replay's device clocks before restoring it.
        if (self.irq_release_mask != 0) {
            bus.flushDeferred();
            bus.irq_release_mask = self.irq_release_mask;
        }
    }
};

fn sameCpu(a: *const Cpu, b: *const Cpu) bool {
    // Internal cycles are applied as a delta. The vector PC was checked by the caller.
    return a.cpsr == b.cpsr and std.meta.eql(a.pipeline, b.pipeline) and
        std.mem.eql(u32, &a.registers, &b.registers) and std.mem.eql(u32, &a.spsr, &b.spsr) and
        std.meta.eql(a.banked, b.banked);
}

const Counters = struct {
    bus: u64,
    internal: u64,
    rom: u64,
    iwram: u64,
    fn get(b: *const Bus) Counters {
        return .{
            .bus = b.bus_cycles,
            .internal = b.cpu_internal_cycles,
            .rom = b.rom_fetch_cycles,
            .iwram = b.iwram_data_cycles,
        };
    }

    fn since(end: Counters, start: Counters) Counters {
        return .{
            .bus = end.bus - start.bus,
            .internal = end.internal - start.internal,
            .rom = end.rom - start.rom,
            .iwram = end.iwram - start.iwram,
        };
    }

    fn apply(v: Counters, b: *Bus) void {
        b.bus_cycles += v.bus;
        b.cpu_internal_cycles += v.internal;
        b.rom_fetch_cycles += v.rom;
        b.iwram_data_cycles += v.iwram;
    }

    fn repeat(v: Counters, b: *Bus, count: u64) void {
        b.bus_cycles += v.bus * count;
        b.cpu_internal_cycles += v.internal * count;
        b.rom_fetch_cycles += v.rom * count;
        b.iwram_data_cycles += v.iwram * count;
    }
};

const DisplayPoll = struct {
    const Loop = struct {
        cpu: Cpu,
        bus_state: BusState,
        waitcnt: u16,
        status: u16,
        steps: u8,
        cycles: u64,
        costs: Counters,
        ram: memory.Effects,
        iwram_lanes: memory.IwramLanes,
    };

    // Visible, HBlank and VBlank intervals can each leave a different value in the guest.
    loops: [4]Loop = undefined,
    valid: [4]bool = @splat(false),
    attempts: [4]u8 = @splat(0),
    candidate_pc: [4]u32 = @splat(0),
    candidate_input: [4]u32 = @splat(0),
    attempt_frame: [4]u64 = @splat(0),

    pub inline fn starts(queue: [2]u32) bool {
        // PUSH; LSLS at the entry to a Thumb register dispatcher.
        return queue[0] == 0xb570 and queue[1] == 0x0400;
    }

    pub noinline fn run(self: *DisplayPoll, m: anytype, limit: usize, interval: u64) !usize {
        const b = &m.bus;
        if (limit < minimum or interval < 128 or b.matrix != null or b.rtc != null or
            b.dma_active or b.observed_read != null or b.sound_dma_requests != 0 or
            b.timer_elapsed != 0 or b.irqControlPending()) return 0;
        const pc = m.cpu.instruction_address;
        const offset = pc & 0x01ff_ffff;
        if (pc >= 0x0d00_0000 or offset + 10 > b.rom.len or
            !std.mem.eql(u8, b.rom[offset + 4 ..][0..6], &.{ 0x01, 0x0c, 0, 0x23, 0x0a, 0x48 }))
            return 0; // LSRS; MOVS; LDR literal.
        const status = b.dispstat;
        const slot: u2 = @truncate(status);
        const loop = &self.loops[slot];
        if (self.valid[slot] and loop.cpu.instruction_address == pc and loop.status == status and
            loop.waitcnt == b.waitcnt and sameCpu(&loop.cpu, &m.cpu))
        {
            const count = @min((interval - 1) / loop.cycles, limit / loop.steps);
            if (count == 0) return 0;
            if (std.meta.eql(loop.bus_state, BusState.get(b)) and loop.ram.mismatch(b) == null) {
                const cycles = count * loop.cycles;
                loop.ram.apply(b);
                loop.iwram_lanes.apply(b);
                loop.costs.repeat(b, count);
                m.cpu.internal_cycles += loop.costs.internal * count;
                m.elapsed_cycles += cycles;
                b.deferred_cycles = cycles;
                return count * loop.steps;
            }
        }
        const input = m.cpu.registers[0];
        if (self.candidate_pc[slot] != pc or self.candidate_input[slot] != input) {
            self.candidate_pc[slot] = pc;
            self.candidate_input[slot] = input;
            self.attempts[slot] = 0;
            return 0;
        }
        // Leave short intervals to the ordinary runner when there is room for a probe
        // but little room to reuse it. A new frame can have a different dispatcher state.
        const training_window = if (self.valid[slot]) loop.cycles + 64 else 256;
        if (interval < training_window) return 0;
        const frame = m.elapsed_cycles / @import("timing.zig").cycles_per_frame;
        if (self.attempt_frame[slot] != frame) {
            self.attempt_frame[slot] = frame;
            self.attempts[slot] = 0;
        }
        if (self.attempts[slot] >= 8) return 0;
        self.attempts[slot] += 1;
        return self.learn(slot, m, limit, interval);
    }

    fn learn(self: *DisplayPoll, slot: u2, m: anytype, limit: usize, interval: u64) !usize {
        const b = &m.bus;
        const before = m.cpu;
        const initial = BusState.get(b);
        const counters = Counters.get(b);
        const start = m.elapsed_cycles;
        const status = b.dispstat;
        var recorder: memory.Recorder = .{ .bus = b, .observe_display_status = true };
        b.batch_deadline = 0;
        for (0..@min(limit, maximum)) |index| {
            recorder.step = @intCast(index);
            try m.recordIrqInstruction(&recorder);
            const cycles = m.elapsed_cycles - start;
            if (!recorder.eligible or cycles >= interval) return index + 1;
            if (m.cpu.instruction_address != before.instruction_address) continue;
            if (index + 1 >= minimum and recorder.display_status == status and
                sameCpu(&before, &m.cpu) and std.meta.eql(initial, BusState.get(b)))
            {
                // The deadline precedes any change to DISPSTAT or asynchronous RAM write.
                var effects: memory.Effects = undefined;
                if (effects.compile(recorder.log[0..recorder.len]) and
                    effects.mismatch(b) == null)
                {
                    self.loops[slot] = .{
                        .cpu = before,
                        .bus_state = initial,
                        .waitcnt = b.waitcnt,
                        .status = status,
                        .steps = @intCast(index + 1),
                        .cycles = cycles,
                        .costs = Counters.get(b).since(counters),
                        .ram = effects,
                        .iwram_lanes = memory.IwramLanes.fromLog(recorder.log[0..recorder.len]),
                    };
                    self.valid[slot] = true;
                    self.attempts[slot] = 0;
                }
            }
            return index + 1;
        }
        return @min(limit, maximum);
    }
};

const Entry = struct {
    before: Cpu,
    after: Cpu,
    initial: BusState,
    final: BusState,
    waitcnt: u16,
    steps: u8,
    cycles: u64,
    costs: Counters,
    ram: memory.Effects,
    iwram_lanes: memory.IwramLanes,
    update: ?word_update.Update,
};

/// Entries belong to one immutable cartridge and BIOS. Each replay validates mutable inputs.
pub const Cache = struct {
    entries: [4]Entry = undefined,
    len: usize = 0,
    last_return: ?u32 = null,
    // Once full, the low five bits count excess misses and the high bits rotate replacements.
    // Until then this counter limits attempts to fill the initial slots.
    attempts: u8 = 0,
    templates: [2]Template = undefined,
    template_count: usize = 0,
    template_attempts: u8 = 0,
    display_poll: DisplayPoll = .{},

    pub inline fn startsDisplayPoll(queue: [2]u32) bool {
        return DisplayPoll.starts(queue);
    }

    pub fn run(self: *Cache, m: anytype, budget: usize, interval: u64) !usize {
        const b = &m.bus;
        // A changing return PC selects templates that preserve live foreground inputs.
        const return_link = m.cpu.banked.irq[1];
        const different = self.last_return != return_link;
        const seen = self.last_return != null;
        self.last_return = return_link;
        // The recorder stops at GPIO accesses. The scheduler's device
        // deadline does not include clock minute IRQs.
        if (m.cpu.mode() != .irq or !m.cpu.inArmState() or !m.cpu.irqMasked() or b.bios == null or
            b.matrix != null or b.rtcMinuteIrqEnabled() or b.dma_active or b.sound_dma_requests != 0 or
            b.timer_elapsed != 0 or b.observed_read != null or b.irqControlPending()) return 0;
        const initial = BusState.get(b);
        if (different) {
            if (!seen) return 0;
            const steps = self.replayTemplate(m, initial, budget, interval);
            if (steps != 0) return steps;
            if (self.template_count == self.templates.len or self.template_attempts >= 4 or budget < minimum) return 0;
            self.template_attempts += 1;
            const template = &self.templates[self.template_count];
            const retired = try template.train(m, budget, interval);
            if (template.entry.steps >= minimum) self.template_count += 1;
            return retired;
        }
        var cap: usize = @min(maximum, budget);
        for (self.entries[0..self.len]) |*e| {
            if (e.waitcnt != b.waitcnt or !std.meta.eql(e.initial, initial) or !sameCpu(&m.cpu, &e.before)) continue;
            if (e.steps > budget or e.cycles >= interval) continue;
            if (e.ram.mismatch(b)) |step| {
                // Learn a shorter reusable prefix before a changing input (e.g. a game counter).
                if (step >= minimum) cap = @min(cap, step);
                continue;
            }
            if (e.update) |update| {
                if (!update.apply(b)) {
                    cap = @min(cap, update.step);
                    continue;
                }
            }
            e.ram.apply(b);
            e.iwram_lanes.apply(b);
            const internal = m.cpu.internal_cycles;
            m.cpu = e.after;
            m.cpu.internal_cycles = internal + e.costs.internal;
            e.costs.apply(b);
            m.elapsed_cycles += e.cycles;
            e.final.apply(b, e.cycles);
            // Successful exact replays offset misses so an active cache keeps its recordings.
            if (self.len == self.entries.len and self.attempts % 32 != 0) self.attempts -= 1;
            return e.steps;
        }
        if (self.len < self.entries.len and self.attempts < 8 and cap >= minimum) {
            self.attempts += 1;
            const entry = &self.entries[self.len];
            const retired = try learn(entry, m, cap, interval);
            if (entry.steps >= minimum) {
                self.len += 1;
                if (self.len == self.entries.len) self.attempts = 0;
            }
            return retired;
        }
        if (self.len == self.entries.len and cap >= minimum) {
            // Refresh after 32 excess misses. A device deadline can cut the trial short.
            self.attempts +%= 1;
            if (self.attempts % 32 == 0) return self.refresh(m, cap, interval);
        }
        // A fixed return PC can still interrupt different foreground register values.
        return self.replayTemplate(m, initial, budget, interval);
    }

    /// Keep the trial recording off the hot replay stack until the cache needs a new entry.
    noinline fn refresh(self: *Cache, m: anytype, cap: usize, interval: u64) !usize {
        var replacement: Entry = undefined;
        const retired = try learn(&replacement, m, cap, interval);
        if (replacement.steps >= minimum) {
            const slot = ((self.attempts -% 1) / 32) % self.entries.len;
            self.entries[slot] = replacement;
        }
        return retired;
    }

    inline fn replayTemplate(self: *Cache, m: anytype, initial: BusState, budget: usize, interval: u64) usize {
        for (self.templates[0..self.template_count]) |*template| {
            if (template.replay(m, initial, budget, interval)) return template.entry.steps;
        }
        return 0;
    }
};

/// Execute real instructions and retain only the prefix strictly before the first observable event.
fn learn(e: *Entry, m: anytype, cap: usize, interval: u64) !usize {
    const b = &m.bus;
    const start = m.elapsed_cycles;
    const counters = Counters.get(b);
    var rec: memory.Recorder = .{ .bus = b };
    e.before = m.cpu;
    e.initial = BusState.get(b);
    e.waitcnt = b.waitcnt;
    e.steps = 0;
    var instructions: [maximum]u16 = undefined;
    var valid_log: usize = 0;
    var retired: usize = 0;
    // Single-step MMIO synchronizes at its actual bus beat. Each step advances its own clock.
    b.batch_deadline = 0;
    while (retired < cap) {
        instructions[retired] = word_update.instruction(&m.cpu);
        rec.step = @intCast(retired);
        try m.recordIrqInstruction(&rec);
        retired += 1;
        if (!rec.eligible or m.elapsed_cycles - start >= interval) break;
        e.steps = @intCast(retired);
        e.cycles = m.elapsed_cycles - start;
        e.after = m.cpu;
        e.final = BusState.get(b);
        e.costs = Counters.get(b).since(counters);
        valid_log = rec.len;
        if ((!m.cpu.irqMasked() and b.irqLine()) or m.cpu.instruction_address == e.before.banked.irq[1] -% 4) break;
    }
    e.update = null;
    if (e.steps >= minimum) {
        const log = rec.log[0..valid_log];
        e.iwram_lanes = memory.IwramLanes.fromLog(log);
        if (e.ram.compile(log)) {
            e.update = word_update.extract(instructions[0..e.steps], log, &e.ram);
        } else e.steps = 0;
    }
    return retired;
}

const Template = struct {
    entry: Entry,
    parameters: @import("irq_parameters.zig").Plan,

    fn replay(self: *Template, m: anytype, initial: BusState, budget: usize, interval: u64) bool {
        const e = &self.entry;
        if (e.steps > budget or e.cycles >= interval or e.waitcnt != m.bus.waitcnt or
            e.before.banked.irq[0] != m.cpu.banked.irq[0] or !std.meta.eql(e.initial, initial) or
            !std.meta.eql(e.before.pipeline, m.cpu.pipeline) or e.ram.mismatch(&m.bus) != null) return false;
        e.ram.apply(&m.bus);
        self.parameters.apply(&m.cpu, &m.bus, &e.after);
        e.iwram_lanes.apply(&m.bus);
        m.cpu.internal_cycles += e.costs.internal;
        e.costs.apply(&m.bus);
        m.elapsed_cycles += e.cycles;
        e.final.apply(&m.bus, e.cycles);
        return true;
    }

    fn train(self: *Template, m: anytype, budget: usize, interval: u64) !usize {
        const e = &self.entry;
        const b = &m.bus;
        const start = m.elapsed_cycles;
        const counters = Counters.get(b);
        var rec: memory.Recorder = .{ .bus = b };
        e.before = m.cpu;
        e.initial = BusState.get(b);
        e.waitcnt = b.waitcnt;
        e.steps = 0;
        self.parameters = .{};
        var valid: usize = 0;
        var retired: usize = 0;
        const deadline = b.batch_deadline;
        while (retired < @min(budget, maximum)) {
            const pc = m.cpu.instruction_address;
            const region = b.codeRegion(pc);
            // The recorder guards fetched RAM words, including the branch refill.
            if (region != .bios and region != .rom and region != .iwram) break;
            const step = self.parameters.decode(&m.cpu) orelse break;
            b.batch_deadline = 0;
            rec.step = @intCast(retired);
            const first = rec.len;
            try m.recordIrqInstruction(&rec);
            retired += 1;
            if (!rec.eligible or m.elapsed_cycles - start >= interval or !self.parameters.record(step, &rec, first)) break;
            e.steps = @intCast(retired);
            e.cycles = m.elapsed_cycles - start;
            e.after = m.cpu;
            e.final = BusState.get(b);
            e.costs = Counters.get(b).since(counters);
            valid = rec.len;
        }
        if (retired == 0) b.batch_deadline = deadline;
        if (e.steps >= minimum) {
            e.iwram_lanes = memory.IwramLanes.fromLog(rec.log[0..valid]);
            if (e.ram.compile(rec.log[0..valid])) self.parameters.pruneSavedWords(&e.ram) else e.steps = 0;
        }
        return retired;
    }
};
