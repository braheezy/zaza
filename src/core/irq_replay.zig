//! Reuses the verified effects of a recurring IRQ vector prefix within one frame.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const memory = @import("irq_memory.zig");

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
};

/// A frame owns the code mappings and the cache. State restoration starts a new frame run.
pub const Cache = struct {
    entries: [4]Entry = undefined,
    len: usize = 0,
    last_return: ?u32 = null,
    attempts: u8 = 0,

    pub fn run(self: *Cache, m: anytype, budget: usize, interval: u64) !usize {
        const b = &m.bus;
        // IRQs that interrupt changing foreground code seldom share register inputs.
        const return_link = m.cpu.banked.irq[1];
        if (self.last_return != return_link) {
            self.last_return = return_link;
            return 0;
        }
        if (m.cpu.mode() != .irq or !m.cpu.inArmState() or !m.cpu.irqMasked() or b.bios == null or
            b.matrix != null or b.rtc != null or b.dma_active or b.sound_dma_requests != 0 or
            b.timer_elapsed != 0 or b.observed_read != null) return 0;
        const initial = BusState.get(b);
        var cap: usize = @min(maximum, budget);
        for (self.entries[0..self.len]) |*e| {
            if (e.waitcnt != b.waitcnt or !std.meta.eql(e.initial, initial) or !sameCpu(&m.cpu, &e.before)) continue;
            if (e.steps > budget or e.cycles >= interval) continue;
            if (e.ram.mismatch(b)) |step| {
                // Learn a shorter reusable prefix before a changing input (e.g. a game counter).
                if (step >= minimum) cap = @min(cap, step);
                continue;
            }
            e.ram.apply(b);
            const internal = m.cpu.internal_cycles;
            m.cpu = e.after;
            m.cpu.internal_cycles = internal + e.costs.internal;
            e.final.apply(b);
            e.costs.apply(b);
            m.elapsed_cycles += e.cycles;
            b.deferred_cycles = e.cycles;
            return e.steps;
        }
        if (self.len == self.entries.len or self.attempts == 8 or cap < minimum) return 0;
        self.attempts += 1;
        const entry = &self.entries[self.len];
        const retired = try learn(entry, m, cap, interval);
        if (entry.steps >= minimum) self.len += 1;
        return retired;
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
    var valid_log: usize = 0;
    var retired: usize = 0;
    // Single-step MMIO synchronizes at its actual bus beat. Each step advances its own clock.
    b.batch_deadline = 0;
    while (retired < cap) {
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
    if (e.steps >= minimum and !e.ram.compile(rec.log[0..valid_log])) e.steps = 0;
    return retired;
}
