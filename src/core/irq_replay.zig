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
    ie: u16,
    flags: u16,
    ime: bool,

    fn get(bus: *const Bus) BusState {
        return .{
            .prefetch = bus.cartridge_prefetch,
            .next_data = bus.next_rom_data_address,
            .nonsequential = bus.next_fetch_nonsequential,
            .fetch = bus.prefetch_word,
            .bios_fetch = bus.bios_fetch_word,
            .dma_word = bus.dma_bus_word,
            .ie = bus.irq_enable,
            .flags = bus.irq_flags,
            .ime = bus.ime_enabled,
        };
    }

    fn apply(self: BusState, bus: *Bus) void {
        bus.cartridge_prefetch = self.prefetch;
        bus.next_rom_data_address = self.next_data;
        bus.next_fetch_nonsequential = self.nonsequential;
        bus.prefetch_word = self.fetch;
        bus.bios_fetch_word = self.bios_fetch;
        bus.dma_bus_word = self.dma_word;
        bus.irq_enable = self.ie;
        bus.irq_flags = self.flags;
        bus.ime_enabled = self.ime;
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
            b.timer_elapsed != 0 or b.observed_read != null) return 0;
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
            const internal = m.cpu.internal_cycles;
            m.cpu = e.after;
            m.cpu.internal_cycles = internal + e.costs.internal;
            e.final.apply(b);
            e.costs.apply(b);
            m.elapsed_cycles += e.cycles;
            b.deferred_cycles = e.cycles;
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
        m.cpu.internal_cycles += e.costs.internal;
        e.final.apply(&m.bus);
        e.costs.apply(&m.bus);
        m.elapsed_cycles += e.cycles;
        m.bus.deferred_cycles = e.cycles;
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
            if (e.ram.compile(rec.log[0..valid])) self.parameters.pruneSavedWords(&e.ram) else e.steps = 0;
        }
        return retired;
    }
};
