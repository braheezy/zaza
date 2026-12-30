//! Coordinates CPU execution, device timing and scanline rendering on the GBA clock.

const ScanlineCache = @import("../display/scanline_cache.zig");
const VideoWorker = @import("../display/worker.zig");
const CartridgeProfile = @import("../hardware/cartridge_profile.zig").Profile;
const Cpu = @import("cpu.zig");
const Bus = @import("bus.zig");
const MatrixMemory = @import("../hardware/matrix_memory.zig");
const Audio = @import("../audio/audio.zig");
const IrqCache = @import("irq_replay.zig").Cache;
const Dma = @import("../hardware/dma.zig");
const Machine = @This();
const blocks = @import("jit/blocks.zig");
const linked_blocks = if (@import("jit/target.zig").supported) @import("jit_options").linked_blocks else false;
const video = @import("../display/video.zig");
const Display = @import("../display/compositor.zig").Display;
const VerticalWindows = @import("../display/compositor.zig").VerticalWindows;
const timing = @import("timing.zig");
const input = @import("input.zig");
const SaveMemory = @import("../hardware/save_memory.zig");
const Serial = @import("../hardware/serial.zig");
const Timers = @import("../hardware/timers.zig");
const DmaInstruction = @import("dma_instruction.zig");

cpu: Cpu,
bus: Bus,
cartridge_profile: CartridgeProfile = .standard,
elapsed_cycles: u64 = 0,
next_display_edge: u64 = timing.hblank_start,
dma_cycles_pending: u64 = 0,
dma_instruction: ?DmaInstruction.Replay = null,
frame_deadline: u64 = @import("std").math.maxInt(u64),
rendered_frame: video.Frame = @splat(@splat(.{ .red = 0, .green = 0, .blue = 0 })),
vertical_windows: VerticalWindows = .{},
text_bg_latch: u16 = 0,
line_oam: [1024]u8 = @splat(0),
rendered_lines: usize = 0,
rendered_frame_number: ?u64 = null,
scanline_cache: ScanlineCache = .{},
irq_cache: IrqCache = .{},
affine_output: ?*video.AffineFrame = null,

const vblank_start = timing.vblank_start;

/// In-process checkpoint taken between machine steps. All mutable state is
/// copied. The caller must keep the immutable ROM and BIOS images alive.
pub const Checkpoint = struct {
    state: Machine,

    pub fn restore(self: *const Checkpoint, destination: *Machine, capture: ?*Audio.Capture) void {
        destination.* = self.state;
        destination.bus.audio.capture = capture;
    }
};

pub fn checkpoint(self: *const Machine, destination: *Checkpoint) void {
    destination.state = self.*;
    destination.state.bus.audio.capture = null;
    destination.state.affine_output = null;
}

// Start directly at the cartridge entry point without running the BIOS.
pub fn initCartridge(self: *Machine, rom: []const u8) void {
    self.* = .{
        .cartridge_profile = CartridgeProfile.detect(rom),
        .cpu = .{ .instruction_address = Bus.rom_base },
        .bus = .{
            .rom = rom,
            .matrix = MatrixMemory.detect(rom),
            .e_reader = @import("../hardware/e_reader.zig").detect(rom),
            .save = .{ .kind = SaveMemory.Kind.detect(rom) },
        },
    };
    self.cpu.refillArmPipeline(&self.bus);
}

pub fn initCartridgeWithBios(
    self: *Machine,
    rom: []const u8,
    bios: *const [Bus.bios_size_bytes]u8,
) void {
    self.initCartridge(rom);
    self.bus.bios = bios;
    // Reproduce the BIOS state at cartridge entry.
    self.cpu.cpsr = 0x1F; // System mode, ARM state.
    self.cpu.registers[13] = 0x0300_7F00;
    self.cpu.banked.irq[0] = 0x0300_7FA0;
    self.cpu.banked.supervisor[0] = 0x0300_7FE0;
    self.bus.serial.write(u16, Serial.rcnt_address, 0x8000);
    self.bus.post_boot = true;
    // The final boot branch leaves this BIOS word in the fetch latch.
    self.bus.bios_fetch_word = 0xe129_f000;
    // Match mGBA's cartridge handoff on line 126, 117 cycles before HBlank.
    // Starting at line zero can deliver VBlank while a game installs its IRQ callbacks.
    self.advanceClock(126 * timing.cycles_per_line + timing.hblank_start - 117);
}

pub fn initBios(self: *Machine, rom: []const u8, bios: *const [Bus.bios_size_bytes]u8) void {
    self.* = .{
        .cartridge_profile = CartridgeProfile.detect(rom),
        .cpu = .{},
        .bus = .{
            .rom = rom,
            .matrix = MatrixMemory.detect(rom),
            .e_reader = @import("../hardware/e_reader.zig").detect(rom),
            .save = .{ .kind = SaveMemory.Kind.detect(rom) },
            .bios = bios,
            .dispcnt = 0x0080,
        },
    };
    self.cpu.refillArmPipeline(&self.bus);
}

pub fn step(self: *Machine) !void {
    const internal_cycles = try self.stepCpu(&self.bus);
    self.bus.cpu_internal_cycles += internal_cycles;
}

fn stepCpu(self: *Machine, instruction_bus: anytype) !u64 {
    if (self.bus.power_mode != .running) {
        if (!self.bus.hasEnabledInterrupt() or self.bus.waitingInStop()) return 0;
        self.bus.power_mode = .running;
    }
    // Sample IRQ before executing the next queued instruction.
    if (self.bus.irqLine() and !self.cpu.irqMasked()) {
        if (self.bus.bios == null) return error.IrqNeedsBios;
        self.bus.dma_bus_word = null;
        self.cpu.enterIrq(&self.bus);
        return 0;
    }
    // BIOS data visibility depends on the executing instruction, not lookahead fetches.
    self.bus.executing_bios = self.cpu.instruction_address < Bus.bios_size_bytes;
    defer self.bus.executing_bios = false;
    // HALTCNT is writable during BIOS execution. A DMA already eligible at the
    // instruction boundary can halt the CPU before its first fetch.
    if (self.bus.executing_bios) {
        if (self.bus.immediate_dma_at) |ready| {
            if (ready <= self.bus.bus_cycles + self.bus.cpu_internal_cycles) {
                self.bus.arbitrateDma();
                if (self.bus.power_mode != .running) return 0;
            }
        }
    }
    const internal_before = self.cpu.internal_cycles;
    try self.cpu.step(instruction_bus);
    self.bus.dma_bus_word = null;
    return self.cpu.internal_cycles - internal_before;
}

/// Advance the clock for one CPU instruction, IRQ entry, or halted interval.
/// Bus and internal cycles advance the shared device clock.
pub fn stepTimed(self: *Machine) !void {
    if (self.bus.dma_grant != null) {
        const before = self.bus.bus_cycles;
        self.beginTimedBus();
        self.limitDmaToFrame();
        self.bus.arbitrateDma();
        self.bus.dma_stop_at = @import("std").math.maxInt(u64);
        self.endTimedBus();
        self.advanceClock(self.bus.bus_cycles - before);
        return;
    }
    if (self.dma_instruction != null) {
        self.advanceClock(try self.stepInstruction(.sample_irq, &self.bus));
        return;
    }
    if (self.bus.power_mode == .stop) {
        if (self.bus.waitingInStop()) return;
        self.bus.power_mode = .running;
    }
    if (self.dma_cycles_pending != 0) {
        // A device-triggered DMA owns the bus before the CPU can step again.
        const cycles = self.dma_cycles_pending;
        self.dma_cycles_pending = 0;
        self.advanceClock(cycles);
        return;
    }
    if (self.bus.power_mode == .halt) {
        if (self.bus.immediate_dma_at) |ready| {
            const remaining = ready -| (self.bus.bus_cycles + self.bus.cpu_internal_cycles);
            if (remaining != 0) {
                self.bus.cpu_internal_cycles += remaining;
                self.advanceClock(remaining);
                return;
            }
            const before = self.bus.bus_cycles;
            self.beginTimedBus();
            self.limitDmaToFrame();
            self.bus.arbitrateDma();
            self.bus.dma_stop_at = @import("std").math.maxInt(u64);
            self.endTimedBus();
            if (self.bus.bus_cycles != before) {
                self.advanceClock(self.bus.bus_cycles - before);
                return;
            }
        }
        if (self.bus.hasEnabledInterrupt()) {
            // Synchronization and CPU restart both leave the instruction pipeline idle.
            if (self.bus.haltWakeLine()) self.bus.power_mode = .running;
            self.advanceClock(1);
            return;
        }
        const display_cycles = self.next_display_edge - self.elapsed_cycles;
        // Timer and display events can wake the CPU. Line boundaries also
        // let runToVBlank stop exactly at its target while the CPU sleeps.
        const timer_cycles = if (self.bus.dma_irq_pending != 0 or self.bus.peripheral_irq_pending != 0 or
            self.bus.irqControlPending()) 1 else self.bus.timers.cyclesUntilOverflow();
        self.advanceClock(@min(display_cycles, timer_cycles, self.bus.serial.cyclesUntilCompletion(), self.bus.cyclesUntilDisplayIrq(self.bus.display_phase)));
        return;
    }
    self.advanceClock(try self.stepInstruction(.sample_irq, &self.bus));
}

/// A clock-limited frontend step, including linked players and cheat hooks.
pub fn stepTimedUntil(self: *Machine, deadline: u64) !void {
    const previous = self.frame_deadline;
    self.frame_deadline = deadline;
    defer self.frame_deadline = previous;
    try self.stepTimed();
}

fn limitDmaToFrame(self: *Machine) void {
    const std = @import("std");
    self.bus.dma_stop_at = if (self.frame_deadline == std.math.maxInt(u64))
        std.math.maxInt(u64)
    else
        self.bus.bus_cycles + (self.frame_deadline -| self.elapsed_cycles);
}

/// Run one observed instruction with the same fetch, bus-beat and device timing as single stepping.
pub fn recordIrqInstruction(self: *Machine, recorder: *@import("irq_memory.zig").Recorder) !void {
    if (self.needsBoundedDma()) {
        recorder.eligible = false;
        try self.stepTimed();
        return;
    }
    self.advanceClock(try self.stepInstruction(.sample_irq, recorder));
}

const InstructionMode = enum { sample_irq, arm, thumb };

fn stepInstruction(self: *Machine, comptime mode: InstructionMode, instruction_bus: anytype) !u64 {
    if (comptime @TypeOf(instruction_bus) == *Bus) {
        if (self.dma_instruction != null or self.needsBoundedDma()) return self.stepBoundedInstruction(mode);
    }
    return self.stepUnboundedInstruction(mode, instruction_bus);
}

fn stepUnboundedInstruction(self: *Machine, comptime mode: InstructionMode, instruction_bus: anytype) !u64 {
    const bus_cycles_before = self.bus.bus_cycles;
    self.beginTimedBus();
    defer self.endTimedBus();
    const internal_cycles = if (mode != .sample_irq) blk: {
        const before = self.cpu.internal_cycles;
        switch (mode) {
            .arm => try self.cpu.stepArm(&self.bus),
            .thumb => try self.cpu.stepQueuedThumb(&self.bus),
            .sample_irq => unreachable,
        }
        self.bus.dma_bus_word = null;
        break :blk self.cpu.internal_cycles - before;
    } else try self.stepCpu(instruction_bus);
    const idle = self.bus.finishCpuInternalCycles(internal_cycles);
    self.bus.instruction_bus_origin = null;
    const bus_cycles = self.bus.bus_cycles - bus_cycles_before;
    return bus_cycles + idle;
}

// Ordinary instructions and DMA that fit before the next display frame keep
// the existing fast paths. A block store can also enable DMA between beats.
pub fn needsBoundedDma(self: *Machine) bool {
    const std = @import("std");
    if (self.frame_deadline == std.math.maxInt(u64)) return false;
    if (self.bus.dmaMayCrossFrame(self.frame_deadline -| self.elapsed_cycles)) return true;
    const queued = self.cpu.pipeline orelse return false;
    const op = queued[0];
    if (self.cpu.inArmState()) {
        if (op & 0x0E10_0000 == 0x0800_0000) {
            const base = self.cpu.readRegister(@truncate(op >> 16));
            const count: u32 = if (@as(u16, @truncate(op)) == 0) 16 else @popCount(@as(u16, @truncate(op)));
            const address = Cpu.blockTransferRange(op, base, count).address;
            return reachesDmaRegisters(address, count * 4);
        }
        // SWP or a transfer writing back to PC can issue a bus access after
        // enabling a channel, including its branch refill.
        return op & 0x0FB0_00F0 == 0x0100_0090 or
            (op & 0x0C1F_0000 == 0x040F_0000 and op & (1 << 21) != 0);
    }
    if (op & 0xF800 == 0xC000 or op & 0xFE00 == 0xB400) {
        const push = op & 0xFE00 == 0xB400;
        const base = self.cpu.readRegister(if (push) 13 else @as(u3, @truncate(op >> 8)));
        const count: u32 = @popCount(@as(u8, @truncate(op))) + @as(u32, @intFromBool(push and op & 0x100 != 0));
        const size = (if (count == 0) @as(u32, 16) else count) * 4;
        return reachesDmaRegisters(if (push) base -% size else base, size);
    }
    return false;
}

fn reachesDmaRegisters(address: u32, size: u32) bool {
    const start = address & ~@as(u32, 3);
    return start < Dma.end and start +| size > Dma.base;
}

fn stepBoundedInstruction(self: *Machine, comptime mode: InstructionMode) !u64 {
    const std = @import("std");
    const bus = &self.bus;
    bus.flushDeferred();
    bus.batch_deadline = 0;
    const before = bus.bus_cycles;
    const saved_cpu = self.cpu;
    self.beginTimedBus();
    self.limitDmaToFrame();
    defer {
        bus.dma_stop_at = std.math.maxInt(u64);
        self.endTimedBus();
    }

    const irq = mode == .sample_irq and bus.irqLine() and !self.cpu.irqMasked();
    const kind: DmaInstruction.Kind = if (irq) .irq else if (self.cpu.inArmState()) .arm else .thumb;
    var replay = self.dma_instruction orelse DmaInstruction.Replay{ .kind = kind };
    if (replay.kind == .irq and bus.bios == null) return error.IrqNeedsBios;
    bus.executing_bios = replay.kind != .irq and self.cpu.instruction_address < Bus.bios_size_bytes;
    defer bus.executing_bios = false;
    if (self.dma_instruction == null and bus.executing_bios) {
        if (bus.immediate_dma_at) |ready| {
            if (ready <= bus.bus_cycles + bus.cpu_internal_cycles) {
                bus.arbitrateDma();
                if (bus.dma_grant != null or bus.power_mode != .running or bus.bus_cycles >= bus.dma_stop_at)
                    return bus.bus_cycles - before;
            }
        }
    }
    var cursor: DmaInstruction.Cursor = .{ .bus = bus, .replay = &replay };
    switch (replay.kind) {
        .arm => try self.cpu.stepArm(&cursor),
        .thumb => try self.cpu.stepQueuedThumb(&cursor),
        .irq => {
            if (self.dma_instruction == null) bus.dma_bus_word = null;
            self.cpu.enterIrq(&cursor);
        },
    }
    if (cursor.invalid or cursor.index != replay.count) return error.InvalidDmaContinuation;
    if (cursor.paused) {
        self.cpu = saved_cpu;
        self.dma_instruction = replay;
        return bus.bus_cycles - before;
    }
    self.dma_instruction = null;
    bus.dma_bus_word = null;
    const idle = bus.finishCpuInternalCycles(self.cpu.internal_cycles - saved_cpu.internal_cycles);
    return bus.bus_cycles - before + idle;
}

test "DMA reads sample the data driven during the preceding CPU load" {
    const std = @import("std");
    const cases = [_]struct { address: u32, opcode: u16, expected: u32 }{
        .{ .address = Bus.iwram_base + 4, .opcode = 0x8828, .expected = 0x51AE_0605 },
        .{ .address = Bus.oam_base + 4, .opcode = 0x8828, .expected = 0x0807_0605 },
        .{ .address = Bus.rom_base + 0x21, .opcode = 0x5E28, .expected = 0xFF24_FF24 },
    };
    for (cases) |case| {
        var rom: [64]u8 = @splat(0);
        const instructions = [_]u16{ 0x601A, case.opcode, 0x1C00, 0x1C00, 0x1C00 }; // STR CNT, load, NOPs.
        for (instructions, 0..) |word, i| std.mem.writeInt(u16, rom[2 * i ..][0..2], word, .little);
        std.mem.writeInt(u16, rom[0x20..][0..2], 0xFF24, .little);
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        bus.writeData(u32, Bus.iwram_base, 0x51AE_FF24);
        std.mem.writeInt(u32, bus.iwram[4..8], 0x0807_0605, .little);
        bus.writeData(u32, Bus.oam_base + 4, 0x0807_0605);
        bus.writeData(u32, 0x0400_00BC, 0x0400_1000);
        bus.writeData(u32, 0x0400_00C0, Bus.ewram_base);
        bus.writeData(u16, Bus.waitcnt_address, 0x45B7);
        machine.cpu.cpsr = 0x3F;
        machine.cpu.registers[2] = 0x8500_0001;
        machine.cpu.registers[3] = 0x0400_00C4;
        machine.cpu.registers[5] = case.address;
        machine.cpu.refillThumbPipeline(bus);
        bus.cartridge_prefetch.advance(2);

        var reference = machine;
        var cache: BatchCache(.standard) = .{};
        for (0..2) |_| {
            try reference.stepTimed();
            try std.testing.expectEqual(1, try machine.stepBatchCached(1, .standard, &cache));
        }
        try std.testing.expectEqual(case.expected, std.mem.readInt(u32, bus.ewram[0..4], .little));
        try std.testing.expectEqualDeep(reference.bus, bus.*);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    }
}

test "long DMA resumes a CPU register-list store without repeating its earlier bus writes" {
    const std = @import("std");
    const code = [_]u32{ 0xe8a007fe, 0xeafffffe }; // STMIA r0!,{r1-r10}; B .
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(std.mem.asBytes(&code), @embedFile("emibios"));
    const bus = &machine.bus;
    bus.writeData(u32, Dma.base + 36, Bus.iwram_base);
    bus.writeData(u32, Dma.base + 40, Bus.ewram_base);
    machine.cpu.registers[0] = Dma.base + 44;
    machine.cpu.registers[1] = 0x8500_0000; // Start DMA3 on the first store.
    machine.cpu.registers[10] = 0x0080_abcd; // Enable Timer 0 on the last store.
    // The later store must execute only after the suspended grant has finished.
    try machine.runFrame(0);
    try std.testing.expect(bus.dma_grant != null);
    try std.testing.expect(machine.dma_instruction != null);
    try std.testing.expect(machine.dma_instruction.?.count >= 2);
    try std.testing.expectEqual(Dma.base + 44, machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(u8, 0), bus.timers.channels[0].control);
    try machine.runFrame(0);
    try std.testing.expect(bus.dma_grant != null);
    try std.testing.expectEqual(@as(u8, 0), bus.timers.channels[0].control);
    try machine.runFrame(0);
    try std.testing.expectEqual(null, bus.dma_grant);
    try std.testing.expectEqual(null, machine.dma_instruction);
    try std.testing.expectEqual(Timers.base + 4, machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(u8, 0x80), bus.timers.channels[0].control);
    try std.testing.expectEqual(@as(u16, 0xabcd), bus.timers.channels[0].reload);
}

test "frame-sliced DMA retains the uninterrupted transfer and CPU timing" {
    const std = @import("std");
    const code = [_]u32{
        0xe59f0018, 0xe59f1018, 0xe5801000, 0xe59f1014,
        0xe5801004, 0xe59f1010, 0xe5801008, 0xeafffffe,
        0x040000d4, 0x03000000, 0x02000000, 0x85000000,
    };
    var reference: Machine = undefined;
    reference.initCartridgeWithBios(std.mem.asBytes(&code), @embedFile("emibios"));
    std.mem.writeInt(u32, reference.bus.iwram[0..4], 0x13572468, .little);
    @memset(&reference.bus.ewram, 0xa5);
    var sliced = reference;
    while (reference.elapsed_cycles < timing.vblank_start) try reference.stepTimed();
    // The instruction-at-a-time path completed the entire DMA in this step.
    try std.testing.expect(reference.elapsed_cycles > timing.vblank_start + timing.cycles_per_frame);

    try sliced.runFrame(0);
    try sliced.runFrame(0);
    while (sliced.bus.dma_grant != null or sliced.dma_instruction != null) try sliced.stepTimed();
    try std.testing.expectEqual(reference.elapsed_cycles, sliced.elapsed_cycles);
    try std.testing.expectEqual(reference.bus.bus_cycles, sliced.bus.bus_cycles);
    try std.testing.expectEqual(reference.bus.cpu_internal_cycles, sliced.bus.cpu_internal_cycles);
    try std.testing.expectEqualDeep(reference.cpu, sliced.cpu);
    try std.testing.expectEqualDeep(reference.bus.dma, sliced.bus.dma);
    try std.testing.expectEqual(reference.bus.dma_bus_word, sliced.bus.dma_bus_word);
    try std.testing.expectEqualSlices(u8, &reference.bus.ewram, &sliced.bus.ewram);
}

pub inline fn beginTimedBus(self: *Machine) void {
    const bus = &self.bus;
    bus.instruction_bus_origin = bus.bus_cycles;
    bus.dma_display_sync = renderDmaDisplay;
    bus.display_edge_at = bus.bus_cycles + (self.next_display_edge -| self.elapsed_cycles);
}

pub inline fn endTimedBus(self: *Machine) void {
    self.bus.instruction_bus_origin = null;
    self.bus.dma_display_sync = null;
    self.bus.display_edge_at = @import("std").math.maxInt(u64);
}

/// Apply a full keypad snapshot and run to the next VBlank for frontends and replay.
pub fn runFrame(self: *Machine, buttons: input.Buttons) !void {
    self.bus.setPressedButtons(buttons);
    try self.runToVBlank(timing.cycles_per_frame);
}

/// Return at the next VBlank or yield for external input when STOP suspends the LCD clock.
pub fn runToVBlank(self: *Machine, instruction_budget: usize) !void {
    // Only a snapshot checked during this call can supply cached text layers.
    self.scanline_cache.tiled.text_snapshot_ready = false;
    self.scanline_cache.track_palette_writes = true;
    defer {
        self.scanline_cache.track_palette_writes = false;
        self.bus.bg_palette_dirty = true;
    }
    self.bus.oam_latch = .dirty;
    defer self.bus.oam_latch = .untracked;
    const rows = &self.scanline_cache;
    if (!rows.skip_pixels and rows.light_frames < 2) rows.worker = VideoWorker.current();
    defer self.finishDrawing();
    return switch (self.cartridge_profile) {
        inline else => |profile| self.runProfiledToVBlank(instruction_budget, profile),
    };
}

fn runProfiledToVBlank(self: *Machine, instruction_budget: usize, comptime profile: CartridgeProfile) !void {
    const phase = self.elapsed_cycles % timing.cycles_per_frame;
    const target = self.elapsed_cycles + timing.cyclesUntil(
        phase,
        timing.vblank_start,
        timing.cycles_per_frame,
    );
    const previous = self.frame_deadline;
    self.frame_deadline = target;
    defer self.frame_deadline = previous;
    var cache: BatchCache(profile) = .{};
    cache.thumb.frame_end = target;
    if (linked_blocks and profile == .standard) cache.block_epoch = blocks.beginFrame();
    // Bound the lifetime of failed training attempts as the foreground workload changes.
    if ((self.elapsed_cycles / timing.cycles_per_frame) & 15 == 0) self.irq_cache = .{};
    var remaining = instruction_budget;
    while (remaining != 0) {
        remaining -= try self.stepWithIrqCache(remaining, profile, &cache, &self.irq_cache);
        if (self.elapsed_cycles >= target or self.bus.waitingInStop()) return;
    }
    return error.InstructionBudgetExceeded;
}

// Defer device updates only while every elapsed cycle precedes the first event.
fn stepBatch(self: *Machine, limit: usize) !usize {
    return switch (self.cartridge_profile) {
        inline else => |profile| blk: {
            var cache: BatchCache(profile) = .{};
            break :blk self.stepBatchCached(limit, profile, &cache);
        },
    };
}

fn BatchCache(comptime profile: CartridgeProfile) type {
    return struct {
        // Keep IWRAM-only frames on the indexed-jump runner.
        ran_vram_arm: bool = false,
        block_epoch: u64 = 0,
        irq: @import("irq_replay.zig").Cache = .{},
        arm: [8]Cpu.ArmDispatchHint = @splat(.{}),
        thumb: Cpu.PollCache = .{},
        trace: switch (profile) {
            .standard => struct {},
            .advance_wars_usa, .advance_wars_2_usa => @import("../hardware/cartridge_profile.zig").AdvanceWarsPollTrace,
        } = .{},
    };
}

fn stepBatchCached(self: *Machine, limit: usize, comptime profile: CartridgeProfile, cache: *BatchCache(profile)) !usize {
    return self.stepWithIrqCache(limit, profile, cache, &cache.irq);
}

fn stepWithIrqCache(self: *Machine, limit: usize, comptime profile: CartridgeProfile, cache: *BatchCache(profile), irq: *IrqCache) !usize {
    // Ordinary CPU execution breaks trace continuity. DMA rechecks the live inputs.
    const trace = &cache.trace;
    const next = if (profile != .standard) trace.next else null;
    if (profile != .standard) trace.next = null;
    const bus = &self.bus;
    if (bus.dma_grant != null or self.dma_instruction != null or self.needsBoundedDma()) {
        try self.stepTimed();
        return 1;
    }
    if (bus.irqControlPending() or bus.vblank_irq_delay != 0 or self.dma_cycles_pending != 0 or bus.power_mode != .running or bus.immediate_dma_at != null or bus.observesCpuDataBus() or
        bus.pending_timer_write != null or bus.irqPropagationPending())
    {
        if (bus.power_mode == .halt) {
            if (limit >= 2 and self.wakeBiosIntoIrq()) return 2;
            if (self.advanceQuietHalt(cache.thumb.frame_end)) return 1;
        }
        const dma_stall = self.dma_cycles_pending != 0;
        try self.stepTimed();
        if (profile != .standard and dma_stall) {
            if (next) |phase| trace.afterDma(profile, bus, phase);
        }
        return 1;
    }
    const interval = @min(self.next_display_edge - self.elapsed_cycles, self.peripheralInterval());
    bus.batch_deadline = self.elapsed_cycles + interval;
    defer {
        bus.flushDeferred();
        bus.batch_deadline = 0;
    }
    // Take an enabled IRQ before choosing the runner for its vector.
    const mapping = bus.codeRegion(self.cpu.instruction_address);
    if (mapping == .vram and bus.videoTimingMayStall(Bus.vram_base)) {
        try self.stepTimed();
        return 1;
    }
    const arm = self.cpu.inArmState();
    const pending_irq = bus.irqLine();
    if (pending_irq) {
        if (self.cpu.instruction_address == 0x18) {
            const steps = try irq.run(self, limit, interval);
            if (steps != 0) return steps;
        }
        if (!self.cpu.irqMasked()) {
            try self.stepTimed();
            return 1;
        }
    }
    if (linked_blocks and profile == .standard and cache.block_epoch != 0 and arm and (mapping == .bios or mapping == .rom)) {
        const n = try blocks.execute(self, limit, cache.block_epoch);
        if (n != 0) return n;
    }
    if (!arm and !pending_irq and mapping == .rom and
        IrqCache.startsDisplayPoll(self.cpu.pipeline orelse return error.PipelineNotReady))
    {
        const n = try irq.display_poll.run(self, limit, interval);
        if (n != 0) return n;
    }
    const region = mapping orelse return if (arm) self.runArmForMapping(limit, null, pending_irq) else self.runScalarThumb(limit);
    // RAM runners observe writable code and can consult the host JIT.
    // A masked pending IRQ can become visible after a guest status change.
    if (pending_irq and region != .bios and region != .rom)
        return if (arm) self.runArmInterval(limit, region, true) else self.runScalarThumb(limit);
    return switch (region) {
        inline .ewram, .iwram, .vram => |ram| blk: {
            if (!arm) break :blk self.runBatch(limit, .{ .mapped_thumb = ram });
            const page = (self.cpu.instruction_address >> 8) ^ @intFromEnum(ram);
            const hint = &cache.arm[page % cache.arm.len];
            if (ram == .vram) cache.ran_vram_arm = true;
            if (ram == .vram or (ram == .iwram and cache.ran_vram_arm))
                break :blk self.runBatchWithHint(limit, .{ .ram_arm = ram }, hint, true);
            break :blk self.runBatchWithHint(limit, .{ .ram_arm = ram }, hint, false);
        },
        .bios, .rom => blk: {
            if (profile == .standard or arm or region != .rom or pending_irq)
                break :blk self.runCodeInterval(limit, region, pending_irq, &cache.thumb, profile == .standard, cache.block_epoch);
            if (profile != .standard) {
                if (try trace.run(profile, self, next, limit, interval)) |run| {
                    if (run.cycles > run.edge_cycles) self.advanceClock(run.cycles - run.edge_cycles);
                    if (run.edge_cycles != 0) self.advanceClock(run.edge_cycles);
                    break :blk run.instructions;
                }
            }
            if (profile.observedRead()) |address| bus.observed_read = address;
            defer if (profile.observedRead() != null) {
                bus.observed_read = null;
            };
            break :blk self.runThumbInterval(.rom, limit, interval, &cache.thumb, 0);
        },
    };
}

/// Retire the wake clock and IRQ entry together when all three fetches stay in BIOS.
fn wakeBiosIntoIrq(self: *Machine) bool {
    const bus = &self.bus;
    const cpu = &self.cpu;
    if (cpu.instruction_address > Bus.bios_size_bytes - 12 or !cpu.inArmState() or cpu.irqMasked() or
        bus.bios == null or !bus.irqLine() or bus.vblank_irq_delay != 0 or bus.irqControlPending() or
        self.dma_cycles_pending != 0 or bus.immediate_dma_at != null or bus.dma_active or
        bus.pending_timer_write != null or bus.irqPropagationPending() or
        bus.rtc != null or bus.sound_dma_requests != 0) return false;
    const cycles = 4;
    if (cycles >= @min(self.next_display_edge - self.elapsed_cycles, self.peripheralInterval())) return false;

    bus.power_mode = .running;
    bus.dma_bus_word = null;
    const before = bus.bus_cycles;
    cpu.enterIrq(bus);
    @import("std").debug.assert(bus.bus_cycles - before == cycles - 1);
    self.advanceClock(cycles);
    return true;
}

test "a recorded display poll survives ARM and Thumb transitions and keeps timed state" {
    const std = @import("std");
    var rom: [64]u8 = @splat(0);
    const thumb = [_]u16{
        0xb570, // PUSH {r4-r6, lr}.
        0x0400,
        0x0c01,
        0x2300,
        0x480a, // LDR r0, [pc, #40].
        0x8800, // LDRH r0, [r0].
        0xbc70, // POP {r4-r6}.
        0xb001, // ADD sp, #4.
        0x4a09, // LDR r2, [pc, #36].
        0x4710, // BX r2.
    };
    for (thumb, 0..) |word, i| std.mem.writeInt(u16, rom[i * 2 ..][0..2], word, .little);
    std.mem.writeInt(u32, rom[0x34..0x38], Bus.dispstat_address, .little);
    const arm_pc = Bus.iwram_base + 0x100;
    std.mem.writeInt(u32, rom[0x38..0x3c], arm_pc, .little);

    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    const arm = [_]u32{
        0xe3a0_0000, 0xe3a0_1000, 0xe3a0_2000,      0xe150_0000,
        0xe59f_c000, 0xe12f_ff1c, Bus.rom_base + 1,
    };
    for (arm, 0..) |word, i| {
        machine.bus.writeData(u32, arm_pc + @as(u32, @intCast(i * 4)), word);
    }
    machine.cpu.cpsr = 0x6000_003f;
    machine.cpu.instruction_address = Bus.rom_base;
    machine.cpu.registers[12] = Bus.rom_base + 1;
    machine.cpu.registers[13] = Bus.iwram_base + 0x7000;
    machine.cpu.refillThumbPipeline(&machine.bus);
    var reference = machine;
    var cache: BatchCache(.standard) = .{};
    var total: usize = 0;
    var replayed = false;
    for (0..6) |_| {
        const count = try machine.stepWithIrqCache(256, .standard, &cache, &machine.irq_cache);
        total += count;
        if (count > 16) {
            replayed = true;
            break;
        }
    }
    try std.testing.expect(replayed);
    for (0..total) |_| try reference.stepTimed();
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}

// Skip stable polling iterations, then stream cartridge code up to a device event.
// The ordinary handler executes any instruction that needs the full bus.
fn runThumbInterval(self: *Machine, comptime mapping: Bus.CodeRegion, limit: usize, interval: u64, cache: *Cpu.PollCache, generation: u64) !usize {
    // Polling gets the first pass. Probe at most one taken back edge per stream.
    var probe = linked_blocks and generation != 0 and !self.bus.prefetchEnabled();
    const bus = &self.bus;
    const code = bus.codeMapping(mapping);
    var count: usize = 0;
    if (mapping == .rom) {
        const prefix = self.cpu.runReadOnlyThumbUntil(bus, code, limit, interval, cache);
        count = prefix.instructions;
        if (prefix.ram_slot) |slot| {
            const extra = self.extendRamPoll(&cache.entries[slot], prefix.cycles, limit - count, cache.frame_end);
            if (extra != 0) return count + extra;
        }
        if (prefix.repeating_branch and count < limit) {
            const extra = self.extendIdleBranch(prefix.cycles, prefix.edge_cycles, limit - count, cache.frame_end);
            if (extra != 0) return count + extra;
        }
        if (self.retireStream(prefix.cycles, prefix.edge_cycles)) return count;
    }
    while (count < limit) {
        const remaining = bus.batch_deadline - self.elapsed_cycles;
        if (mapping == .rom) {
            const thumb = @import("thumb.zig");
            const run = if (probe)
                thumb.runRomThumbToBackedge(&self.cpu, bus, code, limit - count, remaining, &cache.rng_wait, true)
            else
                thumb.runRomThumbToBackedge(&self.cpu, bus, code, limit - count, remaining, &cache.rng_wait, false);
            count += run.steps;
            if (self.retireStream(run.cycles, run.edge_cycles)) break;
            if (linked_blocks and run.backedge and count < limit) {
                probe = false;
                count += try blocks.execute(self, limit - count, generation);
                if (self.elapsed_cycles >= bus.batch_deadline or self.cpu.inArmState() or
                    bus.codeRegion(self.cpu.instruction_address) != .rom or (bus.irqLine() and !self.cpu.irqMasked())) break;
                continue;
            }
        } else {
            const run = self.cpu.runMappedThumb(bus, code, limit - count, remaining -| 1);
            self.elapsed_cycles += run.cycles;
            bus.deferred_cycles += run.cycles;
            count += run.steps;
            if (self.cpu.pipeline) |queue| {
                if (queue[0] & 0xf800 == 0x8800 and queue[1] & 0xf800 == 0x2800) {
                    const steps = try self.repeatBiosDisplayPoll(queue, limit - count, remaining - run.cycles);
                    if (steps != 0) {
                        count += steps;
                        continue;
                    }
                }
            }
        }
        if (count == limit) break;
        if (mapping == .rom) {
            const queue = self.cpu.pipeline orelse return error.PipelineNotReady;
            if (queue[0] & 0xffc0 == 0x8800) {
                const polled = if (queue[1] & 0xfe00 == 0x1a00)
                    try self.repeatThumbTimerPoll(limit - count, queue)
                else if (queue[1] & 0xffc0 == 0x0400)
                    try self.repeatThumbWideTimerPoll(limit - count, queue)
                else if (queue[1] & 0xffc0 == 0x4280)
                    try self.repeatTimerComparePoll(.thumb, limit - count, queue)
                else
                    0;
                if (polled != 0) {
                    count += polled;
                    continue;
                }
            }
        }
        if (mapping == .rom and bus.save.eeprom.busy_cycles != 0) {
            const poll = @import("thumb.zig").runEepromPoll(&self.cpu, bus, code, limit - count, bus.batch_deadline - self.elapsed_cycles);
            count += poll.steps;
            if (self.retireStream(poll.cycles, poll.edge_cycles) or count == limit) break;
        }
        const cycles = blk: {
            bus.executing_bios = mapping == .bios;
            defer bus.executing_bios = false;
            break :blk try self.stepInstruction(.thumb, bus);
        };
        count += 1;
        if (self.retireTimedInstruction(cycles)) break;
        const region = self.cpu.instruction_address >> 24;
        if (self.cpu.inArmState()) break;
        if (mapping == .rom) {
            if (region < 0x08 or region > 0x0D) break;
        } else if (self.cpu.instruction_address >= Bus.bios_size_bytes) break;
    }
    return count;
}

/// BIOS Thumb LDRH, CMP immediate, and a conditional branch back to the load.
/// A taken iteration costs five BIOS fetches, one I/O read, and one internal cycle.
noinline fn repeatBiosDisplayPoll(self: *Machine, queue: [2]u32, limit: usize, remaining: u64) !usize {
    const std = @import("std");
    const bus = &self.bus;
    const bios = bus.bios orelse return 0;
    const pc = self.cpu.instruction_address;
    if (limit < 6 or remaining <= 14 or pc > bios.len - 10 or bus.dma_active or bus.observed_read != null) return 0;
    const base = (queue[0] >> 3) & 7;
    const dest = queue[0] & 7;
    if (base == dest or (queue[1] >> 8) & 7 != dest) return 0;
    const address = self.cpu.registers[base] +% ((queue[0] >> 6) & 31) * 2;
    if (address != Bus.vcount_address and address != Bus.dispstat_address) return 0;
    const branch = std.mem.readInt(u16, bios[pc + 4 ..][0..2], .little);
    if (branch & 0xf0ff != 0xd0fc or branch >= 0xde00) return 0;

    // Execute once to establish flags, fetch latches, and the branch outcome.
    // Both the display value and the instruction bytes stay fixed until the deadline.
    try self.stepPollIteration(.thumb, 3);
    if (self.cpu.instruction_address != pc or !std.meta.eql(self.cpu.pipeline.?, queue)) return 3;
    const extra = @min(limit / 3, (remaining - 1) / 7) - 1;
    self.cpu.internal_cycles += extra;
    bus.cpu_internal_cycles += extra;
    bus.bus_cycles += extra * 6;
    self.elapsed_cycles += extra * 7;
    bus.deferred_cycles += extra * 7;
    return @intCast(3 * (1 + extra));
}

/// Batch waits on ((timer - baseline) & 0xffff) >> 3 before the next device event.
noinline fn repeatThumbTimerPoll(self: *Machine, limit: usize, queue: [2]u32) !usize {
    const std = @import("std");
    const cpu = &self.cpu;
    const bus = &self.bus;
    const pc = cpu.instruction_address;
    const offset = pc -% Bus.rom_base;
    const deadline = bus.batch_deadline;
    const budget = deadline -| self.elapsed_cycles;
    const steps = 6;
    if (limit < 2 * steps or budget <= 128) return 0;
    if (offset >= 0x0200_0000 or offset + 16 > @min(bus.rom.len, 0x0200_0000)) return 0;
    if (bus.matrix != null or bus.rtc != null or bus.observed_read != null or
        bus.immediate_dma_at != null or bus.dma_active) return 0;

    const load = queue[0]; // LDRH value,[base].
    const subtract = queue[1]; // SUBS value,value,start.
    const value: u3 = @truncate(load);
    const base: u3 = @truncate(load >> 3);
    const start: u3 = @truncate(subtract >> 6);
    const repeated_value = @as(u16, value) * 9;
    if (subtract & 0x003f != repeated_value or value == base or value == start) return 0;
    const timer_offset = cpu.registers[base] -% Timers.base;
    if (timer_offset >= 16 or timer_offset & 3 != 0) return 0;
    const timer: u2 = @intCast(timer_offset / 4);
    if (bus.timers.channels[timer].control & 0x84 != 0x80) return 0;

    const code = bus.rom[offset..][0..12];
    const mask = std.mem.readInt(u16, code[4..6], .little);
    const compare = std.mem.readInt(u16, code[8..10], .little);
    if (mask & 0xffc7 != 0x4000 | @as(u16, value) or
        compare & 0xffc7 != 0x4280 | @as(u16, value)) return 0;
    const mask_register: u3 = @truncate(mask >> 3);
    const threshold_register: u3 = @truncate(compare >> 3);
    if (mask_register == value or threshold_register == value) return 0;
    if (cpu.registers[mask_register] != 0xffff) return 0;
    if (std.mem.readInt(u16, code[0..2], .little) != load or
        std.mem.readInt(u16, code[2..4], .little) != subtract or
        std.mem.readInt(u16, code[6..8], .little) != 0x08c0 | repeated_value or
        std.mem.readInt(u16, code[10..12], .little) != 0xdbf9) return 0;

    const before = self.elapsed_cycles;
    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const rom_before = bus.rom_fetch_cycles;
    try self.stepPollIteration(.thumb, steps);
    // The timer read closed the batch, but the whole probe fit before its deadline.
    bus.batch_deadline = deadline;
    if (cpu.instruction_address != pc or bus.next_fetch_nonsequential != nonsequential or
        !std.meta.eql(fifo, bus.cartridge_prefetch)) return steps;

    const period = self.elapsed_cycles - before;
    const elapsed_ticks = bus.timers.channels[timer].counter -% @as(u16, @truncate(cpu.registers[start]));
    const threshold = cpu.registers[threshold_register];
    // A taken branch proves the masked delta is below the signed threshold.
    const until_exit = if (threshold < 8192)
        bus.timers.cyclesUntilTicks(timer, @intCast(threshold * 8 - elapsed_ticks))
    else
        std.math.maxInt(u64);
    const available = @min(budget - period, until_exit) - 1;
    const repeats = @min((limit - steps) / steps, available / period);
    return self.finishTimerPoll(.thumb, steps, 1, .{
        .deadline = deadline,
        .period = period,
        .repeats = repeats,
        .rom_before = rom_before,
    });
}

const WideTimerRegisters = struct {
    const steps = 8;
    high: u3,
    shifted: u3,
    low: u3,
    combined: u3,
    elapsed: u3,
    difference: u3,
    baseline: u3,
    target: u3,
};

/// Repeat a signed elapsed-time test on two adjacent cascaded timer counters.
noinline fn repeatThumbWideTimerPoll(self: *Machine, limit: usize, queue: [2]u32) !usize {
    const std = @import("std");
    const cpu = &self.cpu;
    const bus = &self.bus;
    const pc = cpu.instruction_address;
    const offset = pc -% Bus.rom_base;
    const deadline = bus.batch_deadline;
    const budget = deadline -| self.elapsed_cycles;
    const steps = WideTimerRegisters.steps;
    if (limit < steps or budget < steps) return 0;
    if (offset >= 0x0200_0000 or offset + 20 > @min(bus.rom.len, 0x0200_0000)) return 0;
    if (bus.matrix != null or bus.rtc != null or bus.observed_read != null or
        bus.immediate_dma_at != null or bus.dma_active) return 0;

    const high_base: u3 = @truncate(queue[0] >> 3);
    const timer_offset = cpu.registers[high_base] -% (Timers.base + 4);
    if (timer_offset >= 12 or timer_offset & 3 != 0) return 0;
    const timer: u2 = @intCast(timer_offset / 4);
    if (bus.timers.channels[timer].control & 0x84 != 0x80 or
        bus.timers.channels[timer + 1].control & 0x84 != 0x84) return 0;

    const code = bus.rom[offset..][0..16];
    var words: [steps]u16 = undefined;
    inline for (0..steps) |index| {
        words[index] = std.mem.readInt(u16, code[index * 2 ..][0..2], .little);
    }
    if (words[0] != queue[0] or words[1] != queue[1] or words[2] & 0xffc0 != 0x8800 or
        words[7] != 0xdcf7) return 0; // LDRH and BGT to the first load.

    const high: u3 = @truncate(words[0]);
    const shifted: u3 = @truncate(words[1]);
    const low: u3 = @truncate(words[2]);
    const combined: u3 = @truncate(words[3]);
    const elapsed: u3 = @truncate(words[4]);
    const difference: u3 = @truncate(words[5]);
    const low_base: u3 = @truncate(words[2] >> 3);
    const baseline: u3 = @truncate(words[4] >> 6);
    const target: u3 = @truncate(words[5] >> 3);

    // Verify (high << 16) + low, then target - (combined - baseline).
    if (words[1] != 0x0400 | (@as(u16, high) << 3) | shifted or shifted == low or
        words[3] & 0xfff8 != 0x1800 | (@as(u16, low) << 6) | (@as(u16, shifted) << 3) or
        words[4] & 0xfff8 != 0x1a00 | (@as(u16, baseline) << 6) | (@as(u16, combined) << 3) or
        words[5] & 0xfff8 != 0x1a00 | (@as(u16, elapsed) << 6) | (@as(u16, target) << 3) or
        words[6] != 0x2800 | (@as(u16, difference) << 8)) return 0;
    var written: u8 = 0;
    inline for (.{ high, shifted, low, combined, elapsed, difference }) |register| {
        written |= @as(u8, 1) << register;
    }
    inline for (.{ high_base, low_base, baseline, target }) |register| {
        if (written & (@as(u8, 1) << register) != 0) return 0;
    }

    if (cpu.registers[low_base] != Timers.base + timer_offset) return 0;
    if (!bus.prefetchEnabled() and bus.cartridge_prefetch.next_address == null and
        pc & 0x1_ffff <= 0x2_0000 - 20)
    {
        return self.advanceWideTimerPoll(timer, limit, .{
            .high = high,
            .shifted = shifted,
            .low = low,
            .combined = combined,
            .elapsed = elapsed,
            .difference = difference,
            .baseline = baseline,
            .target = target,
        });
    }

    // Allow room for the timed probe and skipped iterations before a device event.
    if (limit < 2 * steps or budget <= 128) return 0;
    const before = self.elapsed_cycles;
    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const rom_before = bus.rom_fetch_cycles;
    try self.stepPollIteration(.thumb, steps);
    bus.batch_deadline = deadline;
    if (cpu.instruction_address != pc or bus.next_fetch_nonsequential != nonsequential or
        !std.meta.eql(fifo, bus.cartridge_prefetch)) return steps;

    // The branch is taken with a positive signed difference. The high half stays
    // constant until the next overflow deadline. Measure ticks from the last low read.
    const ticks = cpu.registers[difference];
    std.debug.assert(ticks != 0 and ticks <= std.math.maxInt(i32));
    const until_exit = if (ticks <= std.math.maxInt(u16))
        bus.timers.cyclesUntilTicks(timer, @intCast(ticks))
    else
        std.math.maxInt(u64);
    const period = self.elapsed_cycles - before;
    const repeats = @min((limit - steps) / steps, (@min(budget - period, until_exit) - 1) / period);
    return self.finishTimerPoll(.thumb, steps, 2, .{
        .deadline = deadline,
        .period = period,
        .repeats = repeats,
        .rom_before = rom_before,
    });
}

/// Retire taken iterations with fixed Game Pak waits and materialize the final timer sample.
fn advanceWideTimerPoll(self: *Machine, timer: u2, limit: usize, regs: WideTimerRegisters) usize {
    const std = @import("std");
    const cpu = &self.cpu;
    const bus = &self.bus;
    if (bus.sound_dma_requests != 0 or bus.pending_timer_write != null or
        bus.vblank_irq_delay != 0 or bus.irqPropagationPending()) return 0;
    const steps = WideTimerRegisters.steps;
    const first: u64 = timing.gamePakAccessCycles(u16, .nonsequential, bus.waitcnt, 0);
    const sequential: u64 = timing.gamePakAccessCycles(u16, .sequential, bus.waitcnt, 0);
    const extra = if (bus.next_fetch_nonsequential) first - sequential else 0;
    // The two reads break sequential fetch, and the branch refills with two more beats.
    const fetch_cycles = 3 * first + (steps - 1) * sequential;
    const period = fetch_cycles + 4;
    const budget = bus.batch_deadline - self.elapsed_cycles;
    const max_count = @min(limit / steps, (budget -| (extra + 1)) / period);
    if (max_count == 0) return 0;

    // The first load takes S + 2 cycles, followed by a nonsequential shift fetch.
    const before_read = first + sequential + 2;
    const read_cycles = sequential + 1;
    const pending = bus.deferred_cycles - bus.timer_elapsed;
    const sample = bus.timers.sampleBeforeOverflow(
        timer,
        pending + extra + before_read + read_cycles,
    );
    const high = bus.timers.channels[timer + 1].counter;
    const high_word = @as(u32, high) << 16;
    const baseline = cpu.registers[regs.baseline];
    const target = cpu.registers[regs.target];
    const difference = target -% ((high_word | sample.counter) -% baseline);
    if (@as(i32, @bitCast(difference)) <= 0) return 0;

    const until_exit = sample.until_tick + @as(u64, difference - 1) * sample.period;
    const repetitions = @min(max_count, 1 + (until_exit - 1) / period);
    const cycles = extra + repetitions * period;
    const read_start = extra + (repetitions - 1) * period + before_read;
    const low = bus.sampleBatchedTimer(Timers.base + @as(u32, timer) * 4, .{
        .preceding_cycles = read_start,
        .read_cycles = read_cycles,
    });
    const combined = high_word | low;
    const elapsed = combined -% baseline;
    const remaining = target -% elapsed;
    std.debug.assert(@as(i32, @bitCast(remaining)) > 0);
    // Write in instruction order since the destinations can share registers.
    cpu.registers[regs.high] = high;
    cpu.registers[regs.shifted] = high_word;
    cpu.registers[regs.low] = low;
    cpu.registers[regs.combined] = combined;
    cpu.registers[regs.elapsed] = elapsed;
    cpu.registers[regs.difference] = remaining;
    cpu.writeFlags(.{ .carry = true });

    const internal = repetitions * 2;
    cpu.internal_cycles += internal;
    bus.cpu_internal_cycles += internal;
    bus.bus_cycles += cycles - internal;
    bus.rom_fetch_cycles += extra + repetitions * fetch_cycles;
    bus.next_fetch_nonsequential = false;
    bus.next_rom_data_address = null;
    bus.prefetch_word = cpu.pipeline.?[1] * 0x0001_0001;
    bus.dma_bus_word = null;
    bus.deferred_cycles = cycles - read_start;
    self.elapsed_cycles += cycles;
    return @intCast(repetitions * steps);
}

inline fn peripheralInterval(self: *const Machine) u64 {
    const bus = &self.bus;
    var interval = @min(bus.timers.cyclesUntilOverflow(), bus.serial.cyclesUntilCompletion(), bus.cyclesUntilDisplayIrq(bus.display_phase), bus.cyclesUntilVcountMatchChange());
    if (bus.e_reader) |*scanner| if (scanner.active()) {
        interval = @min(interval, scanner.remaining);
    };
    if (bus.audio.capture != null) interval = @min(interval, @as(u64, Audio.sample_period) - bus.audio.sample_phase);
    return interval;
}

/// Stop at an edge that could change RAM or deliver an interrupt.
inline fn quietScanlineInterval(self: *const Machine, frame_end: u64) ?u64 {
    const bus = &self.bus;
    if (frame_end <= self.elapsed_cycles or bus.deferred_cycles != 0 or
        bus.rtcMinuteIrqEnabled() or bus.sound_dma_requests != 0 or bus.videoDmaEnabled()) return null;
    // A masked HBlank still latches IF during advanceClock. This RAM-only loop cannot read it.
    if (bus.dispstat & (1 << 4) != 0 and bus.irq_enable & (1 << 1) != 0) return null;

    // frame_end is the next VBlank. HBlank DMA could change RAM on every line.
    for (bus.dma.channels) |channel| {
        if (channel.control & Dma.enable != 0 and
            (channel.trigger() == .immediate or channel.trigger() == .hblank)) return null;
    }
    if (bus.e_reader != null) return null;
    var until_event = @min(frame_end - self.elapsed_cycles, bus.serial.cyclesUntilCompletion());
    if (bus.timers.cyclesUntilOverflow() < until_event) {
        until_event = @min(until_event, bus.timers.cyclesUntilIrqOrFifoRefill(bus.audio.clocksBeforeRefill()));
    }
    const compare: u64 = bus.dispstat >> 8;
    if (bus.dispstat & (1 << 5) != 0 and compare < timing.lines_per_frame) {
        until_event = @min(until_event, timing.cyclesUntil(
            bus.display_phase,
            compare * timing.cycles_per_line + 2,
            timing.cycles_per_frame,
        ));
    }
    return until_event;
}

/// Advance devices and render all intervening lines while the CPU stays halted.
noinline fn advanceQuietHalt(self: *Machine, frame_end: u64) bool {
    const bus = &self.bus;
    const hblank_requests = bus.dispstat & (1 << 4) != 0;
    if (bus.hasEnabledInterrupt() or bus.vblank_irq_delay != 0 or bus.irqControlPending() or self.dma_cycles_pending != 0 or
        bus.immediate_dma_at != null or bus.dma_active or
        bus.pending_timer_write != null or bus.irqPropagationPending()) return false;
    if (hblank_requests) {
        // A masked, latched HBlank request cannot wake HALT. VBlank DMA could
        // clear or read IF at the endpoint, so keep the ordinary event order there.
        if (bus.irq_flags & (1 << 1) == 0) return false;
        for (bus.dma.channels) |channel| {
            if (channel.control & Dma.enable != 0 and channel.trigger() == .vblank) return false;
        }
    }
    const until = self.quietScanlineInterval(frame_end) orelse return false;
    if (until <= @min(self.next_display_edge - self.elapsed_cycles, bus.timers.cyclesUntilOverflow())) return false;
    self.advanceClock(until);
    return true;
}

/// Repeat a RAM-only poll while no device can write its operands or deliver an interrupt.
noinline fn extendRamPoll(
    self: *Machine,
    loop: *const Cpu.PollCache.Entry,
    retired: u64,
    steps_left: usize,
    frame_end: u64,
) usize {
    if (steps_left < loop.steps) return 0;
    const bus = &self.bus;
    const until_event = self.quietScanlineInterval(frame_end) orelse return 0;
    const repeats = @min(steps_left / loop.steps, ((until_event - 1) -| retired) / loop.cycles);
    const total = retired + repeats * loop.cycles;
    if (repeats == 0 or total < self.next_display_edge - self.elapsed_cycles) return 0;

    loop.repeat(&self.cpu, bus, repeats);
    self.advanceClock(total);
    return repeats * loop.steps;
}

/// Render quiet scanlines together while the CPU repeats a verified cartridge branch.
fn extendIdleBranch(self: *Machine, retired_cycles: u64, period: u64, budget: usize, frame_end: u64) usize {
    const bus = &self.bus;
    if (frame_end <= self.elapsed_cycles or bus.deferred_cycles != 0 or bus.dispstat & 0x38 != 0 or
        bus.rtc != null or bus.sound_dma_requests != 0 or bus.videoDmaEnabled()) return 0;
    for (bus.dma.channels) |channel| {
        if (channel.control & Dma.enable != 0 and channel.trigger() != .special) return 0;
    }

    // Leave the instruction reaching the next peripheral event to the regular scheduler.
    const until_event = @min(frame_end - self.elapsed_cycles, self.peripheralInterval());
    const extra = @min(budget, ((until_event - 1) -| retired_cycles) / period);
    if (extra == 0) return 0;
    // Every branch cycle is a cartridge fetch. advanceClock still renders each crossed line.
    const extra_cycles = extra * period;
    bus.bus_cycles += extra_cycles;
    bus.rom_fetch_cycles += extra_cycles;
    self.advanceClock(retired_cycles + extra_cycles);
    return extra;
}

/// A stream can report its final instruction separately when it crosses a device edge.
inline fn retireStream(self: *Machine, cycles: u64, edge_cycles: u64) bool {
    const before_edge = cycles - edge_cycles;
    self.elapsed_cycles += before_edge;
    self.bus.deferred_cycles += before_edge;
    if (edge_cycles == 0) return false;
    self.bus.flushDeferred();
    self.advanceClock(edge_cycles);
    return true;
}

/// Execute BIOS and cartridge code against one device deadline, including ISA exchanges.
fn runCodeInterval(self: *Machine, limit: usize, entry_mapping: Bus.CodeRegion, entry_irq: bool, poll: *Cpu.PollCache, comptime follow: bool, generation: u64) !usize {
    var count: usize = 0;
    var mapping = entry_mapping;
    var pending_irq = entry_irq;
    while (count < limit) {
        const remaining = self.bus.batch_deadline - self.elapsed_cycles;
        if (self.cpu.inArmState()) {
            count += try self.runArmForMapping(limit - count, mapping, pending_irq);
        } else if (mapping == .rom) {
            count += try self.runThumbInterval(.rom, limit - count, remaining, poll, generation);
        } else {
            count += try self.runThumbInterval(.bios, limit - count, remaining, poll, generation);
        }
        if (!follow or count == limit or self.elapsed_cycles >= self.bus.batch_deadline) break;
        pending_irq = self.bus.irqLine();
        if (pending_irq and !self.cpu.irqMasked()) break;
        mapping = self.bus.codeRegion(self.cpu.instruction_address) orelse break;
        if (mapping != .bios and mapping != .rom) break;
    }
    return count;
}

/// Select the IRQ sampling rule once for this stretch of ARM code.
inline fn runArmForMapping(self: *Machine, limit: usize, mapping: ?Bus.CodeRegion, pending_irq: bool) !usize {
    if (pending_irq) return self.runArmInterval(limit, mapping, true);
    return self.runArmInterval(limit, mapping, false);
}

/// Repeat a stable cartridge load, flag test and taken branch up to the first event.
fn repeatArmRamPoll(self: *Machine, limit: usize) !usize {
    const cpu = &self.cpu;
    const bus = &self.bus;
    const pc = cpu.instruction_address;
    const q = cpu.pipeline.?;
    if (!@import("arm.zig").isStableRamPoll(cpu, q[0], q[1])) return 0;
    const offset = pc -% Bus.rom_base;
    if (offset >= 0x02000000 or offset + 20 > bus.rom.len or bus.matrix != null or
        bus.rtc != null or bus.dma_active or bus.immediate_dma_at != null) return 0;
    const std = @import("std");
    const code = bus.rom[offset..];
    const branch = std.mem.readInt(u32, code[8..12], .little);
    if (branch & 0x0fffffff != 0x0afffffc or branch >> 28 >= 14 or
        std.mem.readInt(u32, code[0..4], .little) != q[0] or
        std.mem.readInt(u32, code[4..8], .little) != q[1]) return 0;

    // Five cartridge word fetches, a work RAM read and load completion fit in 128 cycles.
    const budget = bus.batch_deadline - self.elapsed_cycles;
    if (limit < 6 or budget <= 128) return 0;
    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const rom_before = bus.rom_fetch_cycles;
    const iwram_before = bus.iwram_data_cycles;
    const internal_before = cpu.internal_cycles;
    var cycles: u64 = 0;
    // The poll has already been bounded to the first device event.
    for (0..3) |_| cycles += try self.stepUnboundedInstruction(.arm, bus);
    var repeats: u64 = 0;
    if (cpu.instruction_address == pc and nonsequential == bus.next_fetch_nonsequential and
        std.meta.eql(fifo, bus.cartridge_prefetch))
    {
        repeats = @min((limit - 3) / 3, (budget - 1 - cycles) / cycles);
        const internal = cpu.internal_cycles - internal_before;
        bus.bus_cycles += repeats * (cycles - internal);
        bus.rom_fetch_cycles += repeats * (bus.rom_fetch_cycles - rom_before);
        bus.iwram_data_cycles += repeats * (bus.iwram_data_cycles - iwram_before);
        bus.cpu_internal_cycles += repeats * internal;
        cpu.internal_cycles += repeats * internal;
    }
    self.elapsed_cycles += (1 + repeats) * cycles;
    bus.deferred_cycles += (1 + repeats) * cycles;
    return @intCast(3 * (1 + repeats));
}

/// Repeat a short cartridge poll before the next device edge.
noinline fn repeatArmShortPoll(self: *Machine, limit: usize) !usize {
    const cpu = &self.cpu;
    const bus = &self.bus;
    const pc = cpu.instruction_address;
    const offset = pc -% Bus.rom_base;
    const test_steps = 4;
    const deadline = bus.batch_deadline;
    const budget = deadline -| self.elapsed_cycles;
    // Ten cartridge word accesses, a RAM read and load completion fit within
    // this bound in the first Game Pak window.
    if (limit < 2 * test_steps or budget <= 128 or
        offset >= 0x0200_0000 or offset + 24 > @min(bus.rom.len, 0x0200_0000) or bus.matrix != null or
        bus.rtc != null or bus.dma_active or bus.immediate_dma_at != null or
        bus.observed_read != null) return 0;
    const std = @import("std");
    const code = bus.rom[offset..];
    const queue = cpu.pipeline.?;
    const first = queue[0];
    const second = queue[1];
    const check = std.mem.readInt(u32, code[8..12], .little);
    const base: u4 = @truncate(second >> 16);
    const value: u4 = @truncate(second >> 12);
    const check_register: u4 = @truncate(check >> 16);
    if (base == 15 or value == 15 or check_register != value) return 0;

    if (first & 0xfff0_0fff == 0xe1d0_00b0) {
        // LDRH value,[address_register], reading VCOUNT. AND #255, then CMP.
        const address_register: u4 = @truncate(first >> 16);
        const threshold: u4 = @truncate(check);
        if (@as(u4, @truncate(first >> 12)) != value or base != value or
            address_register == 15 or address_register == value or
            threshold == 15 or threshold == value or
            second & 0xfff0_0fff != 0xe200_00ff or check & 0xfff0_fff0 != 0xe150_0000 or
            cpu.readRegister(address_register) != Bus.vcount_address) return 0;
    } else if (first & 0xffff_0fff == 0xe3a0_0301) {
        // MOV base,#0x04000000; LDRB value,[base,#6]; CMP value,#line.
        if (@as(u4, @truncate(first >> 12)) != base) return 0;
        if (second & 0xfff0_0fff != 0xe5d0_0006 or check & 0xfff0_ff00 != 0xe350_0000) return 0;
    } else {
        // A cartridge literal supplies the address read by the next load.
        if (@as(u4, @truncate(first >> 12)) != base) return 0;
        const word_load = second & 0xfff0_0fff == 0xe590_0000;
        if (first & 0xffff_0003 != 0xe59f_0000 or
            (!word_load and second & 0xfff0_0fff != 0xe1d0_00b0)) return 0;
        const source = offset + 8 + (first & 0xfff);
        if (source + 4 > bus.rom.len or source >= 0x0200_0000 or bus.gpioRegister(Bus.rom_base + source)) return 0;
        const address = std.mem.readInt(u32, bus.rom[source..][0..4], .little);
        if (address == Bus.dispstat_address) {
            if (word_load or (check & 0xfff0_ffff != 0xe310_0001 and
                (check & 0xfff0_0fff != 0xe210_0001 or (check >> 12) & 15 == 15))) return 0;
        } else {
            // The base is reloaded on each iteration, even if the load overwrites it.
            const region = address >> 24;
            const alignment_mask: u32 = if (word_load) 3 else 1;
            if ((region != 2 and region != 3) or address & alignment_mask != 0 or
                check & 0xfff0_f000 != 0xe350_0000) return 0;
        }
    }
    const branch = std.mem.readInt(u32, code[12..16], .little);
    const forward = branch == 0x0a00_0000 or branch == 0x1a00_0000;
    const steps = test_steps + @as(usize, @intFromBool(forward));
    if (forward) {
        if (limit < 2 * steps or code.len < 28 or offset + 28 > 0x0200_0000 or
            std.mem.readInt(u32, code[20..24], .little) != 0xeaff_fff9) return 0;
    } else if (branch != 0x0aff_fffb and branch != 0x1aff_fffb) return 0;
    if (std.mem.readInt(u32, code[0..4], .little) != first or
        std.mem.readInt(u32, code[4..8], .little) != second) return 0;

    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const rom_before = bus.rom_fetch_cycles;
    const iwram_before = bus.iwram_data_cycles;
    const internal_before = cpu.internal_cycles;
    const before = self.elapsed_cycles;
    try self.stepPollIteration(.arm, test_steps);
    if (forward and cpu.instruction_address == pc + 20) {
        try self.stepPollIteration(.arm, 1);
    }
    // A VCOUNT read can close an ordinary batch. The probe fit before the edge.
    bus.batch_deadline = deadline;
    const cycles = self.elapsed_cycles - before;
    if (cpu.instruction_address != pc) return test_steps;
    if (nonsequential != bus.next_fetch_nonsequential or
        !std.meta.eql(fifo, bus.cartridge_prefetch)) return steps;

    // The load, flag result and fetch state stay identical until the next event.
    const repeats = @min((limit - steps) / steps, (budget - 1 - cycles) / cycles);
    const internal = cpu.internal_cycles - internal_before;
    bus.bus_cycles += repeats * (cycles - internal);
    bus.rom_fetch_cycles += repeats * (bus.rom_fetch_cycles - rom_before);
    bus.iwram_data_cycles += repeats * (bus.iwram_data_cycles - iwram_before);
    bus.cpu_internal_cycles += repeats * internal;
    cpu.internal_cycles += repeats * internal;
    self.elapsed_cycles += repeats * cycles;
    bus.deferred_cycles += repeats * cycles;
    return @intCast(steps * (1 + repeats));
}

/// Batch comparisons against a cascaded counter or an unsigned clock-driven counter.
noinline fn repeatTimerComparePoll(
    self: *Machine,
    comptime mode: InstructionMode,
    limit: usize,
    queue: [2]u32,
) !usize {
    const std = @import("std");
    const cpu = &self.cpu;
    const bus = &self.bus;
    const pc = cpu.instruction_address;
    const offset = pc -% Bus.rom_base;
    const deadline = bus.batch_deadline;
    const budget = deadline -| self.elapsed_cycles;
    const steps = 3;
    const Word = if (mode == .arm) u32 else u16;
    const size = @sizeOf(Word);
    // Bound both the measured iteration and its discarded lookahead fetches.
    if (limit < 2 * steps or budget <= 128) return 0;
    if (offset >= 0x0200_0000 or offset + 5 * size > @min(bus.rom.len, 0x0200_0000)) return 0;
    if (bus.matrix != null or bus.rtc != null or bus.observed_read != null or
        bus.immediate_dma_at != null or bus.dma_active) return 0;

    const load = queue[0]; // LDRH value,[base].
    const compare = queue[1]; // CMP threshold,value, without a shift.
    const Register = if (mode == .arm) u4 else u3;
    const value: Register = @truncate(load >> if (mode == .arm) 12 else 0);
    const base: Register = @truncate(load >> if (mode == .arm) 16 else 3);
    const threshold: Register = @truncate(compare >> if (mode == .arm) 16 else 0);
    const operand: Register = @truncate(compare >> if (mode == .arm) 0 else 3);
    if (mode == .arm) {
        if (base == 15 or threshold == 15 or value == 15) return 0;
    }
    if (value == base or value == threshold) return 0;
    if (operand != value) return 0;
    const address = cpu.readRegister(base);
    const timer_offset = address -% Timers.base;
    if (timer_offset >= 16 or timer_offset & 3 != 0) return 0;
    const timer: u2 = @intCast(timer_offset / 4);
    const control = bus.timers.channels[timer].control;
    const code = bus.rom[offset..][0 .. steps * size];
    const branch = std.mem.readInt(Word, code[2 * size .. 3 * size], .little);
    const cascaded = control & 0x84 == 0x84;
    const unsigned = mode == .thumb and branch == 0xd8fc; // BHI to LDRH.
    const signed_branch: Word = if (mode == .arm) 0xcaff_fffc else 0xdcfc;
    if (control & 0x80 == 0 or (!unsigned and (!cascaded or branch != signed_branch))) return 0;
    if (std.mem.readInt(Word, code[0..size], .little) != load or
        std.mem.readInt(Word, code[size .. 2 * size], .little) != compare) return 0;

    const started = self.elapsed_cycles;
    const fifo = bus.cartridge_prefetch;
    const nonsequential = bus.next_fetch_nonsequential;
    const rom_before = bus.rom_fetch_cycles;
    try self.stepPollIteration(mode, steps);
    // Timer reads close ordinary batches. This iteration stayed before the deadline.
    bus.batch_deadline = deadline;
    if (cpu.instruction_address != pc or bus.next_fetch_nonsequential != nonsequential or
        !std.meta.eql(fifo, bus.cartridge_prefetch)) return steps;

    const period = self.elapsed_cycles - started;
    var remaining = budget - period;
    if (!cascaded) {
        const bound = cpu.readRegister(threshold);
        const counter = bus.timers.channels[timer].counter;
        if (bound <= counter) return steps;
        if (bound <= std.math.maxInt(u16)) {
            const ticks: u16 = @intCast(bound - counter);
            const pending = bus.deferred_cycles - bus.timer_elapsed;
            const until_exit = bus.timers.cyclesUntilTicks(timer, ticks) -| pending;
            remaining = @min(remaining, until_exit);
        }
    }
    const repeats = @min((limit - steps) / steps, (remaining -| 1) / period);
    return self.finishTimerPoll(mode, steps, 1, .{
        .deadline = deadline,
        .period = period,
        .repeats = repeats,
        .rom_before = rom_before,
    });
}

/// Retire the last iteration normally to synchronize timers and publish its live registers.
inline fn finishTimerPoll(
    self: *Machine,
    comptime mode: InstructionMode,
    comptime steps: usize,
    comptime loads: u64,
    measured: struct { deadline: u64, period: u64, repeats: u64, rom_before: u64 },
) !usize {
    if (measured.repeats < 2) return steps;
    const skipped = measured.repeats - 1;
    const cycles = skipped * measured.period;
    const internal = skipped * loads;
    const bus = &self.bus;
    bus.rom_fetch_cycles += skipped * (bus.rom_fetch_cycles - measured.rom_before);
    bus.bus_cycles += cycles - internal;
    bus.cpu_internal_cycles += internal;
    self.cpu.internal_cycles += internal;
    self.elapsed_cycles += cycles;
    bus.deferred_cycles += cycles;
    try self.stepPollIteration(mode, steps);
    bus.batch_deadline = measured.deadline;
    return @intCast(steps * (1 + measured.repeats));
}

fn stepPollIteration(self: *Machine, comptime mode: InstructionMode, comptime steps: usize) !void {
    for (0..steps) |_| {
        // The caller verifies this complete iteration fits before the first event.
        const elapsed = try self.stepUnboundedInstruction(mode, &self.bus);
        self.elapsed_cycles += elapsed;
        self.bus.deferred_cycles += elapsed;
    }
}

/// Retire ordinary ARM instructions until the device, mapping, or CPU mode needs attention.
fn runArmInterval(self: *Machine, limit: usize, mapping: ?Bus.CodeRegion, comptime pending_irq: bool) !usize {
    const bus = &self.bus;
    bus.irq_access_deadline = bus.bus_cycles + bus.cpu_internal_cycles + (bus.batch_deadline - self.elapsed_cycles);
    defer bus.irq_access_deadline = 0;
    var count: usize = 0;
    while (count < limit) {
        if (pending_irq and (mapping == .iwram or mapping == .ewram)) {
            // The mapped runner hands CPSR writes and exception returns to the
            // timed instruction below, which checks the IRQ mask before continuing.
            const budget = bus.batch_deadline - self.elapsed_cycles -| 1;
            const span = if (mapping == .iwram)
                self.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit - count, budget, true)
            else
                self.cpu.runMappedArm(bus, bus.codeMapping(.ewram), limit - count, budget, true);
            count += span.steps;
            self.elapsed_cycles += span.cycles;
            bus.deferred_cycles += span.cycles;
            if (count == limit) break;
        }
        if (!pending_irq and mapping == .rom) {
            const remaining = bus.batch_deadline - self.elapsed_cycles -| 1;
            const queue = self.cpu.pipeline orelse return error.PipelineNotReady;
            const arm = @import("arm.zig");
            const span = if (arm.isSingleTransfer(queue[0]))
                arm.runRomTransfers(&self.cpu, bus, limit - count, remaining)
            else alu: {
                var run = self.cpu.runRomAluSpan(bus, bus.codeMapping(.rom), u32, limit - count, remaining);
                if (run.steps != 0 and run.steps < limit - count) {
                    const display = arm.runRomDisplayTransfers(&self.cpu, bus, limit - count - run.steps, remaining - run.cycles);
                    run.steps += display.steps;
                    run.cycles += display.cycles;
                }
                break :alu run;
            };
            count += span.steps;
            self.elapsed_cycles += span.cycles;
            bus.deferred_cycles += span.cycles;
            if (count == limit) break;
            const next = self.cpu.pipeline.?;
            // A transfer span can take the short backedge internally and end at the literal load.
            const load = next[1] & 0xfff0_0fff;
            const polled = if (next[0] & 0xffff_0003 == 0xe59f_0000 and
                (load == 0xe1d0_00b0 or load == 0xe590_0000))
                try self.repeatArmShortPoll(limit - count)
            else if (next[0] & 0xfff0_0fff == 0xe1d0_00b0 and next[1] & 0xfff0_fff0 == 0xe150_0000)
                try self.repeatTimerComparePoll(.arm, limit - count, next)
            else
                0;
            if (polled != 0) {
                count += polled;
                continue;
            }
        }
        if (!pending_irq and self.cpu.instruction_address < Bus.bios_size_bytes) {
            const intrwait = @import("arm_bios_intrwait.zig");
            const swi = @import("arm_bios_swi.zig");
            switch (self.cpu.instruction_address) {
                swi.vector, swi.entry, swi.exit => {
                    const budget = bus.batch_deadline - self.elapsed_cycles -| 1;
                    const wrapper = swi.run(&self.cpu, bus, limit - count, budget);
                    if (wrapper.steps != 0) {
                        count += wrapper.steps;
                        self.elapsed_cycles += wrapper.cycles;
                        bus.deferred_cycles += wrapper.cycles;
                        if (!self.cpu.inArmState() or count == limit) break;
                        continue;
                    }
                },
                else => {},
            }
            if (self.cpu.instruction_address == intrwait.resume_pc) {
                const waited = intrwait.retry(&self.cpu, bus, limit - count, bus.batch_deadline - self.elapsed_cycles -| 1);
                if (waited.steps != 0) {
                    self.elapsed_cycles += waited.cycles;
                    bus.deferred_cycles += waited.cycles;
                    bus.batch_deadline = 0;
                    return count + waited.steps;
                }
            }
            const span = self.cpu.runBiosArm(bus, bus.codeMapping(.bios), limit - count, bus.batch_deadline - self.elapsed_cycles -| 1);
            count += span.steps;
            self.elapsed_cycles += span.cycles;
            bus.deferred_cycles += span.cycles;
            if (count == limit) break;
        }
        const pc = self.cpu.instruction_address;
        bus.executing_bios = pc < Bus.bios_size_bytes;
        const cycles = blk: {
            defer bus.executing_bios = false;
            break :blk try self.stepInstruction(.arm, bus);
        };
        count += 1;
        if (self.retireTimedInstruction(cycles) or !self.cpu.inArmState()) break;
        if (pending_irq and !self.cpu.irqMasked()) break;
        if ((pc ^ self.cpu.instruction_address) >> 24 != 0) break;
        if (mapping == .rom) {
            switch (pc -% self.cpu.instruction_address) {
                8 => count += try self.repeatArmRamPoll(limit - count),
                12 => count += try self.repeatArmShortPoll(limit - count),
                else => {},
            }
        }
    }
    return count;
}

/// Execute Thumb through the live bus when a direct instruction mapping is unavailable.
fn runScalarThumb(self: *Machine, limit: usize) !usize {
    const region = self.cpu.instruction_address >> 24;
    var count: usize = 0;
    while (count < limit) {
        const cycles = try self.stepInstruction(.sample_irq, &self.bus);
        count += 1;
        if (self.retireTimedInstruction(cycles)) break;
        if (self.cpu.inArmState() or self.cpu.instruction_address >> 24 != region) break;
        if (self.bus.irqLine() and !self.cpu.irqMasked()) break;
    }
    return count;
}

const BatchMode = union(enum) {
    ram_arm: Bus.CodeRegion,
    mapped_thumb: Bus.CodeRegion,
    iwram_jumps,
};

inline fn runBatch(self: *Machine, limit: usize, comptime mode: BatchMode) !usize {
    return self.runBatchWithHint(limit, mode, null, false);
}

fn runBatchWithHint(self: *Machine, limit: usize, comptime mode: BatchMode, hint: ?*Cpu.ArmDispatchHint, comptime cross_mappings: bool) !usize {
    const bus = &self.bus;
    const mapped_region: Bus.CodeRegion = switch (mode) {
        .ram_arm, .mapped_thumb => |region| region,
        .iwram_jumps => .iwram,
    };
    const code = bus.codeMapping(mapped_region);
    const iwram = mode == .iwram_jumps or (mode == .ram_arm and mapped_region == .iwram);
    const thumb = mode == .mapped_thumb;
    // Timed control-register accesses can use live IRQ flags until this mapped run's device event.
    const irq_control = mapped_region == .iwram and
        (!thumb or (bus.observed_read == null and !bus.rtcMinuteIrqEnabled()));
    if (irq_control) {
        bus.irq_access_deadline = bus.bus_cycles + bus.cpu_internal_cycles +
            (bus.batch_deadline - self.elapsed_cycles);
    }
    defer if (irq_control) {
        bus.irq_access_deadline = 0;
    };
    if (iwram and !thumb) {
        const irq_return = @import("arm_irq_return.zig");
        const queue = self.cpu.pipeline orelse return error.PipelineNotReady;
        if (irq_return.starts(queue)) {
            const returned = irq_return.run(&self.cpu, bus, limit, bus.batch_deadline - self.elapsed_cycles -| 1);
            if (returned.steps != 0) {
                self.elapsed_cycles += returned.cycles;
                bus.deferred_cycles += returned.cycles;
                return returned.steps;
            }
        }
    }
    const region = self.cpu.instruction_address >> 24;
    var index: usize = 0;
    var opcode_handlers = false;
    const arm = @import("arm.zig");
    while (index < limit) {
        const before_edge = bus.batch_deadline - self.elapsed_cycles;
        const budget = before_edge -| 1;
        const run = if (thumb)
            self.cpu.runMappedThumb(bus, code, limit - index, budget)
        else if (iwram and opcode_handlers)
            arm.runIwramOpcodeHandlers(&self.cpu, bus, code, limit - index, budget)
        else if (mode == .ram_arm)
            self.cpu.runMappedArmAdaptive(bus, code, limit - index, budget, hint.?)
        else
            self.cpu.runMappedArm(bus, code, limit - index, budget, mode == .iwram_jumps);
        self.elapsed_cycles += run.cycles;
        bus.deferred_cycles += run.cycles;
        index += run.steps;
        if (index == limit) return limit;
        if (cross_mappings or iwram) {
            const scope = if (cross_mappings) .either else .iwram_only;
            if (self.cpu.tryMappedArmRedirect(bus, code, budget - run.cycles, scope)) |cost| {
                self.elapsed_cycles += cost;
                bus.deferred_cycles += cost;
                index += 1;
                if (index == limit) return index;
                if (cross_mappings and self.cpu.instruction_address >> 24 != region) {
                    const body = self.cpu.runArmAfterCrossing(bus, code, limit - index, budget - run.cycles - cost);
                    self.elapsed_cycles += body.cycles;
                    bus.deferred_cycles += body.cycles;
                    index += body.steps;
                    if (self.cpu.instruction_address >> 24 != region) return index;
                } else if (mode == .ram_arm and iwram) {
                    // An in-bank table jump selects the indexed runner for this interval.
                    return index + try @call(.never_inline, runBatchWithHint, .{ self, limit - index, .iwram_jumps, null, cross_mappings });
                }
                continue;
            }
        }
        // Enable the additional patterns only after seeing the opcode-table jump.
        if (iwram and !thumb and self.cpu.pipeline.?[0] == arm.opcode_table_jump)
            opcode_handlers = true;
        const cycles = try self.stepInstruction(if (thumb) .sample_irq else .arm, &self.bus);
        index += 1;
        if (self.retireTimedInstruction(cycles)) return index;
        // A control transfer can change the instruction mapping or execution state.
        if (self.cpu.instruction_address >> 24 != region or self.cpu.inArmState() == thumb)
            return index;
    }
    return limit;
}

/// Commit a timed instruction and signal when device service ends the interval.
pub inline fn retireTimedInstruction(self: *Machine, cycles: u64) bool {
    if (self.elapsed_cycles + cycles >= self.bus.batch_deadline) {
        self.bus.flushDeferred();
        self.advanceClock(cycles);
        return true;
    }
    self.elapsed_cycles += cycles;
    self.bus.deferred_cycles += cycles;
    return false;
}

fn advanceClock(self: *Machine, cycles: u64) void {
    const end = self.elapsed_cycles + cycles;
    const before_dma = self.bus.bus_cycles;
    if (end < self.next_display_edge and self.bus.display_dma_elapsed == 0) {
        self.bus.advanceWithinDisplayInterval(cycles);
    } else {
        const old_phase = self.bus.display_phase;
        if (end >= self.next_display_edge) self.next_display_edge = self.renderVisibleLines(end);
        self.bus.advanceDevices(old_phase, cycles);
    }
    self.elapsed_cycles = end;
    self.dma_cycles_pending += self.bus.bus_cycles - before_dma;
}

pub fn renderDmaDisplay(bus: *Bus, elapsed: u64) void {
    const self: *Machine = @fieldParentPtr("bus", bus);
    self.next_display_edge = self.renderVisibleLines(self.elapsed_cycles + elapsed);
}

fn renderVisibleLines(self: *Machine, end: u64) u64 {
    const start = self.elapsed_cycles + self.bus.display_dma_elapsed;
    const line_phase = start % timing.cycles_per_line;
    const next_hblank = timing.cyclesUntil(line_phase, timing.hblank_start, timing.cycles_per_line);
    var edge = start + next_hblank;
    var line_start = start + timing.cycles_per_line - line_phase;
    while (@min(line_start, edge) <= end) {
        if (line_start < edge) {
            const line: usize = @intCast((line_start % timing.cycles_per_frame) / timing.cycles_per_line);
            self.vertical_windows.beginLine(line, &self.bus.display_registers);
            line_start += timing.cycles_per_line;
        } else {
            self.renderAtHBlank(edge);
            edge += timing.cycles_per_line;
        }
    }
    return @min(line_start, edge);
}

inline fn latchOam(self: *Machine) void {
    if (self.bus.oam_latch == .clean) return;
    self.line_oam = self.bus.oam;
    if (self.scanline_cache.worker) |worker| {
        worker.latchOam();
    } else self.scanline_cache.tiled.objects.onLatch();
    if (self.bus.oam_latch == .dirty) self.bus.oam_latch = .clean;
}

fn finishDrawing(self: *Machine) void {
    if (self.scanline_cache.worker) |worker| {
        worker.finish();
        // A latch after the last submitted row still invalidates OBJ coverage.
        self.scanline_cache.tiled.objects.onLatch();
        self.scanline_cache.worker = null;
    }
}

fn renderAtHBlank(self: *Machine, edge: u64) void {
    const line: usize = @intCast((edge % timing.cycles_per_frame) / timing.cycles_per_line);
    const control = self.bus.scanlineDisplayControl();
    defer self.bus.bg_pixels_changed = false;
    // OBJ evaluation for the next line precedes OAM writes during HBlank.
    if (line == timing.lines_per_frame - 1) self.latchOam();
    if (line >= video.height) return;
    defer self.latchOam();
    const revisions: ScanlineCache.Revisions = .{ .bg = self.bus.bg_vram_revision, .obj = self.bus.obj_vram_revision };
    if (line == 0) {
        self.rendered_lines = 0;
        self.scanline_cache.composited_rows = 0;
        self.scanline_cache.active_rows = 0;
        if (!self.scanline_cache.skip_pixels) self.scanline_cache.tiled.startFrame(revisions);
    }
    const cache = &self.scanline_cache;
    defer if (!cache.skip_pixels and line == video.height - 1) {
        self.finishDrawing();
        cache.tiled.finishFrame(revisions);
        const extra = if (self.affine_output) |out| out.rows.count() else 0;
        cache.finishWorkload(extra);
    };
    if (!self.supportsDisplayMode() or self.rendered_lines != line) return;
    self.rendered_lines += 1;
    if (cache.skip_pixels) {
        if (control & 0x80 == 0) {
            var display = self.currentDisplay();
            display.control = control;
            display.advanceTextLatch(line, &self.text_bg_latch);
        }
        return;
    }
    if (self.rendered_lines == video.height) self.rendered_frame_number = edge / timing.cycles_per_frame;

    // A single scheduler advance spanning many HBlanks is usually an idle poll.
    if (self.bus.power_mode == .running and edge - self.elapsed_cycles < timing.cycles_per_line)
        cache.active_rows += 1;

    // Sample the visible line before the bus applies HBlank DMA writes.
    var display = self.currentDisplay();
    display.control = control;
    display.affine_bias = self.bus.display_registers.affine_bias;
    if (self.bus.bg_pixels_changed) display.bg_pixel_mask = &self.bus.bg_pixel_mask;
    display.oam = &self.line_oam;
    const output: ScanlineCache.Output = .{
        .cache = cache,
        .frame = &self.rendered_frame,
        .affine = self.affine_output,
        .latch = &self.text_bg_latch,
    };
    if (cache.worker) |worker| {
        if (worker.submit(line, display, revisions, output)) return;
        // Streaming VRAM exhausted the snapshot budget. Resume in order.
        self.finishDrawing();
        cache.streaming_vram = true;
        self.bus.bg_palette_dirty = true;
    }
    output.draw(line, display, revisions, &self.bus.bg_palette_dirty);
}

test "ARM cartridge loops preserve pixel writes and observe a changed RAM poll" {
    const std = @import("std");
    const words = [_]u32{
        0xe5920004, 0xe3500000, 0x0afffffc, // LDR r0,[r2,#4]; CMP r0,#0; BEQ poll
        0xe0d310b2, 0xe1b01801, 0xe1a01821, // LDRH r1,[r3],#2; LSLS; LSR
        0x11c410b0, 0xe2844002, 0xe2555001, 0x1afffff8, // STRHNE; ADD; SUBS; BNE copy
        0xeafffffe, 0,          0,          0,
    };
    for ([_]u16{ 0, 0x14, 0x4014 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(std.mem.asBytes(&words));
        machine.bus.waitcnt = waitcnt;
        machine.cpu.registers[2] = Bus.iwram_base;
        machine.cpu.registers[3] = Bus.ewram_base;
        machine.cpu.registers[4] = Bus.vram_base;
        machine.cpu.registers[5] = 4;
        machine.bus.ewram[0..8].* = .{ 1, 0, 0, 0, 0x22, 0xff, 0, 3 };
        machine.bus.vram[0..8].* = @splat(0x80);
        var reference = machine;
        for (0..32) |batch| {
            if (batch == 16) {
                machine.bus.iwram[4] = 1;
                reference.bus.iwram[4] = 1;
            }
            const steps = try machine.stepBatch(63);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        }
        try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0x80, 0x80, 0x22, 0xff, 0, 3 }, machine.bus.vram[0..8]);
    }
}

test "ARM cartridge word copies agree with timed steps across sprite and RAM writes" {
    const std = @import("std");
    const words = [_]u32{
        0xe4903004, 0xe4813004, 0xe2522004, 0x1afffffb, // LDR; STR; SUBS; BNE
        0xeafffffe, 0,          0,
    };
    for ([_]u32{ Bus.oam_base, Bus.iwram_base, Bus.oam_base + 0x3fd, Bus.iwram_base + 0x7ffe }) |dst| {
        for ([_]u16{ 0, 0x4014, 0x4317 }) |waitcnt| {
            var machine: Machine = undefined;
            machine.initCartridge(std.mem.asBytes(&words));
            machine.bus.waitcnt = waitcnt;
            machine.cpu.registers[0..3].* = .{ Bus.ewram_base + (dst & 1), dst, 512 };
            for (machine.bus.ewram[0..516], 0..) |*v, n| v.* = @truncate(n);
            var reference = machine;
            for (0..128) |i| {
                const counts = [_]usize{ 1, 2, 3, 13, 64 };
                const steps = try machine.stepBatch(counts[i % counts.len]);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
                if (machine.cpu.registers[2] == 0) break;
            } else return error.CopyDidNotFinish;
        }
    }
}

test "streamed cartridge ARM transfer widths and writeback match timed steps" {
    const std = @import("std");
    const program = [_]u32{
        0xe7e1_0103, // STRB r0,[r1,r3,LSL #2]!
        0xe451_4001, // LDRB r4,[r1],#-1
        0xe1c1_00b0, // STRH r0,[r1]
        0xe191_50d3, // LDRSB r5,[r1,r3]
        0xe151_60f3, // LDRSH r6,[r1,-r3]
        0xe1d1_70b1, // LDRH r7,[r1,#1]
        0xe791_8103, // LDR r8,[r1,r3,LSL #2]
        0x05c1_3001, // STREQB r3,[r1,#1] (skipped)
        0xe491_1004, // LDR r1,[r1],#4 (loaded value wins)
        0xe1c9_00b0, // STRH r0,[r9] updates OAM.
        0xe5c9_0002, // STRB r0,[r9,#2] is ignored by OAM.
        0xeaff_fffe,
        0,
        0,
    };
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |bank| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&program));
            batched.cpu.registers[0] = 0x8081;
            batched.cpu.registers[1] = bank + 0x100;
            batched.cpu.registers[3] = 1;
            batched.cpu.registers[9] = 0x0700_0000;
            batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            var reference = batched;
            const steps = try batched.stepBatch(11);
            try std.testing.expectEqual(@as(usize, 11), steps);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        }
    }
}

test "contended video data and opcode fetches agree between batched and timed execution" {
    const std = @import("std");
    const cases = [_]struct { control: u16, address: u32, thumb: bool, video_code: bool = false }{
        .{ .control = 0x0403, .address = Bus.vram_base, .thumb = false },
        .{ .control = 0x0403, .address = Bus.vram_base, .thumb = true },
        .{ .control = 0x0100, .address = Bus.palette_base, .thumb = true },
        .{ .control = 0x0403, .address = Bus.iwram_base, .thumb = false, .video_code = true },
    };
    const arm_words = [_]u32{ 0xe1d1_00b0, 0xe1c1_00b0, 0xe591_2000, 0xe581_2000, 0xeaff_fffe, 0, 0 };
    const thumb_words = [_]u16{ 0x8808, 0x8008, 0x680a, 0x600a, 0xe7fe, 0, 0 };
    for (cases) |case| {
        var batch: Machine = undefined;
        const rom = if (case.thumb) std.mem.asBytes(&thumb_words) else std.mem.asBytes(&arm_words);
        batch.initCartridge(rom);
        const bus = &batch.bus;
        if (case.thumb) {
            batch.cpu.cpsr |= 1 << 5;
            batch.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        }
        if (case.video_code) {
            @memcpy(bus.vram[0..rom.len], rom);
            batch.cpu.instruction_address = Bus.vram_base;
            batch.cpu.refillArmPipeline(bus);
        }
        batch.cpu.registers[1] = case.address;
        batch.advanceClock(32);
        bus.dispcnt = case.control;
        bus.bg_enable_ready = @truncate(case.control >> 8);
        bus.bg_enable_previous = bus.bg_enable_ready;
        var reference = batch;
        var retired: usize = 0;
        while (retired < 4) {
            const steps = try batch.stepBatch(4 - retired);
            try std.testing.expect(steps != 0);
            retired += steps;
            for (0..steps) |_| try reference.stepTimed();
        }
        try std.testing.expectEqual(reference.elapsed_cycles, batch.elapsed_cycles);
        try std.testing.expectEqualDeep(reference.cpu, batch.cpu);
        try std.testing.expectEqualDeep(reference.bus, batch.bus);
    }
}

test "ARM immediate and register-indexed RAM polls observe HBlank DMA on the same iteration as single stepping" {
    const std = @import("std");
    const cases = [_]struct { load: u32, cmp: u32, index: u32 = 0, expected: u32 = 0x100 }{
        .{ .load = 0xe5d100b5, .cmp = 0xe3500000, .expected = 1 }, // LDRB at +0xb5, CMP r0, #0
        .{ .load = 0xe1d10bb4, .cmp = 0xe3500000 }, // LDRH at +0xb4
        .{ .load = 0xe7910003, .cmp = 0xe1520000, .index = 0xb4 }, // LDR [r1,r3], CMP r2, r0
        .{ .load = 0xe7910103, .cmp = 0xe1500002, .index = 0x2d }, // LDR [r1,r3,LSL #2], CMP r0, r2
        .{ .load = 0xe11100b3, .cmp = 0xe1500002, .index = 0xffff_ff4c }, // LDRH [r1,-r3]
        .{ .load = 0xe1d10bd5, .cmp = 0xe3300000, .expected = 1 }, // LDRSB; TEQ r0,#0
        .{ .load = 0xe1d10bf4, .cmp = 0xe3100c01 }, // LDRSH; TST r0,#0x100
        .{ .load = 0xe1d10bf4, .cmp = 0xe3700000 }, // CMN r0,#0
        .{ .load = 0xe1d10bf4, .cmp = 0xe1520310 }, // CMP r2,r0,LSL r3
    };
    for (cases) |case| {
        const words = [_]u32{
            case.load,  case.cmp,   0x0afffffc, // BEQ back to the load
            0xe3a0402a, 0xeafffffe, 0,
            0,
        };
        for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |base| {
            for ([_]u16{ 0, 0x4317 }) |waitcnt| {
                var batched: Machine = undefined;
                batched.initCartridge(std.mem.asBytes(&words));
                const bus = &batched.bus;
                batched.cpu.registers[1] = base;
                batched.cpu.registers[3] = case.index;
                bus.writeData(u16, Bus.waitcnt_address, waitcnt);
                bus.writeData(u32, Bus.iwram_base, 0x0100);
                if (case.expected == 1) bus.writeData(u8, base + 0xb4, 0x5a);
                bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
                bus.writeData(u32, 0x0400_00D8, base + 0xb4);
                bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
                var reference = batched;
                for (0..64) |_| {
                    const steps = try batched.stepBatch(37);
                    for (0..steps) |_| try reference.stepTimed();
                    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                    try std.testing.expectEqualDeep(reference.bus, batched.bus);
                    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                    try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
                    if (batched.cpu.registers[4] == 42) {
                        try std.testing.expectEqual(case.expected, batched.cpu.registers[0]);
                        break;
                    }
                } else return error.ExpectedDmaWake;
            }
        }
    }
}

test "ARM short cartridge polls match timed execution at display edges and HBlank DMA" {
    const std = @import("std");
    const cases = [_]struct {
        setup: u32,
        load: u32,
        check: u32,
        branch: u32,
        forward: bool = false,
        edge: u64,
        lead: u64 = timing.cycles_per_line + 128,
        literal: u32 = Bus.dispstat_address,
    }{
        // LDR/LDRH and TST or ANDS of the VBlank bit.
        .{ .setup = 0xe59f_1010, .load = 0xe1d1_20b0, .check = 0xe312_0001, .branch = 0x0aff_fffb, .edge = timing.vblank_start },
        .{ .setup = 0xe59f_1010, .load = 0xe1d1_20b0, .check = 0xe212_3001, .branch = 0x1aff_fffb, .edge = timing.vblank_end },
        // MOV/LDRB and CMP of VCOUNT against 160 or 0.
        .{ .setup = 0xe3a0_1301, .load = 0xe5d1_2006, .check = 0xe352_00a0, .branch = 0x1aff_fffb, .edge = timing.vblank_start },
        .{ .setup = 0xe3a0_1301, .load = 0xe5d1_2006, .check = 0xe352_0000, .branch = 0x1aff_fffb, .edge = timing.cycles_per_frame },
        // LDRH/AND and register CMP, first waiting for line 159 and then leaving it.
        .{ .setup = 0xe1d1_20b0, .load = 0xe202_20ff, .check = 0xe152_0003, .branch = 0x1aff_fffb, .edge = timing.vblank_start - timing.cycles_per_line },
        .{ .setup = 0xe1d1_20b0, .load = 0xe202_20ff, .check = 0xe152_0003, .branch = 0x0aff_fffb, .edge = timing.vblank_start, .lead = 800 },
        // The literal reloads the address after LDRH overwrites the same register.
        .{ .setup = 0xe59f_2010, .load = 0xe1d2_20b0, .check = 0xe352_0000, .branch = 0x0aff_fffb, .edge = timing.hblank_start, .lead = 800, .literal = Bus.ewram_base },
        .{ .setup = 0xe59f_2010, .load = 0xe1d2_20b0, .check = 0xe352_0000, .branch = 0x0aff_fffb, .edge = timing.hblank_start, .lead = 800, .literal = Bus.iwram_base + 4 },
        // A word poll branches forward to an unconditional back edge while the flag is zero.
        .{ .setup = 0xe59f_1010, .load = 0xe591_2000, .check = 0xe352_0000, .branch = 0x0a00_0000, .forward = true, .edge = timing.hblank_start, .lead = 800, .literal = Bus.ewram_base },
    };
    for (cases) |case| {
        const words = [_]u32{
            case.setup, case.load,
            case.check, case.branch,
            0xea00_0001, // B to the exit at offset 28.
            if (case.forward) 0xeaff_fff9 else 0, // B to the first load.
            case.literal,
            0xe3a0_402a, 0xeaff_fffe, // MOV r4,#42; B to self.
        };
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&words));
            batched.cpu.registers[1] = Bus.vcount_address;
            batched.cpu.registers[3] = 159;
            const bus = &batched.bus;
            const destination = if (case.literal == Bus.dispstat_address) Bus.ewram_base else case.literal;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.advanceClock(case.edge - case.lead);
            bus.writeData(u32, Bus.iwram_base, 0x1234_5678);
            bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
            bus.writeData(u32, 0x0400_00D8, destination);
            bus.writeData(u32, 0x0400_00DC, 0xA400_0001); // HBlank DMA.
            bus.writeData(u32, 0x0400_0100, 0x0080_ff3f); // Timer overflows during the poll.
            var reference = batched;
            var largest_batch: usize = 0;
            for (0..128) |_| {
                const steps = try batched.stepBatch(113);
                if (batched.cpu.registers[4] != 42) largest_batch = @max(largest_batch, steps);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
                if (batched.cpu.registers[4] == 42) break;
            } else return error.ExpectedPollExit;
            try std.testing.expect(largest_batch > 12);
            // HBlank DMA only transfers on visible scanlines.
            const expected_dma: u32 = if (case.edge <= timing.vblank_start) 0x1234_5678 else 0;
            try std.testing.expectEqual(expected_dma, bus.readData(u32, destination));
        }
    }
}

test "Thumb timer waits match timed reads at a prescaler tick and a counter wrap" {
    const std = @import("std");
    const words = [_]u16{
        0x8820, // LDRH r0,[r4].
        0x1a80, // SUBS r0,r0,r2.
        0x4018, // ANDS r0,r3.
        0x08c0, // LSRS r0,r0,#3.
        0x4288, // CMP r0,r1.
        0xdbf9, // BLT to LDRH.
        0x252a, // MOVS r5,#42.
        0xe7fe, // B to self.
        0,
        0,
    };
    const cases = [_]struct { control: u32, elapsed: u64, baseline: u16, threshold: u32 }{
        .{ .control = 0x00c0_0000, .elapsed = 0xff40, .baseline = 0xff00, .threshold = 64 },
        .{ .control = 0x0081_0000, .elapsed = 512, .baseline = 0, .threshold = 4 },
    };
    for (cases) |case| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&words));
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            bus.timers.write(u32, 0x0400_0108, case.control);
            batched.advanceClock(case.elapsed);
            batched.cpu.registers[1] = case.threshold;
            batched.cpu.registers[2] = case.baseline;
            batched.cpu.registers[3] = 0xffff;
            batched.cpu.registers[4] = 0x0400_0108;
            batched.cpu.cpsr |= Cpu.thumb_bit;
            batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
            var reference = batched;
            for (0..100) |index| {
                const steps = try batched.stepBatch(71);
                if (index == 0) try std.testing.expect(steps > words.len);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                if (batched.cpu.registers[5] == 42) break;
            } else return error.ExpectedThumbTimerPollExit;
            try std.testing.expect(batched.cpu.registers[0] >= case.threshold);
        }
    }
}

test "IRQ register writes around a timer overflow preserve the hardware delivery boundary" {
    const std = @import("std");
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    for ([_]bool{ false, true }) |acknowledge| {
        // The write takes two IWRAM/IO clocks. Place the overflow one clock
        // after, on, or one/two clocks before its data beat.
        for (0..4) |phase| {
            var machine: Machine = undefined;
            machine.initBios(&.{}, &bios);
            const bus = &machine.bus;
            const code = [_]u16{
                if (acknowledge) 0x8008 else 0x6008, // STRH or STR r0,[r1]
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
                0x46C0,
            };
            @memcpy(bus.iwram[0..@sizeOf(@TypeOf(code))], std.mem.asBytes(&code));
            machine.cpu.cpsr = 0x3f;
            machine.cpu.instruction_address = Bus.iwram_base;
            machine.cpu.refillThumbPipeline(bus);
            machine.cpu.registers[0] = if (acknowledge) 8 else 0;
            machine.cpu.registers[1] = if (acknowledge) Bus.if_address else Bus.ie_address;
            bus.writeData(u16, Bus.ie_address, 8);
            bus.writeData(u16, Bus.ime_address, 1);
            bus.timers.write(u32, Timers.base, if (phase == 0) 0x00C0_FFFE else 0x00C0_FFFF);
            bus.timers.write(u16, Timers.base, 0); // Avoid another overflow in the test.
            machine.advanceClock(phase -| 1);
            var batched = machine;
            const expected_irq = phase >= 2 or (acknowledge and phase == 0);
            const expected_if: u16 = if (!acknowledge or phase == 0) 8 else 0;

            // Compare the real decoder and accelerated entry over the short pulse.
            for (0..8) |_| {
                const count = try batched.stepBatch(3);
                for (0..count) |_| try machine.stepTimed();
                try std.testing.expectEqualDeep(machine.cpu, batched.cpu);
                try std.testing.expectEqualDeep(machine.bus, batched.bus);
                try std.testing.expectEqual(machine.elapsed_cycles, batched.elapsed_cycles);
                if (machine.cpu.mode() == .irq or machine.cpu.instruction_address >= Bus.iwram_base + 14) break;
            }
            try std.testing.expectEqual(expected_irq, machine.cpu.mode() == .irq);
            try std.testing.expectEqual(expected_if, bus.irq_flags);
        }
    }
}

test "IWRAM Thumb IRQ accesses stay batched until an enable exposes a pending IRQ" {
    const std = @import("std");
    for ([_]bool{ true, false }) |acknowledge| {
        const words = [_]u16{
            0x8808, // LDRH r0,[r1] (IF).
            if (acknowledge) 0x8008 else 0x800a, // STRH r0 or r2,[r1].
            0x801a, // STRH r2,[r3] (IME).
            0x881c, // LDRH r4,[r3].
            0x272a, // MOVS r7,#42.
            0xe7fe, // B to self.
        };
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        const bus = &batched.bus;
        for (words, 0..) |word, index| {
            std.mem.writeInt(u16, bus.iwram[index * 2 ..][0..2], word, .little);
        }
        bus.irq_enable = 2;
        bus.irq_flags = 2;
        batched.cpu.cpsr |= Cpu.thumb_bit;
        batched.cpu.instruction_address = Bus.iwram_base;
        batched.cpu.registers[1] = Bus.if_address;
        batched.cpu.registers[2] = 1;
        batched.cpu.registers[3] = Bus.ime_address;
        batched.cpu.refillThumbPipeline(bus);
        var reference = batched;
        const steps = try batched.stepBatch(5);
        try std.testing.expectEqual(if (acknowledge) @as(usize, 5) else 3, steps);
        for (0..steps) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expect(!bus.irqLine());
        if (!acknowledge) {
            try std.testing.expectEqual(@as(u2, 2), bus.irq_assert_delay);
            try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
            try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expect(bus.irqLine());
        }
    }
}

test "Thumb paired timer polls preserve timed reads at prescaler ticks and cascade rollover" {
    const std = @import("std");
    const words = [_]u16{
        0x8823, // LDRH r3,[r4].
        0x0419, // LSLS r1,r3,#16.
        0x882a, // LDRH r2,[r5].
        0x1889, // ADDS r1,r1,r2.
        0x1b89, // SUBS r1,r1,r6.
        0x1a42, // SUBS r2,r0,r1.
        0x2a00, // CMP r2,#0.
        0xdcf7, // BGT to the high read.
        0x272a, // MOVS r7,#42.
        0xe7fe, // B to self.
    };
    const cases = [_]struct { low: u32, high: u16, threshold: u32 }{
        .{ .low = 0x00c0_ff00, .high = 0xffff, .threshold = 400 },
        .{ .low = 0x0082_4000, .high = 0x1234, .threshold = 3 },
    };
    for (cases) |case| {
        for ([_]u16{ 0, 0x000c, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&words));
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            bus.timers.write(u32, Timers.base + 8, case.low);
            bus.timers.write(u32, Timers.base + 12, 0x0084_0000 | @as(u32, case.high));
            // Hold the starting counters and reload both halves to zero at overflow.
            bus.timers.write(u16, Timers.base + 8, 0);
            bus.timers.write(u16, Timers.base + 12, 0);
            batched.cpu.registers[0] = case.threshold;
            batched.cpu.registers[4] = Timers.base + 12;
            batched.cpu.registers[5] = Timers.base + 8;
            batched.cpu.registers[6] = (@as(u32, case.high) << 16) | (case.low & 0xffff);
            batched.cpu.cpsr |= Cpu.thumb_bit;
            batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
            // The first lookahead can start a fresh sequence after a data access.
            bus.next_fetch_nonsequential = waitcnt == 0x000c;
            var reference = batched;
            for (0..100) |index| {
                const steps = try batched.stepBatch(71);
                if (index == 0) try std.testing.expect(steps > words.len);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, bus.*);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqual(
                    reference.dma_cycles_pending,
                    batched.dma_cycles_pending,
                );
                if (batched.cpu.registers[7] == 42) break;
            } else return error.ExpectedPairedTimerPollExit;
        }
    }
}

test "ARM and Thumb cartridge cascade polls match timed reads through a timer overflow" {
    const std = @import("std");
    const arm = [_]u32{
        0xe1d1_30b0, // LDRH r3,[r1].
        0xe152_0003, // CMP r2,r3.
        0xcaff_fffc, // BGT to LDRH.
        0xe3a0_402a, // MOV r4,#42.
        0xeaff_fffe, // B to self.
        0,
        0,
    };
    const thumb = [_]u16{
        0x880b, // LDRH r3,[r1].
        0x429a, // CMP r2,r3.
        0xdcfc, // BGT to LDRH.
        0x242a, // MOVS r4,#42.
        0xe7fe, // B to self.
        0,
        0,
    };
    inline for (.{ .arm, .thumb }) |mode| {
        for ([_]u16{ 0, 0x4314 }) |waitcnt| {
            var batched: Machine = undefined;
            const rom: []const u8 = if (mode == .arm) std.mem.asBytes(&arm) else std.mem.asBytes(&thumb);
            batched.initCartridge(rom);
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.advanceClock(timing.hblank_start - 280);
            bus.timers.write(u32, 0x0400_0108, 0x00c0_fd00); // Timer 2 drives timer 3.
            bus.timers.write(u32, 0x0400_010c, 0x0084_0005);
            batched.cpu.registers[1] = 0x0400_010c;
            batched.cpu.registers[2] = 6;
            if (mode == .arm) {
                batched.cpu.refillArmPipeline(bus);
            } else {
                batched.cpu.cpsr |= Cpu.thumb_bit;
                batched.cpu.refillThumbPipeline(bus);
            }
            var reference = batched;
            for (0..48) |index| {
                const steps = try batched.stepBatch(53);
                if (index == 0) try std.testing.expect(steps > arm.len);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                if (batched.cpu.registers[4] == 42) break;
            } else return error.ExpectedCascadePollExit;
            try std.testing.expectEqual(@as(u32, 6), batched.cpu.registers[3]);
        }
    }
}

test "IWRAM ARM status register reads match timed execution in the IRQ bank" {
    const std = @import("std");
    const words = [_]u32{
        0xe10f_0000, // MRS r0,CPSR.
        0xe14f_d000, // MRS sp,SPSR.
        0x110f_1000, // MRSNE r1,CPSR.
        0xe280_2001, // ADD r2,r0,#1.
        0,
        0,
    };
    var batch: Machine = undefined;
    batch.initCartridge(&.{});
    const bus = &batch.bus;
    @memcpy(bus.iwram[0..@sizeOf(@TypeOf(words))], std.mem.asBytes(&words));
    batch.cpu.cpsr = 0x4000_0092;
    batch.cpu.spsr[batch.cpu.savedStatusIndex().?] = 0x6000_001f;
    batch.cpu.instruction_address = Bus.iwram_base;
    batch.cpu.refillArmPipeline(bus);
    var reference = batch;
    const span = batch.cpu.runMappedArm(bus, bus.codeMapping(.iwram), 4, 4, false);
    try std.testing.expectEqual(@as(usize, 4), span.steps);
    for (0..span.steps) |_| try reference.stepTimed();
    bus.advanceWithinDisplayInterval(span.cycles);
    try std.testing.expectEqualDeep(reference.cpu, batch.cpu);
    try std.testing.expectEqualDeep(reference.bus, batch.bus);
}

test "ARM cartridge VCOUNT and blend writes match timed stepping after an ALU span" {
    const std = @import("std");
    const words = [_]u32{
        0xe3a0_0301, // MOV r0,#0x04000000.
        0xe1d0_30b6, // LDRH r3,[r0,#6].
        0xe1a0_3803, // LSL r3,r3,#16.
        0xe1a0_3823, // LSR r3,r3,#16.
        0xe3a0_2010, // MOV r2,#16.
        0xe353_0083, // CMP r3,#131.
        0xe1c0_25b2, // STRH r2,[r0,#82].
        0xeaff_fffe,
        0,
        0,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batch: Machine = undefined;
        batch.initCartridge(std.mem.asBytes(&words));
        const bus = &batch.bus;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        batch.cpu.refillArmPipeline(bus);
        batch.advanceClock(140 * timing.cycles_per_line);
        var reference = batch;
        const steps = try batch.stepBatch(7);
        try std.testing.expectEqual(@as(usize, 7), steps);
        for (0..steps) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batch.cpu);
        try std.testing.expectEqualDeep(reference.bus, batch.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batch.elapsed_cycles);
        try std.testing.expectEqual(@as(u16, 16), bus.display_registers.stored(0x0400_0052));
    }
}

test "IWRAM ARM VCOUNT polls match timed stepping across scanline edges" {
    const std = @import("std");
    const cases = [_]struct { branch: u32, edge: u64, masked: bool = true }{
        .{ .branch = 0x8aff_fffb, .edge = timing.cycles_per_frame }, // BHI, line 227 to 0.
        .{ .branch = 0x9aff_fffb, .edge = 161 * timing.cycles_per_line }, // BLS, line 160 to 161.
        .{ .branch = 0x8aff_fffc, .edge = timing.cycles_per_frame, .masked = false },
        .{ .branch = 0x9aff_fffc, .edge = 161 * timing.cycles_per_line, .masked = false },
    };
    for (cases) |case| {
        const words = [_]u32{
            0xe1d2_10b6, // LDRH r1,[r2,#6].
            0xe201_10ff, // AND r1,r1,#255.
            0xe351_00a0, // CMP r1,#160.
            case.branch,
            0xe3a0_402a, // MOV r4,#42.
            0xeaff_fffe, // B to self.
            0,
            0,
        };
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        const bus = &batched.bus;
        var offset: usize = 0;
        for (words, 0..) |word, index| {
            if (!case.masked and index == 1) continue;
            std.mem.writeInt(u32, bus.iwram[offset..][0..4], word, .little);
            offset += 4;
        }
        batched.advanceClock(case.edge - 204);
        bus.writeData(u32, 0x0400_0100, 0x0080_ff80); // Timer overflows during the poll.
        batched.cpu.registers[2] = Bus.dispcnt_address;
        batched.cpu.instruction_address = Bus.iwram_base;
        batched.cpu.refillArmPipeline(bus);
        // The old load retires once, then the branch must fetch the replacement.
        var rewritten = batched;
        std.mem.writeInt(u32, rewritten.bus.iwram[0..4], 0xe3a0_402b, .little); // MOV r4,#43.
        var rewritten_reference = rewritten;
        const rewritten_steps = try rewritten.stepBatch(8);
        for (0..rewritten_steps) |_| try rewritten_reference.stepTimed();
        try std.testing.expectEqual(@as(usize, 8), rewritten_steps);
        try std.testing.expectEqualDeep(rewritten_reference.cpu, rewritten.cpu);
        try std.testing.expectEqualDeep(rewritten_reference.bus, rewritten.bus);
        try std.testing.expectEqual(@as(u32, 43), rewritten.cpu.registers[4]);

        var reference = batched;
        for (0..24) |index| {
            const steps = try batched.stepBatch(33);
            if (index == 0) try std.testing.expectEqual(@as(usize, 33), steps);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            if (batched.cpu.registers[4] == 42) break;
        } else return error.ExpectedScanlinePollExit;
        try std.testing.expectEqual(@as(u32, @intCast(case.edge / timing.cycles_per_line %
            timing.lines_per_frame)), batched.cpu.registers[1]);
    }
}

test "an uninterrupted CPU batch stops at the first display edge" {
    const std = @import("std");
    const rom = [_]u8{ 0xFE, 0xFF, 0xFF, 0xEA }; // B to self.
    var batched: Machine = undefined;
    batched.initCartridge(&rom);
    var reference = batched;
    const edge = reference.next_display_edge;
    var steps: usize = 0;
    while (reference.elapsed_cycles < edge) : (steps += 1) try reference.stepTimed();
    try std.testing.expect(steps > 16);
    try std.testing.expectEqual(steps, try batched.stepBatch(timing.cycles_per_line));
    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    try std.testing.expectEqual(reference.bus.display_phase, batched.bus.display_phase);
    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
}

test "one device interval follows BIOS ARM into cartridge Thumb" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    bios[0..4].* = .{ 0x10, 0xFF, 0x2F, 0xE1 }; // BX r0.
    const rom = [_]u8{ 0x2A, 0x21, 0xFE, 0xE7, 0, 0, 0, 0 }; // MOV r1, #42; B to self.
    var batched: Machine = undefined;
    batched.initBios(&rom, &bios);
    batched.cpu.registers[0] = Bus.rom_base | 1;
    var reference = batched;

    const count = try batched.stepBatch(32);
    try std.testing.expectEqual(@as(usize, 32), count);
    for (0..count) |_| try reference.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), batched.cpu.registers[1]);
    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
    try std.testing.expectEqualDeep(reference.bus, batched.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
}

test "cartridge fast boot exposes the post-BIOS fetch latch" {
    const std = @import("std");
    const rom = [_]u32{
        0xe3a0_0000, // MOV r0,#0
        0xe590_1000, // LDR r1,[r0]
        0xe5d0_2006, // LDRB r2,[r0,#6]
        0xeaff_fffe, // B to self
    };
    const bios: [Bus.bios_size_bytes]u8 = @splat(0);
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(std.mem.sliceAsBytes(&rom), &bios);
    for (0..3) |_| try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xe129_f000), machine.cpu.registers[1]);
    try std.testing.expectEqual(@as(u32, 0x29), machine.cpu.registers[2]);
}

test "an IRQ interval crosses the Thumb callback and ARM return before resampling the IRQ" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0x18..0x1c], 0xe12fff10, .little); // BX r0
    std.mem.writeInt(u32, bios[0x30..0x34], 0xe25ef004, .little); // SUBS pc,lr,#4
    var rom: [32]u8 = @splat(0);
    std.mem.writeInt(u32, rom[0..4], 0xe2855001, .little); // foreground ADD r5,r5,#1
    std.mem.writeInt(u16, rom[16..18], 0x3401, .little); // callback ADD r4,#1
    std.mem.writeInt(u16, rom[18..20], 0x4708, .little); // BX r1
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(&rom, &bios);
    machine.cpu.registers[0] = Bus.rom_base + 17;
    machine.cpu.registers[1] = 0x30;
    machine.bus.irq_enable = 2;
    machine.bus.ime_enabled = true;
    machine.bus.requestInterrupt(2);
    var reference = machine;
    for ([_]usize{ 1, 4, 1 }) |expected| {
        const count = try machine.stepBatch(if (expected == 4) 16 else 1);
        try std.testing.expectEqual(expected, count);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    }
    try std.testing.expectEqual(@as(u32, 0x18), machine.cpu.instruction_address);
    try std.testing.expectEqual(@as(u32, 1), machine.cpu.registers[4]);
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.registers[5]);
}

test "mixed ARM execution keeps BIOS visibility correct across cartridge branches" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0..4], 0xe12f_ff10, .little); // BX r0 to cartridge.
    std.mem.writeInt(u32, bios[16..20], 0xe593_5000, .little); // LDR r5,[r3] from BIOS.
    const words = [_]u32{ 0xe593_4000, 0xe12f_ff12, 0xe1a0_0000, 0xe1a0_0000 };
    var machine: Machine = undefined;
    machine.initBios(std.mem.sliceAsBytes(&words), &bios);
    machine.cpu.registers[0] = Bus.rom_base;
    machine.cpu.registers[2] = 16;
    var reference = machine;
    for (0..4) |_| try reference.stepTimed();
    try std.testing.expectEqual(@as(usize, 4), try machine.stepBatch(4));
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
}

test "BIOS arithmetic follows bank changes across batches" {
    const std = @import("std");
    // Each MSR leaves the fast path. The next ALU instruction must see the new bank.
    const words = [_]u32{
        0xE321_F01F, // MSR CPSR_c, #0x1F (system)
        0xE3A0_D003, // MOV sp, #3
        0xE321_F012, // MSR CPSR_c, #0x12 (IRQ)
        0xE3A0_D005, // MOV sp, #5
        0xE1B0_ED1F, // MOVS lr, pc, LSL sp
        0xE321_F011, // MSR CPSR_c, #0x11 (FIQ)
        0xE28D_8001, // ADD r8, sp, #1
        0xE321_F010, // MSR CPSR_c, #0x10 (user)
        0xE28D_E001, // ADD lr, sp, #1
    };
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    for (words, 0..) |word, i| std.mem.writeInt(u32, bios[i * 4 ..][0..4], word, .little);
    var machine: Machine = undefined;
    machine.initBios(&.{}, &bios);
    machine.cpu.banked.fiq[5] = 7;
    var reference = machine;
    var remaining: usize = words.len;
    while (remaining > 0) {
        const count = try machine.stepBatch(remaining);
        try std.testing.expect(count > 0 and count <= remaining);
        for (0..count) |_| try reference.stepTimed();
        remaining -= count;
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    }
    try std.testing.expectEqual(@as(u32, 4), machine.cpu.registers[14]);
    try std.testing.expectEqual(@as(u32, 8), machine.cpu.banked.fiq[0]);
    try std.testing.expectEqual(@as(u32, (16 + 12) << 5), machine.cpu.banked.irq[1]);
}

test "BIOS LZ77 WRAM and VRAM calls match timed steps through the copy and return" {
    const std = @import("std");
    const bios = @embedFile("emibios");
    for ([_]u8{ 0x11, 0x12 }) |swi| {
        var rom: [64]u8 = @splat(0);
        rom[0..4].* = .{ 0, 0, swi, 0xef };
        rom[4..8].* = .{ 0xfe, 0xff, 0xff, 0xea }; // B to self.
        // Two literals, then an 18-byte backreference with distance two.
        rom[32..41].* = .{ 0x10, 20, 0, 0, 0x20, 0x12, 0x34, 0xf0, 1 };
        var machine: Machine = undefined;
        machine.initCartridgeWithBios(&rom, bios);
        machine.cpu.registers[0] = Bus.rom_base + 32;
        machine.cpu.registers[1] = if (swi == 0x11) Bus.ewram_base else Bus.vram_base;
        machine.bus.writeData(u16, Bus.waitcnt_address, 0x401c);
        machine.advanceClock(timing.hblank_start - 40);
        var reference = machine;

        // Vary the instruction budget so the last fetch, data sequence, banked
        // registers and flags are checked at different points within the loop.
        for (0..512) |i| {
            const count = try machine.stepBatch(1 + i % 11);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            if (machine.cpu.instruction_address == Bus.rom_base + 4) break;
        } else return error.BiosDidNotReturn;
        const result = if (swi == 0x11) machine.bus.ewram[0..20] else machine.bus.vram[0..20];
        try std.testing.expectEqualSlices(u8, &([_]u8{ 0x12, 0x34 } ** 10), result);
    }
}

test "BIOS CpuSet halfword copies observe HBlank DMA during the transfer" {
    const std = @import("std");
    const rom = [_]u8{ 0, 0, 0x0b, 0xef, 0xfe, 0xff, 0xff, 0xea }; // SWI CpuSet, then B to self.
    for ([_]usize{ 2048, 4096 }) |bytes| {
        var machine: Machine = undefined;
        machine.initCartridgeWithBios(&rom, @embedFile("emibios"));
        machine.cpu.registers[0] = Bus.ewram_base;
        machine.cpu.registers[1] = Bus.vram_base + 0x10000 - 512;
        machine.cpu.registers[2] = @intCast(bytes / 2);
        for (machine.bus.ewram[0..bytes], 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 8));
        // HBlank DMA changes a source word before CpuSet reaches the BG/OBJ boundary.
        machine.bus.writeData(u32, Bus.iwram_base, 0xace1_cafe);
        machine.bus.writeData(u32, 0x0400_00d4, Bus.iwram_base);
        machine.bus.writeData(u32, 0x0400_00d8, Bus.ewram_base + 512);
        machine.bus.writeData(u32, 0x0400_00dc, 0xa400_0001);
        var reference = machine;
        for (0..512) |i| {
            const steps = try machine.stepBatch(127 + i % 11);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            if (machine.cpu.instruction_address == Bus.rom_base + 4) break;
        } else return error.BiosDidNotReturn;
        try std.testing.expectEqual(0xace1_cafe, std.mem.readInt(u32, machine.bus.vram[0x10000..][0..4], .little));
        try std.testing.expectEqualSlices(u8, machine.bus.ewram[0..bytes], machine.bus.vram[0xfe00..][0..bytes]);
    }
}

test "BIOS halfword copies respect the end of mapped VRAM in tile and bitmap modes" {
    const std = @import("std");
    const rom = [_]u8{ 0, 0, 0x0b, 0xef, 0xfe, 0xff, 0xff, 0xea };
    for ([_]u16{ 0, 3 }) |mode| {
        var machine: Machine = undefined;
        machine.initCartridgeWithBios(&rom, @embedFile("emibios"));
        machine.bus.dispcnt = mode;
        machine.cpu.registers[0] = Bus.iwram_base;
        machine.cpu.registers[1] = Bus.vram_base + machine.bus.vram.len - 10;
        machine.cpu.registers[2] = 32;
        for (machine.bus.iwram[0..64], 0..) |*byte, i| byte.* = @intCast(i + 1);
        var reference = machine;
        for (0..128) |i| {
            const count = try machine.stepBatch(17 + i % 47);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            if (machine.cpu.instruction_address == Bus.rom_base + 4) break;
        } else return error.BiosDidNotReturn;
        try std.testing.expectEqualSlices(u8, machine.bus.iwram[0..10], machine.bus.vram[machine.bus.vram.len - 10 ..]);
        try std.testing.expectEqual(@as(u8, if (mode == 0) 11 else 0), machine.bus.vram[0x10000]);
    }
}

test "BIOS CpuSet halfword fills match timed execution through a display edge" {
    const std = @import("std");
    const rom = [_]u8{ 0, 0, 0x0b, 0xef, 0xfe, 0xff, 0xff, 0xea };
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base + 0x104, Bus.vram_base + 0xffc0 }) |dest| {
        var machine: Machine = undefined;
        machine.initCartridgeWithBios(&rom, @embedFile("emibios"));
        machine.cpu.registers[0..3].* = .{ Bus.iwram_base, dest, (1 << 24) | 256 };
        machine.bus.writeData(u16, Bus.iwram_base, 0x9275);
        machine.advanceClock(timing.hblank_start - 190);
        var reference = machine;
        for (0..256) |i| {
            const limits = [_]usize{ 71, 8, 119 };
            const count = try machine.stepBatch(limits[i % limits.len]);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            if (machine.cpu.instruction_address == Bus.rom_base + 4) break;
        } else return error.BiosDidNotReturn;
    }
}

test "BIOS Thumb display polls match single steps across scanlines and branch exits" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    // LDRH r3, [r2, #2]; CMP r3, #1; BNE back; B .
    bios[0x102..0x10a].* = .{ 0x53, 0x88, 1, 0x2b, 0xfc, 0xd1, 0xfe, 0xe7 };
    var machine: Machine = undefined;
    machine.initBios(&.{}, &bios);
    machine.cpu.cpsr = 0x3f;
    machine.cpu.registers[2] = Bus.dispstat_address;
    machine.cpu.instruction_address = 0x102;
    machine.cpu.refillThumbPipeline(&machine.bus);
    var reference = machine;
    for ([_]usize{ 6, 19, 1000, 1000, 17, 17 }) |limit| {
        const count = try machine.stepBatch(limit);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
    try std.testing.expectEqual(0x108, machine.cpu.instruction_address);
}

test "BIOS Thumb VRAM run-length decoding matches timed steps at device edges" {
    const std = @import("std");
    const bios = @embedFile("emibios");
    var rom: [64]u8 = @splat(0);
    rom[0..4].* = .{ 0, 0, 0x15, 0xef }; // SWI RLUnCompVram.
    rom[4..8].* = .{ 0xfe, 0xff, 0xff, 0xea };
    // Mix odd-length runs and literals so packed halfwords cross run boundaries.
    rom[32..44].* = .{ 0x30, 12, 0, 0, 0x82, 0xa5, 2, 1, 2, 3, 0x81, 0xc7 };
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(&rom, bios);
    machine.cpu.registers[0] = Bus.rom_base + 32;
    machine.cpu.registers[1] = Bus.vram_base;
    var reference = machine;
    // Stop around individual Thumb fetches and then batch across a display edge.
    var entered = false;
    for (0..1024) |i| {
        if (!entered and !machine.cpu.inArmState()) {
            entered = true;
            const advance = timing.cyclesUntil(machine.elapsed_cycles % timing.cycles_per_line, timing.hblank_start - 32, timing.cycles_per_line);
            machine.advanceClock(advance);
            reference.advanceClock(advance);
        }
        const count = try machine.stepBatch(1 + i % 8);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        if (machine.cpu.instruction_address == Bus.rom_base + 4) break;
    } else return error.BiosDidNotReturn;
    try std.testing.expect(entered);
    const expected = [_]u8{ 0xa5, 0xa5, 0xa5, 0xa5, 0xa5, 1, 2, 3, 0xc7, 0xc7, 0xc7, 0xc7 };
    try std.testing.expectEqualSlices(u8, &expected, machine.bus.vram[0..expected.len]);
}

test "BIOS CpuSet word copies and fills match timed steps across memory and display boundaries" {
    const std = @import("std");
    const bios = @embedFile("emibios");
    const rom = [_]u8{ 0, 0, 0x0b, 0xef, 0xfe, 0xff, 0xff, 0xea }; // SWI CpuSet, then B .
    const destinations = [_]u32{
        Bus.ewram_base,           Bus.iwram_base + 4,     Bus.iwram_base + 0x8004,
        Bus.palette_base + 0x1e0, Bus.vram_base + 0xffe0, Bus.oam_base + 0x3e0,
    };
    for (destinations) |dest| {
        for ([_]bool{ false, true }) |fill| {
            var machine: Machine = undefined;
            machine.initCartridgeWithBios(&rom, bios);
            machine.bus.oam_latch = .clean;
            machine.bus.bg_palette_dirty = false;
            machine.cpu.registers[0..3].* = .{ Bus.iwram_base, dest, (1 << 26) | (@as(u32, @intFromBool(fill)) << 24) | 64 };
            for (machine.bus.iwram[0..256], 0..) |*v, j| v.* = @truncate(j + 1);
            machine.advanceClock(timing.hblank_start - 90);
            var reference = machine;
            for (0..256) |j| {
                const limits = [_]usize{ 1, 7, 81, 26 };
                const count = try machine.stepBatch(limits[j % limits.len]);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
                if (machine.cpu.instruction_address == Bus.rom_base + 4) break;
            } else return error.BiosDidNotReturn;
        }
    }
}

test "BIOS conditional block copy matches timed execution at transfer boundaries" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0..4], 0x38b0_03fc, .little); // LDMLOIA r0!, {r2-r9}
    std.mem.writeInt(u32, bios[4..8], 0x38a1_03fc, .little); // STMLOIA r1!, {r2-r9}
    for ([_]bool{ false, true }) |carry| {
        var machine: Machine = undefined;
        machine.initBios(&.{}, &bios);
        if (carry) machine.cpu.cpsr |= 1 << 29;
        machine.cpu.registers[0] = Bus.ewram_base;
        machine.cpu.registers[1] = Bus.vram_base;
        for (0..32) |i| machine.bus.ewram[i] = @intCast(i + 1);
        var reference = machine;
        for (0..2) |index| {
            const budget: u64 = if (carry) 1 else if (index == 0) 50 else 17;
            const code = machine.bus.codeMapping(.bios);
            try std.testing.expectEqual(0, machine.cpu.runBiosArm(&machine.bus, code, 1, budget - 1).steps);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            const run = machine.cpu.runBiosArm(&machine.bus, code, 1, budget);
            try std.testing.expectEqual(1, run.steps);
            machine.advanceClock(run.cycles);
            try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        }
    }
}

test "BIOS signed byte loads and multiplies match timed execution at cycle boundaries" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0..4], 0xe1d0_10d0, .little); // LDRSB r1, [r0]
    std.mem.writeInt(u32, bios[4..8], 0xe002_0391, .little); // MUL r2, r1, r3
    const rom = [_]u8{ 0x81, 0 };
    bios[0x80] = rom[0];
    for ([_]u32{ 0x80, Bus.iwram_base, Bus.rom_base }) |address| {
        var machine: Machine = undefined;
        machine.initBios(&rom, &bios);
        machine.cpu.registers[0] = address;
        machine.cpu.registers[3] = 0x1_0203;
        machine.bus.iwram[0] = rom[0];
        var reference = machine;
        for (0..2) |_| {
            const start = reference.elapsed_cycles;
            try reference.stepTimed();
            const budget = reference.elapsed_cycles - start;
            const code = machine.bus.codeMapping(.bios);
            try std.testing.expectEqual(
                0,
                machine.cpu.runBiosArm(&machine.bus, code, 1, budget - 1).steps,
            );
            const run = machine.cpu.runBiosArm(&machine.bus, code, 1, budget);
            try std.testing.expectEqual(1, run.steps);
            machine.advanceClock(run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        }
    }
}

test "BIOS ARM batches quiet IME writes and work RAM halfword loads" {
    const std = @import("std");
    const words = [_]u32{
        0xe5c0_1208, // STRB r1, [r0, #0x208] (disable IME).
        0xe150_20b8, // LDRH r2, [r0, #-8] (BIOS IRQ flags).
        0xe5c0_3208, // STRB r3, [r0, #0x208] (enable IME).
        0xe1a0_0000,
        0xe1a0_0000,
    };
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    for (words, 0..) |word, i| std.mem.writeInt(u32, bios[i * 4 ..][0..4], word, .little);
    for ([_]bool{ false, true }) |pending| {
        var machine: Machine = undefined;
        machine.initBios(&.{}, &bios);
        machine.cpu.registers[0] = Bus.dispcnt_address;
        machine.cpu.registers[3] = 1;
        machine.bus.irq_enable = 2;
        machine.bus.irq_flags = if (pending) 2 else 0;
        std.mem.writeInt(u16, machine.bus.iwram[0x7ff8..][0..2], 0x4321, .little);
        var reference = machine;
        const code = machine.bus.codeMapping(.bios);
        const run = machine.cpu.runBiosArm(&machine.bus, code, 3, 8);
        try std.testing.expectEqual(if (pending) @as(usize, 2) else 3, run.steps);
        machine.advanceClock(run.cycles);
        for (0..run.steps) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    }
}

test "BIOS span leaves a store queued at a device edge and hands MMIO to the timed bus" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0..4], 0xe0c1_00b2, .little); // STRH r0, [r1], #2
    std.mem.writeInt(u32, bios[4..8], 0xe5d3_2000, .little); // LDRB r2, [r3]
    std.mem.writeInt(u32, bios[8..12], 0xeaff_fffe, .little);
    var machine: Machine = undefined;
    machine.initBios(&.{}, &bios);
    machine.cpu.registers[0] = 0xabcd;
    machine.cpu.registers[1] = Bus.vram_base;
    machine.cpu.registers[3] = Bus.vcount_address;
    machine.advanceClock(timing.hblank_start - 2);
    var reference = machine;
    try std.testing.expectEqual(@as(usize, 0), machine.cpu.runBiosArm(&machine.bus, machine.bus.codeMapping(.bios), 3, 1).steps);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(@as(usize, 1), try machine.stepBatch(3));
    try reference.stepTimed();
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(@as(usize, 0), machine.cpu.runBiosArm(&machine.bus, machine.bus.codeMapping(.bios), 3, 100).steps);
    try std.testing.expectEqual(@as(usize, 1), try machine.stepBatch(1));
    try reference.stepTimed();
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
}

test "mapped keypad and display control reads stay in the batch up to a device edge" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const words = [_]u32{
        0xe590_2001, // LDR r2, [r0, #1] (rotate KEYINPUT and KEYCNT)
        0xe1d0_30d0, // LDRSB r3, [r0]
        0xe1d0_40b2, // LDRH r4, [r0, #2]
        0xe591_5000, // LDR r5, [r1] (DISPCNT and GREENSWAP)
        0xe1d1_60b4, // LDRH r6, [r1, #4] (timed DISPSTAT)
    };
    for (words, 0..) |word, i| machine.bus.writeData(u32, Bus.ewram_base + @as(u32, @intCast(4 * i)), word);
    machine.cpu.registers[0] = Bus.keyinput_address;
    machine.cpu.registers[1] = Bus.dispcnt_address;
    machine.bus.writeData(u16, Bus.keycnt_address, 0x4001);
    machine.bus.writeData(u32, Bus.dispcnt_address, 0x0001_0403);
    for ([_]u10{ 0, 1 }) |buttons| {
        machine.bus.setPressedButtons(buttons);
        machine.cpu.instruction_address = Bus.ewram_base;
        machine.cpu.refillArmPipeline(&machine.bus);
        var reference = machine;
        try std.testing.expectEqual(@as(usize, 4), try machine.stepBatch(4));
        for (0..4) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        try std.testing.expect(machine.bus.input_polled);
        try std.testing.expectEqual(@as(u32, 0xffff_ffff) - buttons, machine.cpu.registers[3]);
        try std.testing.expectEqual(@as(u32, 0x4001), machine.cpu.registers[4]);
        try std.testing.expectEqual(@as(u32, 0x0001_0403), machine.cpu.registers[5]);

        // Read status as the LCD enters HBlank. Both executions must see the new flag.
        const to_edge = timing.hblank_start + timing.cycles_per_line - machine.elapsed_cycles % timing.cycles_per_line;
        machine.advanceClock(to_edge - 1);
        reference.advanceClock(to_edge - 1);
        _ = try machine.stepBatch(1);
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expect(machine.cpu.registers[6] & 2 != 0);
    }
}

test "IWRAM ARM batch observes an IRQ enabled by a guest store" {
    const std = @import("std");
    const bios: [Bus.bios_size_bytes]u8 = @splat(0);
    var batched: Machine = undefined;
    batched.initCartridgeWithBios(&.{}, &bios);
    batched.bus.writeData(u32, Bus.iwram_base, 0xE3A0_0001); // MOV r0, #1
    batched.bus.writeData(u32, Bus.iwram_base + 4, 0xE1C1_00B0); // STRH r0, [r1]
    batched.bus.writeData(u32, Bus.iwram_base + 8, 0xE3A0_202A); // MOV r2, #42
    batched.bus.writeData(u32, Bus.iwram_base + 12, 0xE3A0_3007); // MOV r3, #7
    batched.cpu.registers[1] = Bus.ime_address;
    batched.cpu.instruction_address = Bus.iwram_base;
    batched.cpu.refillArmPipeline(&batched.bus);
    batched.bus.irq_enable = 1;
    batched.bus.requestInterrupt(1);
    var reference = batched;
    try std.testing.expectEqual(@as(usize, 2), try batched.stepBatch(8));
    try std.testing.expectEqual(@as(u2, 2), batched.bus.irq_assert_delay);
    for (0..2) |_| {
        try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
    }
    try std.testing.expect(batched.bus.irqLine());
    try std.testing.expectEqual(@as(u32, 42), batched.cpu.registers[2]);
    try std.testing.expectEqual(@as(u32, 7), batched.cpu.registers[3]);
    try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
    for (0..5) |_| try reference.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x18), batched.cpu.instruction_address);
    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
}

test "mapped RAM dispatch keeps prefetched ARM instructions across HBlank DMA and a switch to Thumb" {
    const std = @import("std");
    for ([_]u32{ Bus.ewram_base + 0x3fff8, Bus.iwram_base + 0x7ff8, Bus.vram_base + 0x17ff8 }) |start| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const words = [_]u32{
            0xe283_3001, // ADD r3, r3, #1
            0xe282_2001, // ADD r2, r2, #1 (DMA replaces this with MOV r2, #42)
            0xe353_0002, // CMP r3, #2
            0x1aff_fffb, // BNE back to ADD
            0xe12f_ff15, // BX r5 into Thumb
        };
        for (words, 0..) |word, i| machine.bus.writeData(u32, start + @as(u32, @intCast(4 * i)), word);
        const thumb = (start & 0xff00_0000) + 0x1000;
        machine.bus.writeData(u16, thumb, 0x2601); // MOV r6, #1
        machine.bus.writeData(u16, thumb + 2, 0x3601); // ADD r6, #1
        machine.bus.writeData(u16, thumb + 4, 0xE7FD); // B to ADD
        machine.cpu.registers[5] = thumb + 1;
        machine.cpu.instruction_address = start;
        machine.cpu.refillArmPipeline(&machine.bus);
        const source = Bus.ewram_base + 0x8000;
        machine.bus.writeData(u32, source, 0xe3a0_202a);
        machine.bus.writeData(u32, 0x0400_00d4, source);
        machine.bus.writeData(u32, 0x0400_00d8, start + 4);
        machine.bus.writeData(u32, 0x0400_00dc, 0xa400_0001);
        machine.advanceClock(timing.hblank_start - 1);
        var reference = machine;
        var saw_old_opcode = false;
        for ([_]usize{ 1, 1, 1, 2, 3, 6, 8, 27 }) |limit| {
            const count = try machine.stepBatch(limit);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            saw_old_opcode = saw_old_opcode or machine.cpu.registers[2] == 1;
        }
        try std.testing.expect(saw_old_opcode);
        try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[2]);
        try std.testing.expect(machine.cpu.registers[6] > 1);
    }
}

test "IWRAM ARM batch stops after switching to Thumb" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    machine.bus.writeData(u32, Bus.iwram_base, 0xE12F_FF10); // BX r0
    machine.bus.writeData(u16, Bus.iwram_base + 8, 0x212A); // MOV r1, #42
    machine.cpu.registers[0] = Bus.iwram_base + 9;
    machine.cpu.instruction_address = Bus.iwram_base;
    machine.cpu.refillArmPipeline(&machine.bus);
    try std.testing.expectEqual(@as(usize, 1), try machine.stepBatch(8));
    _ = try machine.stepBatch(1);
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[1]);
}

test "IWRAM Thumb spans preserve queued code and save reads across HBlank" {
    const std = @import("std");
    const start = Bus.iwram_base + 0x7FFA;
    const program = [_]u16{
        0x7008, // STRB r0, [r1] patches the instruction fetched by this store.
        0x7835, // LDRB r5, [r6]
        0x2201, // MOV r2, #1 (patched to #42 on the second visit)
        0x3401, // ADD r4, #1
        0x2C01, // CMP r4, #1
        0xD0FA, // BEQ to LDRB across the IWRAM mirror boundary
        0x4282, // CMP r2, r0
        0xE7FD, // B to CMP
    };
    for ([_]u32{ Bus.ewram_base, 0x0E00_0000, 0x0F00_0000 }, 0..) |source, case| {
        var machine: Machine = undefined;
        machine.initCartridge("FLASH_V126");
        const bus = &machine.bus;
        bus.save.storage[0] = 0x55;
        if (case == 2) bus.save.flash.pending_erase = .{ .offset = 0, .size = 4096, .cycles_left = 8 };
        for (program, 0..) |op, i| bus.writeData(u16, start + @as(u32, @intCast(i * 2)), op);
        bus.writeData(u32, Bus.iwram_base + 0x80, 0x7B);
        bus.writeData(u32, 0x0400_00D4, Bus.iwram_base + 0x80);
        bus.writeData(u32, 0x0400_00D8, Bus.ewram_base);
        bus.writeData(u32, 0x0400_00DC, 0xA400_0001); // Transfer one word on HBlank.
        machine.elapsed_cycles = timing.hblank_start - 7;
        bus.display_phase = machine.elapsed_cycles;
        machine.cpu.cpsr |= 1 << 5;
        machine.cpu.instruction_address = start;
        machine.cpu.pipeline = bus.fetchThumbPair(start);
        machine.cpu.registers[0] = 42;
        machine.cpu.registers[1] = start + 4;
        machine.cpu.registers[6] = source;
        var reference = machine;
        var saw_prefetched = false;
        for ([_]usize{ 1, 1, 1, 1, 1, 8, 8, 8, 8 }) |limit| {
            const count = try machine.stepBatch(limit);
            try std.testing.expect(count > 0 and count <= limit);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            try std.testing.expectEqual(reference.dma_cycles_pending, machine.dma_cycles_pending);
            if (machine.cpu.instruction_address == start + 6 and machine.cpu.registers[4] == 0) {
                try std.testing.expectEqual(@as(u32, 1), machine.cpu.registers[2]);
                saw_prefetched = true;
            }
        }
        try std.testing.expect(saw_prefetched);
        try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[2]);
        try std.testing.expectEqual(@as(u8, 0x7B), bus.ewram[0]);
    }
}

test "bounded Thumb byte searches preserve both exits and see HBlank DMA writes" {
    const std = @import("std");
    for ([_]bool{ false, true }) |reverse| {
        for ([_]bool{ false, true }) |stop_on_byte| {
            var machine: Machine = undefined;
            machine.initCartridge(&.{});
            const bus = &machine.bus;
            const pc = if (reverse) Bus.iwram_base + 0x400 else Bus.ewram_base + 0x400;
            const data = if (reverse) Bus.ewram_base else Bus.iwram_base;
            // Downward uses a signed inclusive bound and BEQ. Upward uses an unsigned exclusive bound and BNE.
            const program = [_]u16{
                if (reverse) 0x3c01 else 0x3401, // SUBS/ADDS r4,#1
                if (reverse) 0x42a1 else 0x428c, // CMP r1,r4 or r4,r1
                if (reverse) 0xdc04 else 0xd204, // BGT/BHS to bound exit
                0x7825,
                0x2dff,
                if (reverse) 0xd0f9 else 0xd1f9,
                0xe7fe,
                0x46c0,
                0xe7fe,
                0x46c0,
            };
            for (program, 0..) |op, i| bus.writeData(u16, pc + @as(u32, @intCast(2 * i)), op);
            const initial: u8 = if (reverse) 0xff else 0;
            @memset(bus.ramTransferSpan(u8, data, 64).?, initial);
            // The next HBlank can change the remaining search even when it bisects an iteration.
            const replacement: u8 = if (stop_on_byte) ~initial else initial;
            bus.writeData(u32, data + 128, @as(u32, replacement) * 0x01010101);
            bus.writeData(u32, 0x040000d4, data + 128);
            bus.writeData(u32, 0x040000d8, data + 32);
            bus.writeData(u32, 0x040000dc, 0xa4000001);
            machine.advanceClock(timing.hblank_start - 125);
            machine.cpu.cpsr |= Cpu.thumb_bit;
            machine.cpu.instruction_address = pc;
            machine.cpu.pipeline = bus.fetchThumbPair(pc);
            machine.cpu.registers[4] = data + @as(u32, if (reverse) 64 else 0);
            machine.cpu.registers[1] = data + @as(u32, if (reverse) 0 else 64);

            var reference = machine;
            for (0..64) |i| {
                const limits = [_]usize{ 2, 61, 7, 79 };
                const n = try machine.stepBatch(limits[i % limits.len]);
                for (0..n) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, bus.*);
                try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
                try std.testing.expectEqual(reference.dma_cycles_pending, machine.dma_cycles_pending);
                if (machine.cpu.instruction_address == pc + @as(u32, if (stop_on_byte) 12 else 16)) break;
            } else return error.ScanDidNotFinish;
        }
    }
}

test "Work RAM Thumb transfers and register operations match timed execution across HBlank DMA" {
    const std = @import("std");
    const program = [_]u16{
        0x8008, // STRH r0, [r1] patches the instruction already fetched at pc+4.
        0x4698, // MOV r8, r3
        0x2201, // MOV r2, #1
        0x4C08, // LDR r4, [pc, #32] uses this instruction's aligned PC.
        0x9401, // STR r4, [sp, #4]
        0x9D01, // LDR r5, [sp, #4]
        0x4355, // MUL r5, r2
        0x4095, // LSL r5, r2
        0x5EBE, // LDRSH r6, [r7, r2] reads an odd address.
        0x4643, // MOV r3, r8
        0x4670, // MOV r0, lr
        0x467B, // MOV r3, pc hands off to the timed interpreter.
        0xE7FE, // B to self
    };
    for ([_]u32{ Bus.iwram_base + 0x102, Bus.ewram_base + 0x102 }) |pc| for (1..42) |distance| {
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        const bus = &batched.bus;
        for (program, 0..) |op, i| bus.writeData(u16, pc + @as(u32, @intCast(2 * i)), op);
        bus.writeData(u32, ((pc + 10) & ~@as(u32, 3)) + 32, 0x3456_7890);
        bus.writeData(u32, Bus.iwram_base, 0xFFFF_8000);
        bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
        bus.writeData(u32, 0x0400_00D8, Bus.ewram_base);
        bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
        batched.elapsed_cycles = timing.hblank_start - distance;
        bus.display_phase = batched.elapsed_cycles;
        batched.cpu.cpsr = 0x31; // Thumb in FIQ mode exercises banked r8, SP and LR.
        batched.cpu.instruction_address = pc;
        batched.cpu.pipeline = bus.fetchThumbPair(pc);
        batched.cpu.registers[0] = 0x222A;
        batched.cpu.registers[1] = pc + 4;
        batched.cpu.registers[3] = 0x1234;
        batched.cpu.registers[7] = Bus.ewram_base;
        batched.cpu.writeGeneralRegister(13, Bus.ewram_base + 32);
        batched.cpu.writeGeneralRegister(14, 0x8765);
        var reference = batched;
        for (0..program.len + 2) |_| {
            const count = try batched.stepBatch(program.len);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
            if (batched.cpu.instruction_address == pc + 24) break;
        } else return error.ThumbProgramDidNotFinish;
        try std.testing.expectEqual(@as(u32, 1), batched.cpu.registers[2]);
        try std.testing.expectEqual(@as(u32, 0x68AC_F120), batched.cpu.registers[5]);
        try std.testing.expectEqual(@as(u32, 0x1234), batched.cpu.readRegister(8));
        try std.testing.expectEqual(@as(u32, pc + 26), batched.cpu.registers[3]);
        try std.testing.expectEqual(@as(u16, 0x222A), bus.readData(u16, pc + 4));
    };
}

test "Thumb polling observes HBlank DMA at the same instruction as single stepping" {
    const std = @import("std");
    const roms = [_][]const u8{
        &.{
            0x08, 0x68, // LDR r0, [r1]
            0x00, 0x28, // CMP r0, #0
            0xFC, 0xD0, // BEQ to LDR
            0x2A, 0x24, // MOV r4, #42
            0xFE, 0xE7, // B to self
        },
        &.{
            0x91, 0x8B, // LDRH r1, [r2, #28]
            0x18, 0x1C, // ADD r0, r3, #0
            0x08, 0x40, // AND r0, r1
            0x00, 0x28, // CMP r0, #0
            0xFA, 0xD0, // BEQ to LDRH
            0x2A, 0x24, // MOV r4, #42
            0xFE, 0xE7, // B to self
        },
        &.{
            0xC0, 0x46, // NOP (MOV r8, r8)
            0x08, 0x88, // LDRH r0, [r1]
            0x00, 0x28, // CMP r0, #0
            0xFB, 0xD0, // BEQ to NOP
            0x2A, 0x24, // MOV r4, #42
            0xFE, 0xE7, // B to self
        },
    };
    for (roms, [_]u32{ Bus.ewram_base, Bus.iwram_base + 0x100, Bus.ewram_base }) |rom, flag_address| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(rom);
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            bus.writeData(u32, Bus.iwram_base, 1);
            bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
            bus.writeData(u32, 0x0400_00D8, flag_address);
            bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
            batched.cpu.registers[1] = flag_address;
            batched.cpu.registers[2] = flag_address - 28;
            batched.cpu.registers[3] = 1;
            batched.cpu.registers[8] = 0x1234_5678;
            const pc = Bus.rom_base + 0x0200_0000;
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.instruction_address = pc;
            batched.cpu.pipeline = .{ bus.fetch16(pc, .nonsequential), bus.fetch16(pc + 2, .sequential) };
            var cache: BatchCache(.standard) = .{};
            cache.thumb.frame_end = timing.vblank_start;
            var reference = batched;
            for (0..64) |i| {
                const limit = [_]usize{ 1, 4, 17, 200 };
                const count = try batched.stepBatchCached(limit[i % limit.len], .standard, &cache);
                try std.testing.expect(count > 0 and count <= limit[i % limit.len]);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                if (batched.cpu.registers[4] == 42) break;
            } else return error.DmaNotObserved;
            for (cache.thumb.pcs, 0..) |tag, slot| {
                if (tag != 0 and cache.thumb.entries[slot].addresses[0] == flag_address) break;
            } else return error.PollLoopNotCached;
        }
    }
}

test "Thumb literal paths only bypass poll discovery if every forward branch ends it" {
    const std = @import("std");
    for ([_]bool{ false, true }) |loops| {
        var rom = [_]u8{
            0x03, 0x48, // LDR r0,[pc,#12] reads zero
            0x00, 0x28, // CMP r0,#0
            0x01, 0xd0, // BEQ past the store and return
            0x0a, 0x70, // STRB r2,[r1]
            0x70, 0x47, // BX lr
            0x0a, 0x70, // STRB r2,[r1], or B to the first LDR
            0xfe, 0xe7, // B to self
            0,    0,
            0,    0,
            0,    0,
        };
        if (loops) std.mem.writeInt(u16, rom[10..12], 0xe7f9, .little);
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        machine.cpu.registers[1] = Bus.iwram_base;
        machine.cpu.registers[2] = 42;
        machine.cpu.cpsr |= Cpu.thumb_bit;
        machine.cpu.pipeline = machine.bus.fetchThumbPair(Bus.rom_base);
        var reference = machine;
        var cache: BatchCache(.standard) = .{};
        const count = try machine.stepBatchCached(32, .standard, &cache);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        try std.testing.expect(std.mem.indexOfScalar(u32, &cache.thumb.literal_paths, Bus.rom_base | @intFromBool(!loops)) != null);
        try std.testing.expectEqual(loops, std.mem.indexOfScalar(u32, &cache.thumb.pcs, Bus.rom_base) != null);
    }
}

test "Thumb ROM literal polls preserve the fetch state at every loop phase and observe VCOUNT" {
    const std = @import("std");
    const rom = [_]u8{
        0x03, 0x4b, // LDR r3, [pc, #12]
        0x1a, 0x88, // LDRH r2, [r3]
        0xff, 0x23, // MOVS r3, #255
        0x13, 0x40, // ANDS r3, r2
        0x01, 0x2b, // CMP r3, #1
        0xf9, 0xd1, // BNE to LDR
        0x2a, 0x24, // MOVS r4, #42
        0xfe, 0xe7, // B to self
        0x06, 0x00, 0x00, 0x04, // VCOUNT
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for (0..6) |phase| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            machine.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            machine.cpu.cpsr |= Cpu.thumb_bit;
            machine.cpu.pipeline = machine.bus.fetchThumbPair(Bus.rom_base);
            for (0..6 + phase) |_| try machine.stepTimed();
            var reference = machine;
            var cache: BatchCache(.standard) = .{};
            const start_pc = machine.cpu.instruction_address;
            // Populate and reuse the entry with two whole-iteration batches.
            for (0..64) |i| {
                const limit: usize = if (i < 2) 24 else 7;
                const count = try machine.stepBatchCached(limit, .standard, &cache);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
                if (i == 1) try std.testing.expect(std.mem.indexOfScalar(u32, &cache.thumb.pcs, start_pc) != null);
                if (machine.cpu.registers[4] == 42) break;
            } else return error.VcountChangeNotObserved;
        }
    }
}

test "Thumb polling rechecks mirrored work RAM after an IRQ handler writes it" {
    const std = @import("std");
    const rom = [_]u8{
        0x08, 0x68, // LDR r0, [r1]
        0x13, 0x5F, // LDRSH r3, [r2, r4]
        0x35, 0x78, // LDRB r5, [r6]
        0x00, 0x2B, // CMP r3, #0
        0xFA, 0xD0, // BEQ to LDR
        0x2A, 0x20, // MOV r0, #42
        0xFE, 0xE7, // B to self
    };
    var bios = [_]u8{0} ** Bus.bios_size_bytes;
    std.mem.writeInt(u32, bios[0x18..][0..4], 0xE58A7000, .little); // STR r7, [r10]
    std.mem.writeInt(u32, bios[0x1C..][0..4], 0xE1C890B0, .little); // STRH r9, [r8] (IF)
    std.mem.writeInt(u32, bios[0x20..][0..4], 0xE25EF004, .little); // SUBS pc, lr, #4

    // The third read either shares the first word or exceeds the two-word watch.
    for ([_]u32{ Bus.iwram_base + 3, Bus.ewram_base + 4 }) |third| {
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &bios);
        const bus = &batched.bus;
        bus.writeData(u16, Bus.dispstat_address, 1 << 4);
        bus.writeData(u16, Bus.ie_address, 1 << 1);
        bus.writeData(u16, Bus.ime_address, 1);
        batched.cpu.registers[1] = Bus.iwram_base;
        batched.cpu.registers[2] = Bus.ewram_base + 0x7_FFFC;
        batched.cpu.registers[4] = 1; // Odd signed-halfword load reads the high byte.
        batched.cpu.registers[6] = third;
        batched.cpu.registers[7] = 0x8000;
        batched.cpu.registers[8] = Bus.if_address;
        batched.cpu.registers[9] = 1 << 1;
        batched.cpu.registers[10] = Bus.ewram_base + 0x3_FFFC;
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        var reference = batched;
        var cache: BatchCache(.standard) = .{};
        cache.thumb.frame_end = timing.vblank_start;
        var cached_loop = false;
        for (0..64) |_| {
            const count = try batched.stepBatchCached(25, .standard, &cache);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            for (cache.thumb.pcs) |tag| {
                if (tag >= Bus.rom_base and tag <= Bus.rom_base + 8) cached_loop = true;
            }
            if (batched.cpu.registers[0] == 42) break;
        } else return error.IrqWriteNotObserved;
        try std.testing.expectEqual(@as(u32, 0xFFFF_FF80), batched.cpu.registers[3]);
        try std.testing.expectEqual(third == Bus.iwram_base + 3, cached_loop);
    }
}

test "a cached Thumb RAM poll spans quiet scanlines up to VCOUNT IRQ or VBlank DMA" {
    const std = @import("std");
    const rom = [_]u8{
        0x08, 0x78, // LDRB r0,[r1]
        0x00, 0x28, // CMP r0,#0
        0xfc, 0xd0, // BEQ to LDRB
        0x2a, 0x24, // MOV r4,#42
        0xfe, 0xe7, // B to self
    };
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    for (0..3) |scenario| {
        const vblank_dma = scenario != 0;
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &bios);
        const bus = &batched.bus;
        // Start near VBlank so both event cases have several quiet scanlines first.
        const start = timing.vblank_start - 8 * timing.cycles_per_line;
        batched.advanceClock(start - batched.elapsed_cycles);
        if (scenario == 2) bus.rtc = .{ .seconds = 59, .phase = std.math.maxInt(u24) - 2 };
        const address = if (vblank_dma) Bus.iwram_base else Bus.ewram_base;
        if (vblank_dma) {
            // HBlank sets IF every line, but IE masks it throughout this RAM wait.
            bus.writeData(u16, Bus.dispstat_address, 1 << 4);
            // The FIFO timer can tick quietly even while another timer has an IRQ armed.
            bus.audio.master_enabled = true;
            for (0..7) |_| bus.audio.write(u32, 0x0400_00a0, 0x1234_5678);
            if (scenario == 1) {
                bus.audio.direct_control = 0x0100;
                bus.timers.write(u32, 0x0400_0100, 0x0080_fe00);
            } else {
                bus.audio.direct_control = 0x0500;
                bus.timers.write(u32, 0x0400_0100, 0x00c1_fc00);
                bus.timers.write(u32, 0x0400_0104, 0x0080_fe00);
                bus.timers.write(u32, 0x0400_010c, 0x0084_0000);
            }
            bus.writeData(u32, Bus.ewram_base, 1);
            bus.writeData(u32, 0x0400_00D4, Bus.ewram_base);
            bus.writeData(u32, 0x0400_00D8, address);
            bus.writeData(u32, 0x0400_00DC, 0x9400_0001);
        } else {
            bus.writeData(u16, Bus.dispstat_address, (158 << 8) | (1 << 5));
            bus.writeData(u16, Bus.ie_address, 1 << 2);
            bus.writeData(u16, Bus.ime_address, 1);
        }
        batched.cpu.registers[1] = address;
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        var reference = batched;
        var cache: BatchCache(.standard) = .{};
        cache.thumb.frame_end = timing.vblank_start;
        var spanned_lines = false;
        for (0..32) |i| {
            const before = batched.elapsed_cycles;
            const limit: usize = if (i == 0) 32 else 4096;
            const count = try batched.stepBatchCached(limit, .standard, &cache);
            try std.testing.expect(count > 0 and count <= limit);
            for (0..count) |_| try reference.stepTimed();
            if (batched.elapsed_cycles - before > 2 * timing.cycles_per_line) spanned_lines = true;
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqual(reference.next_display_edge, batched.next_display_edge);
            try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
            if (vblank_dma and batched.cpu.registers[4] == 42) break;
            if (!vblank_dma and batched.cpu.instruction_address == 0x18) break;
        } else return error.ExpectedPollWake;
        try std.testing.expect(spanned_lines);
        try std.testing.expectEqualDeep(reference.rendered_frame, batched.rendered_frame);
    }
}

test "cached Thumb self-branches match single stepping through HBlank DMA and IRQ" {
    const std = @import("std");
    const rom = [_]u8{ 0xFE, 0xE7, 0, 0, 0, 0, 0, 0 }; // B to self.
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &bios);
        const bus = &batched.bus;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        bus.writeData(u16, Bus.dispstat_address, 1 << 4); // HBlank IRQ.
        bus.writeData(u16, Bus.ie_address, 1 << 1);
        bus.writeData(u16, Bus.ime_address, 1);
        bus.writeData(u32, Bus.iwram_base, 0x1234_5678);
        bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
        bus.writeData(u32, 0x0400_00D8, Bus.ewram_base);
        bus.writeData(u32, 0x0400_00DC, 0xA400_0001); // One word on HBlank.

        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.pipeline = .{
            bus.fetch16(Bus.rom_base, .nonsequential),
            bus.fetch16(Bus.rom_base + 2, .sequential),
        };
        var reference = batched;
        var cache: BatchCache(.standard) = .{};
        cache.thumb.frame_end = timing.vblank_start;
        const limits = [_]usize{ 32, 1, 17, 256 };
        for (0..16) |i| {
            const limit = limits[i % limits.len];
            const count = try batched.stepBatchCached(limit, .standard, &cache);
            try std.testing.expect(count > 0 and count <= limit);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
            if (batched.cpu.instruction_address == 0x18) break;
        } else return error.HBlankIrqNotObserved;
        try std.testing.expectEqual(Bus.rom_base, cache.thumb.pcs[0]);
        try std.testing.expectEqual(@as(u32, 0), cache.thumb.entries[0].addresses[0]);
        try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, Bus.ewram_base));
    }
}

test "an idle Thumb branch spans quiet scanlines and resumes at the timer IRQ" {
    const std = @import("std");
    const rom = [_]u8{ 0xFE, 0xD0, 0, 0, 0, 0, 0, 0 }; // BEQ to self with Z set.
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    var batched: Machine = undefined;
    batched.initCartridgeWithBios(&rom, &bios);
    const bus = &batched.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0403);
    bus.writeData(u32, Bus.vram_base + 2 * video.width * 2, 0x4321_1234);
    bus.timers.write(u32, 0x0400_0100, 0x00C0_E000);
    bus.writeData(u16, Bus.ie_address, 1 << 3);
    bus.writeData(u16, Bus.ime_address, 1);
    batched.cpu.cpsr |= (1 << 5) | (1 << 30);
    batched.cpu.pipeline = .{
        bus.fetch16(Bus.rom_base, .nonsequential),
        bus.fetch16(Bus.rom_base + 2, .sequential),
    };
    var reference = batched;
    var cache: BatchCache(.standard) = .{};
    cache.thumb.frame_end = timing.vblank_start;
    var spanned_lines = false;
    for (0..16) |i| {
        const start = batched.elapsed_cycles;
        const limit: usize = if (i == 0) 32 else 4096;
        const count = try batched.stepBatchCached(limit, .standard, &cache);
        try std.testing.expect(count > 0 and count <= limit);
        for (0..count) |_| try reference.stepTimed();
        if (batched.elapsed_cycles - start > 2 * timing.cycles_per_line) spanned_lines = true;
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expectEqual(reference.next_display_edge, batched.next_display_edge);
        try std.testing.expectEqual(reference.rendered_lines, batched.rendered_lines);
        if (batched.cpu.instruction_address == 0x18) break;
    } else return error.TimerIrqNotObserved;
    try std.testing.expect(spanned_lines);
    try std.testing.expectEqualDeep(reference.rendered_frame, batched.rendered_frame);
}

test "Thumb DMA setup and enable match timed instructions across HBlank" {
    const std = @import("std");
    const rom = [_]u8{
        0x08, 0x60, // STR r0, [r1]       (DMA3 source)
        0x4a, 0x60, // STR r2, [r1, #4]   (DMA3 destination)
        0x8b, 0x60, // STR r3, [r1, #8]   (count and enable)
        0x8c, 0x68, // LDR r4, [r1, #8]
        0xfe, 0xe7, // B to self
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
        batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        batched.bus.writeData(u16, Bus.iwram_base, 0xbeef);
        batched.cpu.registers[0] = Bus.iwram_base;
        batched.cpu.registers[1] = Dma.end - 12;
        batched.cpu.registers[2] = Bus.ewram_base;
        batched.cpu.registers[3] = 0x8000_0001;
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.refillThumbPipeline(&batched.bus);
        batched.elapsed_cycles = timing.hblank_start - 13;
        batched.bus.display_phase = batched.elapsed_cycles;
        batched.next_display_edge = timing.hblank_start;
        var reference = batched;
        var remaining: usize = 6;
        while (remaining != 0) {
            const steps = try batched.stepBatch(remaining);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            remaining -= steps;
        }
        try std.testing.expectEqual(@as(u16, 0xbeef), batched.bus.readData(u16, Bus.ewram_base));
    }
}

test "cartridge Thumb VRAM batches match single stepping through HBlank" {
    const std = @import("std");
    const rom = [_]u8{
        0x08, 0x88, // LDRH r0, [r1]
        0x01, 0x30, // ADDS r0, #1
        0x08, 0x80, // STRH r0, [r1]
        0x0A, 0x68, // LDR r2, [r1]
        0x0A, 0x60, // STR r2, [r1]
        0x0B, 0x78, // LDRB r3, [r1]
        0xFE, 0xE7, // B to self
    };
    // Cover unaligned mapped accesses, a bitmap mirror hole, and an OBJ mirror.
    for ([_]u32{ 0x0000, 0x0001, 0x18000, 0x1C002 }) |offset| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.bus.writeData(u16, Bus.dispcnt_address, 0x0403);
            batched.bus.writeData(u32, Bus.vram_base + offset, 0x1234_5678);
            batched.cpu.registers[1] = Bus.vram_base + offset;
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.pipeline = .{
                batched.bus.fetch16(Bus.rom_base, .nonsequential),
                batched.bus.fetch16(Bus.rom_base + 2, .sequential),
            };
            batched.elapsed_cycles = timing.hblank_start - 13;
            batched.bus.display_phase = batched.elapsed_cycles;
            var reference = batched;
            var remaining: usize = 7;
            while (remaining != 0) {
                const count = try batched.stepBatch(remaining);
                for (0..count) |_| try reference.stepTimed();
                remaining -= count;
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqualSlices(
                    video.Rgb,
                    &reference.rendered_frame[0],
                    &batched.rendered_frame[0],
                );
            }
            // The unaligned LDR rotates the word, making the following STR change it.
            const expected_revision: u64 = if (offset == 0x18000) 0 else if (offset & 3 == 0) 2 else 3;
            try std.testing.expectEqual(expected_revision, batched.bus.bg_vram_revision + batched.bus.obj_vram_revision);
        }
    }
}

test "timed EEPROM reads see write completion inside a Thumb batch" {
    const std = @import("std");
    const rom = [_]u8{
        0x08, 0x88, // LDRH r0, [r1]
        0x0A, 0x88, // LDRH r2, [r1]
        0xFE, 0xE7, // B to self
    };
    for ([_]bool{ false, true }) |observed| {
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
        batched.bus.save.kind = .eeprom512;
        batched.bus.save.eeprom.busy_cycles = 1;
        batched.cpu.registers[1] = 0x0D00_0000;
        if (observed) batched.bus.observed_read = batched.cpu.registers[1];
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.pipeline = batched.bus.fetchThumbPair(Bus.rom_base);
        var reference = batched;
        const count = try batched.stepBatch(2);
        try std.testing.expectEqual(@as(usize, if (observed) 1 else 2), count);
        if (observed) try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
        for (0..2) |_| try reference.stepTimed();
        try std.testing.expectEqual(@as(u32, 0), batched.cpu.registers[0]);
        try std.testing.expectEqual(@as(u32, 1), batched.cpu.registers[2]);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
}

test "EEPROM polling yields to a cartridge minute IRQ" {
    const std = @import("std");
    const rom = [_]u8{ 0x08, 0x88, 0x0A, 0x88, 0xFE, 0xE7 };
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    var batched: Machine = undefined;
    batched.initCartridgeWithBios(&rom, &bios);
    const bus = &batched.bus;
    bus.save.kind = .eeprom512;
    bus.rtc = .{ .seconds = 59, .phase = std.math.maxInt(u24), .battery = .{ .status = 8 } };
    bus.writeData(u16, Bus.ie_address, 1 << 13);
    bus.writeData(u16, Bus.ime_address, 1);
    batched.cpu.registers[1] = 0x0D00_0000;
    batched.cpu.cpsr |= 1 << 5;
    batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
    var reference = batched;
    for (0..2) |_| {
        try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(2));
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
    }
    try std.testing.expectEqual(@as(u32, 0x18), batched.cpu.instruction_address);
}

test "EEPROM ready loops with a RAM abort flag batch only while the write is busy" {
    const std = @import("std");
    const rom = [_]u16{
        0x8808, 0x4018, 0x2800, 0xd108, // LDRH, ANDS, CMP, BNE.
        0x7810, 0x2800, 0xd0f8, // LDRB, CMP, BEQ.
        0x242b, 0xe7fe, // Aborted.
        0x46c0, 0x46c0,
        0x46c0, 0x46c0,
        0x242a, 0xe7fe, 0x46c0, // Ready.
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(std.mem.asBytes(&rom));
        const bus = &machine.bus;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        bus.save.kind = .eeprom512;
        bus.save.eeprom.busy_cycles = 612;
        machine.cpu.registers[1] = 0x0d00_0000;
        machine.cpu.registers[2] = Bus.ewram_base;
        machine.cpu.registers[3] = 1;
        machine.cpu.cpsr |= Cpu.thumb_bit;
        machine.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        for (0..7) |_| try machine.stepTimed();
        var reference = machine;
        const run = @import("thumb.zig").runEepromPoll(
            &machine.cpu,
            bus,
            bus.codeMapping(.rom),
            140,
            780,
        );
        try std.testing.expect(run.steps > 7);
        machine.elapsed_cycles += run.cycles;
        bus.advanceWithinDisplayInterval(run.cycles);
        for (0..run.steps) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        try std.testing.expect(bus.save.eeprom.busy_cycles > 0);

        var aborted = machine;
        aborted.bus.writeData(u8, Bus.ewram_base, 1);
        var abort_reference = aborted;
        for (0..5) |_| {
            const count = try aborted.stepBatch(64);
            for (0..count) |_| try abort_reference.stepTimed();
            try std.testing.expectEqualDeep(abort_reference.cpu, aborted.cpu);
            try std.testing.expectEqualDeep(abort_reference.bus, aborted.bus);
            if (aborted.cpu.registers[4] == 43) break;
        } else return error.EepromAbortNotObserved;
        for (0..8) |_| {
            const count = try machine.stepBatch(64);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            if (machine.cpu.registers[4] == 42) break;
        } else return error.EepromReadyNotObserved;
    }
}

test "cartridge Thumb status loads match timed reads across save completion and a new scanline" {
    const std = @import("std");
    const rom = [_]u8{
        0x28, 0x80, // STRH r0, [r5] starts the ordinary ROM stream.
        0x0A, 0x88, // LDRH r2, [r1] reads the EEPROM ready bit.
        0x1C, 0x88, // LDRH r4, [r3] reads VCOUNT.
        0x8E, 0x5B, // LDRH r6, [r1, r6] reads EEPROM at an odd address.
        0x0F, 0x88, // LDRH r7, [r1]
        0,    0,
        0,    0,
        0,    0,
    };
    for ([_]u16{ 0x0300, 0x4317 }) |waitcnt| {
        for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }) |pc| {
            for ([_]u64{ 7, 21, 23, 200 }) |distance| {
                var initial: Machine = undefined;
                initial.initCartridge(&rom);
                initial.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
                initial.bus.save.kind = .eeprom512;
                initial.bus.save.eeprom.busy_cycles = 12;
                initial.elapsed_cycles = timing.cycles_per_line - distance;
                initial.bus.display_phase = initial.elapsed_cycles;
                initial.next_display_edge = timing.cycles_per_line;
                initial.cpu.cpsr |= 1 << 5;
                initial.cpu.instruction_address = pc;
                initial.cpu.pipeline = initial.bus.fetchThumbPair(pc);
                initial.cpu.registers[1] = 0x0D00_0000;
                initial.cpu.registers[3] = Bus.vcount_address;
                initial.cpu.registers[5] = Bus.iwram_base;
                initial.cpu.registers[6] = 1;
                for (1..6) |limit| {
                    var batched = initial;
                    var reference = initial;
                    var remaining = limit;
                    while (remaining != 0) remaining -= try batched.stepBatch(remaining);
                    for (0..limit) |_| try reference.stepTimed();
                    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                    try std.testing.expectEqualDeep(reference.bus, batched.bus);
                    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                }
            }
        }
    }
}

test "HBlank DMA overlaps the remaining multiply clocks in timed and batched dispatch" {
    const std = @import("std");
    const code = [_]u32{ 0xe000_0291, 0xe1a0_0000, 0xe1a0_0000 }; // MUL r0,r1,r2; NOP; NOP.
    for ([_]u64{ 1, 2, 3, 4 }) |distance| {
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        const bus = &initial.bus;
        @memcpy(bus.iwram[0..@sizeOf(@TypeOf(code))], std.mem.asBytes(&code));
        initial.cpu.instruction_address = Bus.iwram_base;
        initial.cpu.refillArmPipeline(bus);
        initial.cpu.registers[1] = 0x5555_5555;
        initial.cpu.registers[2] = 0x3333_3333;
        bus.writeData(u16, Bus.iwram_base + 0x40, 0x1234);
        bus.writeData(u32, Dma.base, Bus.iwram_base + 0x40);
        bus.writeData(u32, Dma.base + 4, Bus.iwram_base + 0x42);
        bus.writeData(u32, Dma.base + 8, 0xA000_0001);
        initial.advanceClock(timing.hblank_start - distance);
        var timed = initial;
        var batched = initial;
        try timed.stepTimed();
        try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
        try std.testing.expectEqualDeep(timed.cpu, batched.cpu);
        try std.testing.expectEqualDeep(timed.bus, batched.bus);
        try std.testing.expectEqual(timed.elapsed_cycles, batched.elapsed_cycles);

        // One fetch clock and four internal clocks. The request matures two
        // clocks after HBlank; the four-clock DMA then overlaps what remains.
        const overlap = 5 -| (distance + 2);
        const expected = if (overlap != 0) 5 + 4 - overlap else 5;
        try std.testing.expectEqual(initial.elapsed_cycles + expected, timed.elapsed_cycles);
        try std.testing.expectEqual(@as(u64, 4), timed.cpu.internal_cycles - initial.cpu.internal_cycles);
        try std.testing.expectEqual(4 - overlap, timed.bus.cpu_internal_cycles - initial.bus.cpu_internal_cycles);
        try std.testing.expectEqual(@as(u16, if (overlap != 0) 0x1234 else 0), std.mem.readInt(u16, timed.bus.iwram[0x42..0x44], .little));
    }
}

test "HBlank DMA preempts an active timer transfer between read-write pairs" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initBios(&.{}, @embedFile("emibios"));
    const bus = &machine.bus;
    machine.advanceClock(timing.hblank_start - 5);
    bus.power_mode = .halt;
    bus.timers.write(u32, Timers.base, 0x0080_0000);
    bus.writeData(u32, Dma.base, Timers.base);
    bus.writeData(u32, Dma.base + 4, Bus.iwram_base + 0x40);
    bus.writeData(u32, Dma.base + 8, 0xA100_0001);
    bus.writeData(u32, Dma.base + 12, Timers.base);
    bus.writeData(u32, Dma.base + 16, Bus.iwram_base);
    bus.writeData(u32, Dma.base + 20, 0x8100_0008);
    bus.cpu_internal_cycles += 2;
    const before = machine.elapsed_cycles;
    try machine.stepTimed();
    try std.testing.expectEqual(before + 20, machine.elapsed_cycles);
    const first = std.mem.readInt(u16, bus.iwram[0..2], .little);
    const high = std.mem.readInt(u16, bus.iwram[0x40..0x42], .little);
    try std.testing.expectEqual(first + 6, high);
    for (0..8) |index| {
        const offset = index * 2;
        const expected = first + @as(u16, @intCast(offset + if (index >= 3) @as(usize, 2) else 0));
        try std.testing.expectEqual(expected, std.mem.readInt(u16, bus.iwram[offset..][0..2], .little));
    }
    try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
    try std.testing.expectEqual(@as(u64, 0), bus.display_dma_elapsed);
    try std.testing.expectEqual(timing.cycles_per_line, machine.next_display_edge);
}

test "DMA request maturing on the release clock grants before the CPU resumes" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initBios(&.{}, @embedFile("emibios"));
    const bus = &machine.bus;
    machine.advanceClock(timing.hblank_start - 4);
    bus.power_mode = .halt;
    bus.timers.write(u32, Timers.base, 0x0080_0000);
    bus.writeData(u32, Dma.base, Timers.base);
    bus.writeData(u32, Dma.base + 4, Bus.iwram_base + 0x40);
    bus.writeData(u32, Dma.base + 8, 0xA100_0001);
    bus.writeData(u32, Dma.base + 12, Timers.base);
    bus.writeData(u32, Dma.base + 16, Bus.iwram_base);
    bus.writeData(u32, Dma.base + 20, 0x8100_0002);
    bus.cpu_internal_cycles += 2;
    const before = machine.elapsed_cycles;
    try machine.stepTimed();
    try std.testing.expectEqual(before + 10, machine.elapsed_cycles);
    const first = std.mem.readInt(u16, bus.iwram[0..2], .little);
    const high = std.mem.readInt(u16, bus.iwram[0x40..0x42], .little);
    try std.testing.expectEqual(first + 6, high);
    try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
    try std.testing.expectEqual(null, bus.immediate_dma_at);
}

test "ROM DMA restarts its burst timing across an internal-memory preemption" {
    const std = @import("std");
    const rom = comptime blk: {
        var data: [32]u8 = undefined;
        for (&data, 0..) |*byte, index| byte.* = @intCast(index);
        break :blk data;
    };
    var machine: Machine = undefined;
    machine.initBios(&rom, @embedFile("emibios"));
    const bus = &machine.bus;
    machine.advanceClock(timing.hblank_start - 5);
    bus.power_mode = .halt;
    bus.writeData(u32, Dma.base, Bus.iwram_base + 0x100);
    bus.writeData(u32, Dma.base + 4, Bus.iwram_base + 0x40);
    bus.writeData(u32, Dma.base + 8, 0xA000_0001);
    bus.writeData(u32, Dma.base + 12, Bus.rom_base);
    bus.writeData(u32, Dma.base + 16, Bus.iwram_base);
    bus.writeData(u32, Dma.base + 20, 0x8000_0010);
    bus.writeData(u16, Bus.iwram_base + 0x100, 0x7BDE);
    bus.cpu_internal_cycles += 2;
    const before = machine.elapsed_cycles;
    try machine.stepTimed();
    try std.testing.expectEqual(before + 72, machine.elapsed_cycles);
    try std.testing.expectEqualSlices(u8, &rom, bus.iwram[0..rom.len]);
    try std.testing.expectEqual(@as(u16, 0x7BDE), std.mem.readInt(u16, bus.iwram[0x40..0x42], .little));
    try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
}

test "display DMA interrupts ARM and Thumb register transfers at a ready bus boundary" {
    const std = @import("std");
    const cases = [_]struct { edge: u64, distance: u64, control: u32 }{
        .{ .edge = timing.hblank_start, .distance = 5, .control = 0xA400_0000 },
        .{ .edge = timing.vblank_start, .distance = 5, .control = 0x9400_0000 },
        .{ .edge = 2 * timing.cycles_per_line, .distance = 2, .control = 0xB400_0000 },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |thumb_mode| {
            for ([_]bool{ false, true }) |load| {
                var machine: Machine = undefined;
                machine.initCartridge(&.{});
                const bus = &machine.bus;
                const count: u32 = if (thumb_mode) 7 else 8;
                machine.cpu.cpsr = if (thumb_mode) 0x3f else 0x1f;
                machine.cpu.instruction_address = Bus.iwram_base;
                if (thumb_mode) {
                    bus.writeData(u16, Bus.iwram_base, if (load) 0xC8FE else 0xC0FE);
                    machine.cpu.refillThumbPipeline(bus);
                } else {
                    bus.writeData(u32, Bus.iwram_base, if (load) 0xE8B001FE else 0xE8A001FE);
                    machine.cpu.refillArmPipeline(bus);
                }
                machine.cpu.registers[0] = Bus.ewram_base;
                for (0..count) |i| {
                    const offset: u32 = @intCast(i * 4);
                    machine.cpu.registers[i + 1] = 0x11110000 + offset;
                    bus.writeData(u32, Bus.ewram_base + offset, 0x11110000 + offset);
                    bus.writeData(u32, Bus.iwram_base + 0x100 + offset, 0x22220000 + offset);
                }
                machine.advanceClock(case.edge - case.distance);
                const base = Dma.base + 36;
                bus.writeData(u32, base, Bus.iwram_base + 0x100);
                bus.writeData(u32, base + 4, Bus.ewram_base);
                bus.writeData(u32, base + 8, case.control | count);
                bus.video_dma_armed = case.control == 0xB400_0000;
                var batched = machine;
                try machine.stepTimed();
                try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
                try std.testing.expectEqualDeep(machine.cpu, batched.cpu);
                try std.testing.expectEqualDeep(machine.bus, batched.bus);
                try std.testing.expectEqual(machine.elapsed_cycles, batched.elapsed_cycles);
                const clocks = 1 + @as(u64, count) * (6 + 7) + 2 + @intFromBool(load);
                try std.testing.expectEqual(case.edge - case.distance + clocks, machine.elapsed_cycles);
                for (0..count) |i| {
                    const offset: u32 = @intCast(i * 4);
                    const expected = if ((i == 0) == load) 0x11110000 + offset else 0x22220000 + offset;
                    const actual = if (load) machine.cpu.registers[i + 1] else std.mem.readInt(u32, bus.ewram[offset..][0..4], .little);
                    try std.testing.expectEqual(expected, actual);
                }
                try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
                try std.testing.expectEqual(@as(u64, 0), bus.display_dma_elapsed);
            }
        }
    }
}

test "display DMA interrupts the IWRAM stack transfer fast path" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = Bus.iwram_base;
    bus.writeData(u32, Bus.iwram_base, 0xE8BD400F); // LDMIA sp!, {r0-r3, lr}
    machine.cpu.refillArmPipeline(bus);
    machine.cpu.writeGeneralRegister(13, Bus.iwram_base + 0x100);
    for (0..5) |i| {
        const offset: u32 = @intCast(i * 4);
        bus.writeData(u32, Bus.iwram_base + 0x100 + offset, 0x11110000 + offset);
        bus.writeData(u32, Bus.iwram_base + 0x200 + offset, 0x22220000 + offset);
    }
    machine.advanceClock(timing.hblank_start - 1);
    bus.writeData(u32, Dma.base, Bus.iwram_base + 0x200);
    bus.writeData(u32, Dma.base + 4, Bus.iwram_base + 0x100);
    bus.writeData(u32, Dma.base + 8, 0xA400_0005);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, timing.hblank_start - 1 + 19), machine.elapsed_cycles);
    for ([_]u4{ 0, 1, 2, 3, 14 }, 0..) |reg, i| {
        const offset: u32 = @intCast(i * 4);
        try std.testing.expectEqual((if (i < 2) @as(u32, 0x11110000) else 0x22220000) + offset, machine.cpu.readRegister(reg));
    }
}

test "display DMA enabled after HBlank waits for the next edge" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    machine.cpu.cpsr = 0x1f;
    machine.cpu.instruction_address = Bus.iwram_base;
    bus.writeData(u32, Bus.iwram_base, 0xE5801000); // STR r1, [r0]
    machine.cpu.refillArmPipeline(bus);
    machine.cpu.registers[0] = Dma.base + 8;
    machine.cpu.registers[1] = 0xA400_0001;
    bus.writeData(u32, Dma.base, Bus.iwram_base + 0x100);
    bus.writeData(u32, Dma.base + 4, Bus.ewram_base);
    bus.writeData(u32, Bus.iwram_base + 0x100, 0x12345678);
    machine.advanceClock(timing.hblank_start - 1);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u4, 0), bus.display_dma_requests);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bus.ewram[0..4], .little));
    bus.power_mode = .halt;
    for (0..4) |_| try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, bus.ewram[0..4], .little));
}

test "VCOUNT halfword reads yield to scheduled HBlank DMA and IRQ" {
    const std = @import("std");
    const rom = [_]u8{ 0x08, 0x88, 0x0A, 0x88, 0xFE, 0xE7 };
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    var batched: Machine = undefined;
    batched.initCartridgeWithBios(&rom, &bios);
    const bus = &batched.bus;
    bus.writeData(u16, Bus.dispstat_address, 1 << 4);
    bus.writeData(u16, Bus.ie_address, 1 << 1);
    bus.writeData(u16, Bus.ime_address, 1);
    bus.writeData(u32, Bus.iwram_base, 0x1234_5678);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.ewram_base);
    bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
    batched.elapsed_cycles = timing.hblank_start - 1;
    bus.display_phase = batched.elapsed_cycles;
    batched.next_display_edge = timing.hblank_start;
    batched.cpu.registers[1] = Bus.vcount_address;
    batched.cpu.registers[2] = 42;
    batched.cpu.cpsr |= 1 << 5;
    batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
    var reference = batched;
    // The first load crosses HBlank and grants DMA before the load completes.
    // The following instruction boundary takes the IRQ.
    for (0..2) |_| {
        try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(2));
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
    }
    try std.testing.expectEqual(@as(u32, 0x18), batched.cpu.instruction_address);
    try std.testing.expectEqual(@as(u32, 42), batched.cpu.registers[2]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, Bus.ewram_base));
}

test "Thumb display polling samples the correct bus beat across display edges" {
    const std = @import("std");
    var rom = [_]u8{
        0x08, 0x88, // LDRH r0, [r1]
        0x10, 0x42, // TST r0, r2
        0xFC, 0xD0, // BEQ to LDRH
        0x2A, 0x24, // MOV r4, #42
        0xFE, 0xE7, // B to self
    };
    const cases = [_]struct { address: u32, mask: u32, edge: u64, byte: bool = false }{
        .{ .address = Bus.dispstat_address, .mask = 2, .edge = timing.hblank_start },
        .{ .address = Bus.vcount_address, .mask = 1, .edge = timing.cycles_per_line },
        .{ .address = Bus.dispstat_address, .mask = 1, .edge = timing.vblank_start },
        .{ .address = Bus.vcount_address, .mask = 0x20, .edge = timing.vblank_start, .byte = true },
    };
    for (cases) |case| {
        rom[1] = if (case.byte) 0x78 else 0x88; // LDRB or LDRH r0, [r1]
        for ([_]u64{ 2, 11, 13, 200 }) |distance| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            batched.elapsed_cycles = case.edge - distance;
            batched.bus.display_phase = batched.elapsed_cycles;
            batched.next_display_edge = case.edge;
            batched.cpu.registers[1] = case.address;
            batched.cpu.registers[2] = case.mask;
            const pc = if (case.byte) Bus.rom_base else Bus.rom_base + 0x0200_0000;
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.instruction_address = pc;
            batched.cpu.pipeline = .{ batched.bus.fetch16(pc, .nonsequential), batched.bus.fetch16(pc + 2, .sequential) };
            var reference = batched;
            var cache: BatchCache(.standard) = .{};
            var cached_register = false;
            for (0..32) |_| {
                const count = try batched.stepBatchCached(30, .standard, &cache);
                for (cache.thumb.pcs, 0..) |tag, slot| {
                    if (tag != 0 and cache.thumb.entries[slot].addresses[0] == case.address)
                        cached_register = true;
                }
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                if (batched.cpu.registers[4] == 42) break;
            } else return error.DisplayEdgeNotObserved;
            if (distance == 200) try std.testing.expect(cached_register);
        }
    }
}

test "streamed Thumb immediate shifts and branches match timed execution" {
    const std = @import("std");
    // Start with a store so the mixed ROM runner executes the shift and branch.
    var rom = [_]u8{ 0x08, 0x60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    for (0..96) |encoding| {
        const shift: u16 = @intCast(encoding << 6);
        std.mem.writeInt(u16, rom[2..4], shift | 2, .little); // Shift r0 into r2.
        // Thumb conditional branches use D0–DD. DE raises an undefined instruction.
        rom[5] = 0xD0 + @as(u8, @intCast(encoding % 14));
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
        // Condition 14 generates DE00, which fetches the undefined-instruction vector.
        batched.bus.bios = &([_]u8{0} ** Bus.bios_size_bytes);
        batched.cpu.cpsr |= (1 << 5) | (1 << 29);
        batched.cpu.registers[0] = 0x815A_0247;
        batched.cpu.registers[1] = Bus.iwram_base;
        batched.cpu.pipeline = batched.bus.fetchThumbPair(Bus.rom_base);
        var reference = batched;
        try std.testing.expectEqual(@as(usize, 3), try batched.stepBatch(3));
        for (0..3) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
}

test "mixed Thumb run stops at MMIO and an exchange to ARM" {
    const std = @import("std");
    const rom = [_]u8{
        0x01, 0x24, // MOVS r4, #1
        0x08, 0x60, // STR r0, [r1]
        0x0A, 0x68, // LDR r2, [r1]
        0x90, 0x42, // CMP r0, r2
        0x00, 0xD0, // BEQ to STRH
        0xFF, 0x22, // MOVS r2, #255 (skipped)
        0x1A, 0x80, // STRH r2, [r3] (IME)
        0x28, 0x47, // BX r5
    };
    var batched: Machine = undefined;
    batched.initCartridge(&rom);
    batched.bus.writeData(u16, Bus.waitcnt_address, 0x4317);
    batched.cpu.registers[0] = 1;
    batched.cpu.registers[1] = Bus.ewram_base;
    batched.cpu.registers[3] = Bus.ime_address;
    batched.cpu.registers[5] = Bus.iwram_base;
    const pc = Bus.rom_base + 0x0200_0000;
    batched.cpu.cpsr |= 1 << 5;
    batched.cpu.instruction_address = pc;
    batched.cpu.pipeline = .{ batched.bus.fetch16(pc, .nonsequential), batched.bus.fetch16(pc + 2, .sequential) };
    var reference = batched;
    for ([_]usize{ 6, 1 }) |expected| {
        try std.testing.expectEqual(expected, try batched.stepBatch(32));
        for (0..expected) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
    try std.testing.expect(batched.bus.ime_enabled);
    try std.testing.expect(batched.cpu.inArmState());
    try std.testing.expectEqual(Bus.iwram_base, batched.cpu.instruction_address);
}

test "streamed Thumb execution matches single steps across Game Pak pages and device edges" {
    const std = @import("std");
    const start = 0x1FFF0;
    const rom = comptime blk: {
        var data = [_]u8{0} ** (start + 40);
        const words = [_]u16{
            0x4808, // LDR r0, [pc, #32] (literal at start + 36)
            0x6008, // STR r0, [r1]
            0x680A, // LDR r2, [r1]
            0x4690, // MOV r8, r2
            0x4352, // MUL r2, r2
            0x2A09, // CMP r2, #9
            0xD001, // BEQ across the Game Pak page
            0xB100, // Unsupported if reached
            0xB100,
            0x801A, // STRH r2, [r3] (IME)
            0xE7F4, // B to the literal load
        };
        for (words, 0..) |word, i| std.mem.writeInt(u16, data[start + i * 2 ..][0..2], word, .little);
        data[start + 36] = 3;
        break :blk data;
    };
    // Exercise disabled, five-cycle, and two-cycle prefetch in cartridge window 1.
    for ([_]u16{ 0, 0x4317, 0x4397 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
        batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        batched.cpu.registers[1] = Bus.ewram_base + 4;
        batched.cpu.registers[3] = Bus.ime_address;
        const pc = 0x0A00_0000 + start;
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.instruction_address = pc;
        batched.cpu.pipeline = batched.bus.fetchThumbPair(pc);
        var reference = batched;
        for (0..64) |i| {
            const budgets = [_]usize{ 1, 4, 2, 19 };
            const count = try batched.stepBatch(budgets[i % budgets.len]);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        }
        try std.testing.expect(batched.bus.ime_enabled);
    }
}

test "native counted Thumb loops preserve every timed bus beat across a deadline" {
    const std = @import("std");
    const words = [_]u16{
        0x7808, // LDRB r0,[r1]
        0x4350, // MUL r0,r2
        0x6823, // LDR r3,[r4]
        0x181b, // ADD r3,r3,r0
        0xc408, // STMIA r4!,{r3}
        0x3101, 0x3d01, 0x2d00, 0xd1f6, // Increment source, decrement counter, CMP, BNE.
        0xe7fe, 0,      0,
    };
    var rom = [_]u8{0x55} ** 256;
    @memcpy(rom[0 .. words.len * 2], std.mem.asBytes(&words));
    for ([_]u16{ 0, 0x4014, 0x4317 }) |waitcnt| {
        for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |dest| {
            var m: Machine = undefined;
            m.initCartridge(&rom);
            // Cross the GPIO registers during a compiled iteration.
            if (waitcnt == 0x4317) m.bus.gyro = .{ .readable = true };
            m.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            m.cpu.cpsr = 0xf2;
            m.cpu.registers[0..6].* = .{ 0, Bus.rom_base + 0xbc, 0xf000123, 0, dest, 22 };
            m.cpu.pipeline = m.bus.fetchThumbPair(Bus.rom_base);
            var ref = m;
            for ([_]usize{ 64, 7, 35, 91, 23, 64 }) |limit| {
                const steps = try m.stepBatch(limit);
                for (0..steps) |_| try ref.stepTimed();
                try std.testing.expectEqualDeep(ref.cpu, m.cpu);
                try std.testing.expectEqualDeep(ref.bus, m.bus);
                try std.testing.expectEqual(ref.elapsed_cycles, m.elapsed_cycles);
            }
        }
    }
}

test "conditional Thumb byte stores match timed steps across both paths and memory guards" {
    const std = @import("std");
    var rom = [_]u8{0} ** 256;
    const words = [_]u16{
        0x18a8, 0x7841, 0x2955, 0xd002, // ADD r0,r5,r2; LDRB r1,[r0,#1]; CMP #0x55; BEQ skip
        0x18b0, 0x7041, 0x3101, // ADD r0,r6,r2; STRB r1,[r0,#1]; ADD r1,#1
        0x3201, 0x42ba, 0xdbf5, // ADD r2,#1; CMP r2,r7; BLT loop
        0xe7fe, 0,      0,
    };
    @memcpy(rom[0 .. words.len * 2], std.mem.asBytes(&words));
    for (rom[65..129], 0..) |*pixel, i| pixel.* = if (i % 3 == 0) 0x55 else @intCast(i + 1);
    for ([_]u16{ 0, 0x4014, 0x4317 }) |waitcnt| {
        for ([_]u32{ Bus.ewram_base, Bus.ewram_base + 0x3fff8 }) |dest| {
            // Replace the loop at the same PC to exercise both conditional exits and cache validation.
            const unsigned = dest != Bus.ewram_base;
            std.mem.writeInt(u16, rom[6..8], if (unsigned) 0xd102 else 0xd002, .little);
            std.mem.writeInt(u16, rom[18..20], if (unsigned) 0xd3f5 else 0xdbf5, .little);
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            machine.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            machine.cpu.cpsr = 0xf2;
            const source: u32 = if (waitcnt == 0x4317) 0xb8 else 64;
            if (waitcnt == 0x4317) machine.bus.solar = .{ .readable = true };
            machine.cpu.registers[5..8].* = .{ Bus.rom_base + source, dest, 64 };
            machine.cpu.pipeline = machine.bus.fetchThumbPair(Bus.rom_base);
            var reference = machine;
            for (0..128) |i| {
                const limits = [_]usize{ 93, 8, 7, 1, 18 };
                const steps = try machine.stepBatch(limits[i % limits.len]);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
                if (machine.cpu.instruction_address == Bus.rom_base + 20) break;
            } else return error.ExpectedLoopExit;
        }
    }
}

test "Thumb record scans preserve literal timing, memory guards and the first active record" {
    const std = @import("std");
    var rom = [_]u8{0} ** 80;
    const words = [_]u16{
        0x480f, 0x1820, 0x7801, 0x29ff, // Load table pointer, add index, read byte, compare.
        0xd001, 0x3601, 0x3601, // Skip both updates for an empty record.
        0x3401, 0x480c, 0x4284, 0xddf4, // Increment, load bound, CMP, BLE to first literal.
        0xe7fe,
    };
    @memcpy(rom[2..][0 .. words.len * 2], std.mem.asBytes(&words));
    std.mem.writeInt(u32, rom[68..72], 31, .little);
    for ([_]u32{ Bus.iwram_base + 0x8000, Bus.ewram_base + 0x40000, Bus.vram_base }) |table| {
        std.mem.writeInt(u32, rom[64..68], table, .little);
        for ([_]u16{ 0, 0x4014, 0x4317 }) |waitcnt| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            machine.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            for (0..16) |i| machine.bus.writeData(u16, table + @as(u32, @intCast(i * 2)), 0xffff);
            machine.bus.writeData(u16, table + 14, 0x00ff);
            machine.cpu.cpsr |= 1 << 5;
            machine.cpu.instruction_address = Bus.rom_base + 2;
            machine.cpu.pipeline = machine.bus.fetchThumbPair(machine.cpu.instruction_address);
            var reference = machine;
            for (0..128) |i| {
                const limits = [_]usize{ 121, 1, 7, 19 };
                const steps = try machine.stepBatch(limits[i % limits.len]);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
                if (machine.cpu.instruction_address == Bus.rom_base + 24) break;
            } else return error.ExpectedLoopExit;
            try std.testing.expectEqual(@as(u32, 2), machine.cpu.registers[6]);
        }
    }
}

test "Thumb cartridge reads from both work RAM banks preserve the fetch latch and data sequence" {
    const std = @import("std");
    const rom = [_]u8{ 0x11, 0x82, 0x33, 0xc4, 0x55, 0xe6, 0x77, 0x88 };
    const program = [_]u16{
        0x7808, // LDRB r0,[r1]
        0x5e8c, // LDRSH r4,[r1,r2]
        0x680d, // LDR r5,[r1]
        0x4045, // EOR r5,r0
        0xe7fe,
        0,
        0,
    };
    for ([_]u32{ Bus.iwram_base, Bus.ewram_base }) |pc| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            for (program, 0..) |op, i| batched.bus.writeData(u16, pc + @as(u32, @intCast(2 * i)), op);
            batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.cpu.cpsr = 0x3f;
            batched.cpu.registers[1] = Bus.rom_base + 5;
            batched.cpu.registers[2] = 2;
            batched.cpu.instruction_address = pc;
            batched.cpu.pipeline = batched.bus.fetchThumbPair(pc);
            var reference = batched;
            for ([_]usize{ 2, 1, 8 }) |limit| {
                const count = try batched.stepBatch(limit);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            }
            try std.testing.expectEqual(@as(u32, 0xffff_ff88), batched.cpu.registers[4]);
        }
    }
}

test "Thumb register lists in ROM and both work RAM banks match timed steps through base writeback" {
    const std = @import("std");
    const words = [_]u16{
        0xc103, // STMIA r1!,{r0,r1}: store updated base second
        0xc206, // STMIA r2!,{r1,r2}
        0xc40f, // STMIA r4!,{r0-r3}
        0xc501, // STMIA r5!,{r0}
        0xce0f, // LDMIA r6!,{r0-r3}
        0xcfa0, // LDMIA r7!,{r5,r7}: loaded base wins
        0xe7fe,
        0,
        0,
    };
    for ([_]u32{ Bus.rom_base, Bus.iwram_base + 0x100, Bus.ewram_base + 0x100 }) |code| {
        for ([_]u32{ Bus.iwram_base + 0x202, Bus.ewram_base + 0x3fff9 }) |buffer| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&words));
            // Keep the code clear of data wrapping through the EWRAM mirror.
            if (code != Bus.rom_base) {
                for (words, 0..) |word, i| batched.bus.writeData(u16, code + @as(u32, @intCast(i * 2)), word);
            }
            batched.bus.writeData(u16, Bus.waitcnt_address, 0x4317);
            batched.cpu.cpsr = 0xf2;
            batched.cpu.registers[0..8].* = .{ 0x12345678, buffer, buffer + 8, 42, buffer, buffer + 20, buffer, buffer + 4 };
            batched.cpu.instruction_address = code;
            batched.cpu.pipeline = batched.bus.fetchThumbPair(code);
            var reference = batched;
            for ([_]usize{ 1, 1, 2, 1, 17 }) |limit| {
                const count = try batched.stepBatch(limit);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            }
        }
    }
}

test "streamed Thumb calls and stack returns match timed execution" {
    const std = @import("std");
    const rom = comptime blk: {
        var data = [_]u8{0} ** 0x1010;
        std.mem.writeInt(u16, data[0xFFE..0x1000], 0x46B6, .little); // MOV LR, r6
        for ([_]u16{ 0xB510, 0xF7FF, 0xF805, 0xBC10, 0xBC01, 0x4700 }, 0..) |op, i| {
            // Save r4 and LR, call backwards to 0x10, restore, then BX r0.
            std.mem.writeInt(u16, data[0x1000 + 2 * i ..][0..2], op, .little);
        }
        // Store r4 and load the same slot into r1 at the largest SP-relative word offset.
        for ([_]u16{ 0xB5FF, 0x94FF, 0x99FF, 0x242A, 0xBCFF, 0xBC08, 0x4718 }, 0..) |op, i| {
            std.mem.writeInt(u16, data[0x10 + 2 * i ..][0..2], op, .little);
        }
        break :blk data;
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        // Include a misaligned SP and a stack frame that wraps through an IWRAM mirror.
        for ([_]u32{
            Bus.ewram_base + 0x82,
            Bus.iwram_base + 0x80,
            Bus.iwram_base + 0x82,
            Bus.iwram_base + 0x8010,
        }) |sp| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.cpu.cpsr = 0xF2; // Thumb IRQ mode exercises banked SP and LR.
            batched.cpu.banked.irq[0] = sp;
            batched.cpu.registers[6] = Bus.rom_base + 0xFFF;
            batched.cpu.registers[4] = 0x12345678;
            batched.cpu.instruction_address = Bus.rom_base + 0xFFE;
            batched.cpu.pipeline = batched.bus.fetchThumbPair(batched.cpu.instruction_address);
            var reference = batched;
            // Compare at each instruction first, then let calls span device deadlines.
            for (0..48) |i| {
                const count = try batched.stepBatch(if (i < 12) 1 else 17);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            }
        }
    }
}

test "Thumb literal loads preserve Game Pak data timing at the end of a cartridge" {
    const std = @import("std");
    const rom = [_]u8{
        0, 0, 0x02, 0x49, // LDR r1 at PC+2 aligns its literal base down.
        0x02, 0x4A, 0,    0x20, // LDR r2 reads a word straddling the end.
        0,    0,    0,    0,
        0x12, 0x34, 0x56, 0x78,
        0xAB, 0xCD,
    };
    for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }) |base| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.instruction_address = base + 2;
            batched.cpu.pipeline = bus.fetchThumbPair(base + 2);
            if (bus.prefetchEnabled()) {
                // Leave a halfword one clock from completion after the next opcode fetch.
                bus.cartridge_prefetch.advance(2 * bus.cartridge_prefetch.halfword_cycles - 2);
            }
            var reference = batched;
            for (0..3) |_| {
                try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
                try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            }
            try std.testing.expectEqual(@as(u32, 0x7856_3412), batched.cpu.registers[1]);
            try std.testing.expectEqual(@as(u32, 0x0000_CDAB), batched.cpu.registers[2]);
        }
    }
}

test "streamed Thumb ROM data loads match timed reads at each alignment and width" {
    const std = @import("std");
    const rom = [_]u8{
        0x01, 0x68, // LDR r1, [r0]
        0x02, 0x88, // LDRH r2, [r0]
        0x03, 0x78, // LDRB r3, [r0]
        0xC4, 0x57, // LDRSB r4, [r0, r7]
        0xC5, 0x5F, // LDRSH r5, [r0, r7]
        0,    0,
        0,    0,
        0,    0,
        0x80, 0x91,
        0xA2, 0xB3,
        0xC4,
    };
    for ([_]u32{ Bus.rom_base, Bus.iwram_base }) |pc| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            for ([_]u32{ 0x0800_0010, 0x0800_0011, 0x0800_0012, 0x0800_0013, 0x0800_0014, 0x0A00_0011, 0x0C00_0011 }) |address| {
                var batched: Machine = undefined;
                batched.initCartridge(&rom);
                batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
                batched.cpu.cpsr |= 1 << 5;
                batched.cpu.registers[0] = address;
                if (pc == Bus.iwram_base) @memcpy(batched.bus.iwram[0..rom.len], &rom);
                batched.cpu.instruction_address = pc;
                batched.cpu.pipeline = batched.bus.fetchThumbPair(pc);
                var reference = batched;
                // Observe the prefetch FIFO and next Game Pak data address after every width.
                for (0..5) |_| {
                    try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
                    try reference.stepTimed();
                    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                    try std.testing.expectEqualDeep(reference.bus, batched.bus);
                    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                }
            }
        }
    }
}

test "streamed Thumb copy instructions match timed bus and register updates" {
    const std = @import("std");
    const rom = [_]u8{
        0x40, 0xCA, // LDMIA r2!, {r6}
        0xAE, 0x70, // STRB r6, [r5, #2]
        0x04, 0xCA, // LDMIA r2!, {r2}: the loaded base wins.
        0x03, 0xCB, // LDMIA r3!, {r0, r1}
        0x00, 0xCC, // An empty list loads PC.
        0,    0, // Align the source words.
        0x11, 0x22,
        0x33, 0x44,
        0x55, 0x66,
        0x77, 0x88,
    };
    const sources = [_]u32{
        Bus.iwram_base + 1, Bus.ewram_base + 3, Bus.rom_base + 13,
        Bus.rom_base + 17,  0x0A00_000D,        Bus.ie_address,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for (sources) |address| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            if (address >> 24 == 2 or address >> 24 == 3) {
                bus.writeData(u32, address, 0x4433_2211);
                bus.writeData(u32, address + 4, 0x8877_6655);
            }
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.registers[2] = address;
            batched.cpu.registers[3] = Bus.rom_base + 12;
            batched.cpu.registers[4] = Bus.iwram_base + 16;
            batched.cpu.registers[5] = if (address == Bus.rom_base + 17)
                Bus.vram_base
            else
                Bus.ewram_base + 32;
            bus.writeData(u32, Bus.iwram_base + 16, Bus.rom_base);
            batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
            var reference = batched;
            for (0..5) |_| {
                try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
                try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            }
        }
    }
}

test "streamed Thumb VRAM register stores match timed writes at VRAM boundaries" {
    const std = @import("std");
    const words = [_]u16{
        0xc309, // STMIA r3!, {r0, r3}. Store the updated base in the second word.
        0xc003, // STMIA r0!, {r0, r1}. Store the original base in the first word.
        0x3401, // ADDS r4,#1.
        0,
        0,
    };
    for ([_]u32{ 0xfffd, 0x17ffd, 0x1a001 }) |offset| {
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&words));
            const bus = &batched.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            bus.writeData(u16, Bus.dispcnt_address, 3);
            const destination = Bus.vram_base + offset;
            bus.writeData(u32, destination, Bus.vram_base + 0x100);
            batched.cpu.registers[0] = Bus.vram_base + 0x100;
            batched.cpu.registers[1] = 0x8765_4321;
            batched.cpu.registers[3] = destination;
            batched.cpu.cpsr |= Cpu.thumb_bit;
            batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
            var reference = batched;
            for (0..3) |_| {
                try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
                try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            }
        }
    }
}

test "cartridge Thumb VRAM copy batches match timed execution across HBlank" {
    const std = @import("std");
    const words = [_]u16{
        0xcc03, // LDMIA r4!, {r0, r1}.
        0xc303, // STMIA r3!, {r0, r1}.
        0x3a01, // SUBS r2,#1.
        0x2a00, // CMP r2,#0.
        0xd1fa, // BNE to LDMIA.
        0x252a, // MOVS r5,#42.
        0xe7fe, // B to self.
        0,
        0,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridge(std.mem.asBytes(&words));
        const bus = &batched.bus;
        batched.advanceClock(timing.hblank_start - 160);
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        for (0..60) |index| {
            const offset: u32 = @intCast(index * 4);
            bus.writeData(u32, Bus.iwram_base + offset, 0x1000_0000 + offset);
        }
        const destination = Bus.vram_base + 0xffe0;
        bus.writeData(u32, destination, 0x1000_0000); // One store leaves the word unchanged.
        batched.cpu.registers[2] = 30;
        batched.cpu.registers[3] = destination;
        batched.cpu.registers[4] = Bus.iwram_base;
        batched.cpu.cpsr |= Cpu.thumb_bit;
        batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        var reference = batched;
        for (0..16) |_| {
            const steps = try batched.stepBatch(37);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            if (batched.cpu.registers[5] == 42) break;
        } else return error.ExpectedThumbCopyExit;
        try std.testing.expectEqual(@as(u32, 0), batched.cpu.registers[2]);
    }
}

test "cartridge Thumb halfword fills match timed execution across HBlank and EWRAM mirrors" {
    const std = @import("std");
    const original = [_]u16{
        0x803a, 0x3702, 0x0608, 0x2180, 0x0449, 0x1840, 0x0e01, 0x1600, 0x2801, 0xd1f5,
        0x252a, // MOVS r5,#42.
        0xe7fe, // B to self.
        0,
        0,
    };
    const cases = [_]struct { counter: u32, destination: u32, alternate: bool }{
        .{ .counter = 0x7c, .destination = Bus.ewram_base, .alternate = false },
        .{ .counter = 0xf0, .destination = Bus.ewram_base + 0x3fff8, .alternate = false },
        .{ .counter = 0x7c, .destination = Bus.ewram_base, .alternate = true },
    };
    for (cases) |case| {
        var words = original;
        const destination: u3 = if (case.alternate) 2 else 7;
        const value: u3 = if (case.alternate) 5 else 2;
        if (case.alternate) {
            words[0..2].* = .{ 0x8015, 0x3202 };
            words[3..6].* = .{ 0x2780, 0x047f, 0x19c0 };
        }
        for ([_]u16{ 0, 0x4317 }) |waitcnt| {
            var batched: Machine = undefined;
            batched.initCartridge(std.mem.asBytes(&words));
            const bus = &batched.bus;
            batched.advanceClock(timing.hblank_start - 158);
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            bus.writeData(u32, 0x0400_00D4, case.destination);
            bus.writeData(u32, 0x0400_00D8, Bus.iwram_base);
            bus.writeData(u32, 0x0400_00DC, 0xA400_0001); // HBlank DMA.
            batched.cpu.registers[1] = case.counter;
            batched.cpu.registers[value] = 0x1234_abcd;
            batched.cpu.registers[destination] = case.destination;
            batched.cpu.cpsr |= Cpu.thumb_bit;
            batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
            var reference = batched;
            for (0..64) |_| {
                const steps = try batched.stepBatch(67);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
                if (batched.cpu.registers[5] == 42) break;
            } else return error.ExpectedThumbFillExit;
            const count: u8 = 1 -% @as(u8, @truncate(case.counter));
            try std.testing.expectEqual(case.destination + 2 * @as(u32, count), batched.cpu.registers[destination]);
            try std.testing.expectEqual(@as(u32, 1), batched.cpu.registers[1]);
            try std.testing.expectEqual(@as(u32, 0xabcd_abcd), bus.readData(u32, Bus.iwram_base));
        }
    }
}

test "cartridge Thumb counter waits preserve wraparound and observe HBlank DMA" {
    const std = @import("std");
    const words = [_]u16{ 0x8838, 0x3001, 0x8038, 0x8831, 0x2001, 0x4008, 0x2800, 0xd0f7, 0x252a, 0xe7fe, 0, 0 };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridge(std.mem.asBytes(&words));
        const bus = &batched.bus;
        const flag = Bus.iwram_base + 0x40;
        const counter = Bus.iwram_base + 0x80;
        batched.advanceClock(timing.hblank_start - 900);
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        bus.writeData(u16, counter, 0xfffc);
        bus.writeData(u16, Bus.ewram_base, 0x80ff);
        bus.writeData(u32, 0x0400_00D4, Bus.ewram_base);
        bus.writeData(u32, 0x0400_00D8, flag);
        bus.writeData(u32, 0x0400_00DC, 0xa000_0001);
        batched.cpu.registers[6] = flag;
        batched.cpu.registers[7] = counter + @as(u32, @intCast(bus.iwram.len));
        batched.cpu.cpsr |= Cpu.thumb_bit;
        batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        var reference = batched;
        for (0..32) |_| {
            const steps = try batched.stepBatch(63);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
            if (batched.cpu.registers[5] == 42) break;
        } else return error.ExpectedCounterWaitExit;
        try std.testing.expectEqual(@as(u32, 0x80ff), batched.cpu.registers[1]);
        try std.testing.expect(bus.readData(u16, counter) < 0xfffc);
    }
}

test "ARM condition gates undefined instructions and MOV ignores Rn" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x68, 0x05, 0xF0, // Never executed on ARM7TDMI.
        0x2A, 0x00, 0xA1, 0xE3, // MOV r0, #42 with nonzero Rn.
        0x10, 0x00, 0x00, 0x07, // Undefined transfer with EQ false.
        0x10, 0x00, 0x00, 0xE7, // Same encoding with AL.
    };
    var m: Machine = undefined;
    m.initCartridgeWithBios(&rom, &([_]u8{0} ** Bus.bios_size_bytes));
    m.cpu.cpsr &= ~@as(u32, 1 << 30);
    const flags = m.cpu.cpsr;
    for (0..3) |_| try m.stepTimed();
    try std.testing.expectEqual(Bus.rom_base + 12, m.cpu.instruction_address);
    try std.testing.expectEqual(@as(u32, 42), m.cpu.registers[0]);
    try m.stepTimed();
    try std.testing.expectEqual(.undefined_instruction, m.cpu.mode());
    try std.testing.expectEqual(@as(u32, 4), m.cpu.instruction_address);
    try std.testing.expectEqual(Bus.rom_base + 16, m.cpu.readRegister(14));
    try std.testing.expectEqual(flags, m.cpu.readSpsr());
}

test "Thumb undefined exception preserves timing of earlier instructions in the batch" {
    const std = @import("std");
    // Unsupported B100 and the hardware-probed DE01 use different decode paths.
    for ([_][2]u8{ .{ 0x00, 0xB1 }, .{ 0x01, 0xDE } }) |instruction| {
        const rom = [_]u8{
            0x01, 0x20, // MOVS r0, #1
            0x08,           0x60, // STR r0, [r1]
            instruction[0], instruction[1],
            0x00,           0x00,
        };
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &([_]u8{0} ** Bus.bios_size_bytes));
        batched.cpu.registers[1] = Bus.ewram_base;
        const pc = Bus.rom_base + 0x0200_0000;
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.instruction_address = pc;
        batched.cpu.pipeline = .{ batched.bus.fetch16(pc, .nonsequential), batched.bus.fetch16(pc + 2, .sequential) };
        var reference = batched;
        try reference.stepTimed();
        try reference.stepTimed();
        const saved_status = reference.cpu.cpsr;
        try reference.stepTimed();
        try std.testing.expectEqual(saved_status, reference.cpu.readSpsr());
        try std.testing.expectEqual(@as(usize, 3), try batched.stepBatch(3));
        try std.testing.expectEqual(.undefined_instruction, reference.cpu.mode());
        try std.testing.expectEqual(@as(u32, 4), reference.cpu.instruction_address);
        try std.testing.expectEqual(pc + 6, reference.cpu.readRegister(14));
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
}

test "Thumb arithmetic spans hand off to timed MMIO without losing the pipeline" {
    const std = @import("std");
    const rom = [_]u8{
        0x01, 0x30, // ADDS r0, #1
        0x41, 0x00, // LSLS r1, r0, #1
        0x01, 0x39, // SUBS r1, #1
        0x01, 0x29, // CMP r1, #1
        0x13, 0x88, // LDRH r3, [r2] (running timer)
        0xF9, 0xE7, // B to ADDS
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
        batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        batched.cpu.registers[2] = 0x0400_0100;
        batched.bus.writeData(u32, 0x0400_0100, 0x00C0_FFC0);
        const pc = Bus.rom_base + 0x0200_0000;
        batched.cpu.cpsr |= 1 << 5;
        batched.cpu.instruction_address = pc;
        batched.cpu.pipeline = .{ batched.bus.fetch16(pc, .nonsequential), batched.bus.fetch16(pc + 2, .sequential) };
        var reference = batched;
        for (0..64) |_| {
            const count = try batched.stepBatch(19);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        }
    }
}

test "AW2 poll periods match timed Thumb steps up to an instruction or display boundary" {
    const std = @import("std");
    // Sparse Thumb fixture. Only the busy returns, their caller and the keypad
    // routine are executable. Construct the state immediately after LDRH KEYINPUT.
    const rom = try std.testing.allocator.alloc(u8, 0x91000);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    const parts = [_]struct { offset: usize, words: []const u16 }{
        .{ .offset = 0x368E8, .words = &.{ 0xB530, 0x4D14, 0x7828, 0x2800, 0xD121 } },
        .{ .offset = 0x36936, .words = &.{ 0xBC30, 0xBC01, 0x4700, 0x4094, 0x0300 } },
        .{ .offset = 0x369BC, .words = &.{ 0xB530, 0x481F, 0x6801, 0x7809, 0x1C05, 0x2900, 0xD135 } },
        .{ .offset = 0x36A36, .words = &.{ 0xBC30, 0xBC01, 0x4700, 0x0EE8, 0x0809 } },
        .{ .offset = 0x90EE8, .words = &.{ 0x4094, 0x0300 } },
        .{ .offset = 0x36DFE, .words = &.{ 0x6820, 0x2800, 0xD001, 0xF054, 0xFEDA, 0xF000, 0xF806, 0xE7F7 } },
        .{ .offset = 0x8BBBC, .words = &.{0x4700} },
        .{ .offset = 0x36E18, .words = &.{ 0xB500, 0x480B, 0x8801, 0x4A0B, 0x1C10, 0x4388, 0x210F, 0x4008, 0x280F, 0xD10A } },
        .{ .offset = 0x36E42, .words = &.{ 0xBC01, 0x4700 } },
        .{ .offset = 0x36E48, .words = &.{ 0x0130, 0x0400, 0x03FF, 0x0000 } },
    };
    for (parts) |part| {
        for (part.words, 0..) |word, i| std.mem.writeInt(u16, rom[part.offset + 2 * i ..][0..2], word, .little);
    }

    var initial: Machine = undefined;
    initial.initCartridge(rom);
    initial.cartridge_profile = .advance_wars_2_usa;
    initial.cpu.cpsr = 0x2000_003F;
    initial.cpu.instruction_address = 0x0803_6E1E;
    initial.cpu.pipeline = .{ 0x4A0B, 0x1C10 };
    const r = &initial.cpu.registers;
    r[0] = Bus.keyinput_address;
    r[1] = 0x3FE;
    r[2] = 0x3FF;
    r[4] = 0x0300_40EC;
    r[5] = 0x1234_5678;
    r[13] = 0x0300_7DE8;
    r[14] = 0x0803_6E0D;
    initial.bus.writeData(u32, r[13], r[14]);
    initial.bus.writeData(u32, r[13] - 4, r[5]);
    initial.bus.writeData(u32, r[13] - 8, r[4]);
    initial.bus.iwram[0x4094] = 1;
    initial.bus.pressed_buttons = 1;
    initial.bus.waitcnt = 0x45B7;
    initial.bus.prefetch_word = 0x1C10_1C10;
    initial.bus.cartridge_prefetch = .{ .next_address = 0x0803_6E22, .halfword_cycles = 2, .progress = 2, .started = true };

    // Enter through the keypad load. The normal Thumb runner must expose the
    // profile entry even when the load can complete inside a device interval.
    {
        var before = initial;
        before.cpu.instruction_address -= 2;
        before.cpu.pipeline = .{ 0x8801, 0x4A0B };
        before.cpu.registers[1] = 0;
        var reference = before;
        try std.testing.expectEqual(@as(usize, 1), try before.stepBatch(12));
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, before.cpu);
        try std.testing.expectEqualDeep(reference.bus, before.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, before.elapsed_cycles);
        try std.testing.expectEqual(initial.cpu.instruction_address, before.cpu.instruction_address);
    }

    for ([_]u32{ 0x0803_68E9, 0x0803_69BD }, [_]usize{ 29, 31 }, [_]usize{ 143, 156 }) |callback, steps, cycles| {
        std.mem.writeInt(u32, initial.bus.iwram[0x40EC..][0..4], callback, .little);
        var cache: BatchCache(.advance_wars_2_usa) = .{};
        var warm = initial;
        try std.testing.expectEqual(steps, try warm.stepBatchCached(steps, .advance_wars_2_usa, &cache));
        // Ring the timer across several complete iterations, then let IRQ
        // synchronization force a handoff from the middle of the recorded loop.
        var timed = initial;
        timed.bus.timers.write(u32, 0x0400_0100, 0x00C0_FDFF);
        timed.bus.irq_enable = 8;
        var reference = timed;
        cache.trace.next = null;
        for ([_]usize{ 3 * steps + 2, @as(usize, std.math.maxInt(usize)), 1, 4 }) |limit| {
            const done = try timed.stepBatchCached(limit, .advance_wars_2_usa, &cache);
            for (0..done) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, timed.cpu);
            try std.testing.expectEqualDeep(reference.bus, timed.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, timed.elapsed_cycles);
        }

        // Place HBlank at every cycle in the loop. DMA observes the live stack
        // even inside PUSH or LDRH. Alternate between invalidating the callback
        // flag and an unrelated write that only disturbs the fetch stream.
        for (1..cycles + 1) |edge| {
            var batched = initial;
            const sp = batched.cpu.registers[13];
            batched.bus.dma.channels[0] = .{ .control = 0xA400, .latched_count = 1, .next_source = sp, .next_destination = 0x0200_0000 };
            const changes_flag = edge % 2 == 0;
            batched.bus.dma.channels[1] = .{ .control = 0xA400, .latched_count = 1, .next_source = 0x0200_0004, .next_destination = if (changes_flag) 0x0300_4094 else 0x0200_0008 };
            batched.advanceClock(batched.next_display_edge - edge);
            var scalar = batched;
            cache.trace.next = null;
            for ([_]usize{ 1, 5, 3 * steps, steps, 2, 5, steps, 2 * steps }) |limit| {
                const done = try batched.stepBatchCached(limit, .advance_wars_2_usa, &cache);
                try std.testing.expect(done > 0 and done <= limit);
                for (0..done) |_| try scalar.stepTimed();
                try std.testing.expectEqualDeep(scalar.cpu, batched.cpu);
                try std.testing.expectEqualDeep(scalar.bus, batched.bus);
                try std.testing.expectEqual(scalar.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqual(scalar.dma_cycles_pending, batched.dma_cycles_pending);
                // The sparse fixture covers only the busy branch, so finish after
                // DMA invalidation, before the callback enters its work branch.
                if (batched.bus.iwram[0x4094] == 0) {
                    _ = try batched.stepBatchCached(1, .advance_wars_2_usa, &cache);
                    try scalar.stepTimed();
                    try std.testing.expectEqual(null, cache.trace.next);
                    try std.testing.expectEqualDeep(scalar.bus, batched.bus);
                    break;
                }
            }
        }
    }

    // Both calls can take paths with side effects. An interrupt can also leave
    // an unrestored scratch word which the ordinary stack stores must repair.
    for (0..5) |case| {
        var declined = initial;
        switch (case) {
            0 => declined.bus.iwram[0x4094] = 0,
            1 => {
                declined.bus.pressed_buttons = 0xF;
                declined.cpu.registers[1] = 0x3F0;
            },
            2 => declined.bus.iwram[0x7DE0] ^= 1,
            3 => declined.bus.iwram[0x40EC] ^= 4,
            4 => declined.bus.cartridge_prefetch.progress += 1,
            else => unreachable,
        }
        const expected = declined;
        const cartridge = @import("../hardware/cartridge_profile.zig");
        try std.testing.expect(cartridge.advanceWarsLoop(.advance_wars_2_usa, &declined.cpu, &declined.bus) == null);
        try std.testing.expectEqualDeep(expected.cpu, declined.cpu);
        try std.testing.expectEqualDeep(expected.bus, declined.bus);
    }
}

test "Advance Wars poll periods preserve stack writes and yields around HBlank DMA" {
    for ([_]u32{ 0x0803_83cd, 0x0803_8539 }) |callback| try checkAdvanceWarsPoll(callback);
}

fn checkAdvanceWarsPoll(callback: u32) !void {
    const std = @import("std");
    const rom = try std.testing.allocator.alloc(u8, 0x7b400);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    const parts = [_]struct { offset: usize, words: []const u16 }{
        .{ .offset = 0x383cc, .words = &.{ 0xb510, 0x4c0c, 0x7820, 0x2800, 0xd111 } },
        .{ .offset = 0x383fa, .words = &.{ 0xbc10, 0xbc01, 0x4700, 0x4434, 0x0300 } },
        .{ .offset = 0x38538, .words = &.{ 0xb510, 0x4c0f, 0x7820, 0x2800, 0xd116 } },
        .{ .offset = 0x38570, .words = &.{ 0xbc10, 0xbc01, 0x4700, 0, 0x4434, 0x0300 } },
        .{ .offset = 0x387de, .words = &.{ 0x6820, 0x2800, 0xd001, 0xf042, 0xfe02, 0xf000, 0xf806, 0xe7f7 } },
        .{ .offset = 0x387f8, .words = &.{ 0xb500, 0x4806, 0x8801, 0x4a06, 0x1c10, 0x4388, 0x210f, 0x4008, 0x280f, 0xd101 } },
        .{ .offset = 0x38810, .words = &.{ 0xbc01, 0x4700, 0x0130, 0x0400, 0x03ff, 0 } },
        .{ .offset = 0x7b3ec, .words = &.{0x4700} },
    };
    for (parts) |part| {
        for (part.words, 0..) |word, index|
            std.mem.writeInt(u16, rom[part.offset + 2 * index ..][0..2], word, .little);
    }

    const profile = .advance_wars_usa;
    const steps = 29;
    const cycles = 141;
    var initial: Machine = undefined;
    initial.initCartridge(rom);
    initial.cartridge_profile = profile;
    initial.cpu.cpsr = 0x2000_003f;
    initial.cpu.instruction_address = 0x0803_87fe;
    initial.cpu.pipeline = .{ 0x4a06, 0x1c10 };
    const registers = &initial.cpu.registers;
    registers[0] = Bus.keyinput_address;
    registers[1] = 0x3fe;
    registers[2] = 0x3ff;
    registers[4] = 0x0300_4478;
    registers[13] = 0x0300_7de8;
    registers[14] = 0x0803_87ed;
    const stack = registers[13];
    initial.bus.writeData(u32, stack, registers[14]);
    initial.bus.writeData(u32, stack - 4, registers[4]);
    initial.bus.writeData(u32, registers[4], callback);
    initial.bus.iwram[0x4434] = 1;
    initial.bus.pressed_buttons = 1;
    initial.bus.waitcnt = 0x45b7;
    initial.bus.prefetch_word = 0x1c10_1c10;
    initial.bus.cartridge_prefetch = .{
        .next_address = 0x0803_8802,
        .halfword_cycles = 2,
        .progress = 2,
        .started = true,
    };

    var reference = initial;
    for (0..steps) |_| try reference.stepTimed();
    try std.testing.expectEqual(initial.cpu.instruction_address, reference.cpu.instruction_address);
    try std.testing.expectEqual(@as(u64, cycles), reference.elapsed_cycles);

    var cache: BatchCache(profile) = .{};
    var batched = initial;
    try std.testing.expectEqual(@as(usize, steps), try batched.stepBatchCached(steps, profile, &cache));
    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
    try std.testing.expectEqualDeep(reference.bus, batched.bus);
    try std.testing.expect(cache.trace.loop != null);
    for (1..cycles + 1) |edge| {
        batched = initial;
        const changes_flag = edge % 2 == 0;
        batched.bus.dma.channels[0] = .{
            .control = 0xa400,
            .latched_count = 1,
            .next_source = stack,
            .next_destination = Bus.ewram_base,
        };
        batched.bus.dma.channels[1] = .{
            .control = 0xa400,
            .latched_count = 1,
            .next_source = Bus.ewram_base + 4,
            .next_destination = if (changes_flag) 0x0300_4434 else stack - 8,
        };
        if (!changes_flag) batched.bus.writeData(u32, Bus.ewram_base + 4, 0x1234_5678);
        batched.advanceClock(batched.next_display_edge - edge);
        reference = batched;
        cache.trace.next = null;
        for ([_]usize{ 2, steps, 2 * steps, 1, steps }) |limit| {
            const retired = try batched.stepBatchCached(limit, profile, &cache);
            for (0..retired) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
            if (changes_flag and batched.bus.iwram[0x4434] == 0) break;
        }
    }
}

test "ARM spans preserve Game Pak wait states, FIFO and unbacked fetches at a page edge" {
    const std = @import("std");
    const rom = comptime blk: {
        var bytes = [_]u8{0} ** 0x20012;
        for (0..12) |i| std.mem.writeInt(u32, bytes[0x1FFE0 + i * 4 ..][0..4], 0xE280_0001, .little);
        break :blk bytes;
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
        batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        batched.cpu.instruction_address = Bus.rom_base + 0x1FFE0;
        batched.cpu.refillArmPipeline(&batched.bus);
        batched.bus.cartridge_prefetch.advance(4);
        var reference = batched;
        for ([_]usize{ 1, 3, 2, 5, 2 }) |limit| {
            const steps = try batched.stepBatch(limit);
            for (0..steps) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        }
    }
}

test "IWRAM arithmetic run preserves prefetched words, PC operands and bus timing" {
    const std = @import("std");
    var batched: Machine = undefined;
    batched.initCartridge(&.{});
    const words = [_]u32{
        0xE28F_0000, // ADD r0, pc, #0
        0xE250_1001, // SUBS r1, r0, #1
        0x0280_2001, // ADDEQ r2, r0, #1 (condition fails)
        0xE1A0_3311, // MOV r3, r1, LSL r3 (extra internal cycle)
        0xEAFF_FFFA, // B to ADD
    };
    for (words, 0..) |word, i| batched.bus.writeData(u32, Bus.iwram_base + @as(u32, @intCast(i * 4)), word);
    batched.cpu.instruction_address = Bus.iwram_base;
    batched.cpu.refillArmPipeline(&batched.bus);
    // An already prefetched opcode survives a write to its backing RAM.
    batched.bus.writeData(u32, Bus.iwram_base, 0xE3A0_002A);
    var reference = batched;
    for ([_]usize{ 1, 3, 5, 53, 1024 }) |limit| {
        const count = try batched.stepBatch(limit);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
    }
}

test "IWRAM post-indexed byte loads respect deadlines, register aliases and conditions" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const code = Bus.iwram_base;
    const data = Bus.ewram_base;
    const words = [_]u32{
        0xE4D0_1001, // LDRB r1, [r0], #1
        0x04D0_2001, // LDRBEQ r2, [r0], #1 (skipped)
        0xE4D0_2123, // LDRB r2, [r0], #0x123
        0xE4D0_0001, // LDRB r0, [r0], #1 (loaded value wins)
        0xE4DD_3001, // LDRB r3, [sp], #1 (banked SP)
    };
    for (words, 0..) |word, i| machine.bus.writeData(u32, code + @as(u32, @intCast(i * 4)), word);
    machine.bus.writeData(u8, data, 0x96);
    machine.bus.writeData(u8, data + 1, 0x42);
    machine.bus.writeData(u8, data + 0x124, 0xA5);
    machine.cpu.cpsr = 0x12;
    machine.cpu.banked.irq[0] = data;
    machine.cpu.registers[0] = data;
    machine.cpu.instruction_address = code;
    machine.cpu.refillArmPipeline(&machine.bus);
    var reference = machine;

    try std.testing.expectEqual(@as(usize, 0), machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, 4, false).steps);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(words.len, try machine.stepBatch(words.len));
    for (words) |_| try reference.stepTimed();
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u32, 0xA5), machine.cpu.readRegister(0));
    try std.testing.expectEqual(@as(u32, 0x42), machine.cpu.readRegister(2));
    try std.testing.expectEqual(data + 1, machine.cpu.readRegister(13));
}

test "IWRAM post-indexed Game Pak byte loads preserve writeback and ROM data timing" {
    const std = @import("std");
    const rom = [_]u8{ 0xa2, 0x43, 0x82, 0xbf };
    for ([_]u16{ 0, 0x43df }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        machine.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        machine.bus.writeData(u32, Bus.iwram_base, 0xe4dc_3001); // LDRB r3, [r12], #1.
        machine.cpu.instruction_address = Bus.iwram_base;
        machine.cpu.registers[12] = Bus.rom_base + 1;
        machine.cpu.refillArmPipeline(&machine.bus);
        var reference = machine;
        try reference.stepTimed();
        const exact = reference.elapsed_cycles;
        const code = machine.bus.codeMapping(.iwram);
        try std.testing.expectEqual(0, machine.cpu.runMappedArm(&machine.bus, code, 1, exact - 1, false).steps);
        try std.testing.expectEqual(1, machine.cpu.runMappedArm(&machine.bus, code, 1, exact, false).steps);
        machine.advanceClock(exact);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "sequential ARM dispatch preserves writable lookahead, PC operands and device deadlines" {
    const std = @import("std");
    for ([_]u32{ Bus.ewram_base + 0x3fff0, Bus.iwram_base + 0x7ff0, Bus.vram_base }) |start| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        machine.cpu.cpsr = 0x1f;
        const words = [_]u32{
            0xe580_7008, // STR r7, [r0, #8] overwrites the opcode fetched during this store.
            0xe151_21b2, // LDRH r2, [r1, #-0x12] uses both halves of the split offset.
            0xe284_4001, // ADD r4, r4, #1 stays queued on the first pass.
            0xe1a0_561f, // MOV r5, pc, LSL r6 reads PC one cycle later.
            0xe1a0_800f, // MOV r8, pc
            0xe283_3001, // ADD r3, r3, #1
            0xe353_0002, // CMP r3, #2
            0x1aff_fff7, // BNE to the store, refilling from the modified code.
        };
        for (words, 0..) |word, i| machine.bus.writeData(u32, start + @as(u32, @intCast(4 * i)), word);
        machine.cpu.registers[0] = start;
        machine.cpu.registers[1] = Bus.ewram_base + 0x1012;
        machine.cpu.registers[6] = 1;
        machine.cpu.registers[7] = 0xe284_4005; // ADD r4, r4, #5
        machine.bus.writeData(u16, Bus.ewram_base + 0x1000, 0xcafe);
        machine.cpu.instruction_address = start;
        machine.cpu.refillArmPipeline(&machine.bus);
        machine.advanceClock(timing.hblank_start - 25);
        var reference = machine;
        var steps: usize = 0;
        while (steps < 2 * words.len) {
            const count = try machine.stepBatch(2 * words.len - steps);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            steps += count;
        }
        try std.testing.expectEqual(@as(u32, 6), machine.cpu.registers[4]);
        try std.testing.expectEqual(@as(u32, 0xcafe), machine.cpu.registers[2]);
        try std.testing.expectEqual((start + 24) << 1, machine.cpu.registers[5]);
        try std.testing.expectEqual(start + 24, machine.cpu.registers[8]);
    }
}

test "mapped ARM conditional register jumps preserve ARM state and refill timing" {
    const std = @import("std");
    for ([_]bool{ false, true }) |taken| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const code = Bus.iwram_base;
        machine.bus.writeData(u32, code, 0xc1a0_f00a); // MOVGT pc, r10
        machine.bus.writeData(u32, code + 4, 0xe3a0_0001);
        machine.bus.writeData(u32, code + 16, 0xe3a0_0002);
        machine.cpu.registers[10] = code + 19;
        machine.cpu.writeFlags(.{ .negative = false, .zero = !taken, .carry = false, .overflow = false });
        machine.cpu.instruction_address = code;
        machine.cpu.refillArmPipeline(&machine.bus);
        var reference = machine;
        if (taken) {
            const short = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, 2, false);
            try std.testing.expectEqual(@as(usize, 0), short.steps);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
        }
        const budget: u64 = if (taken) 4 else 2;
        const run = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 2, budget, false);
        try std.testing.expectEqual(@as(usize, 2), run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        machine = reference;
        try std.testing.expectEqual(@as(usize, 2), try machine.stepBatch(2));
        try reference.stepTimed();
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    }
}

test "IWRAM interworking branches respect instruction and device boundaries" {
    const std = @import("std");
    const pc = Bus.iwram_base + 0x200;
    for ([_]u64{ 2, 4, 6, 7, 30 }) |deadline| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        bus.writeData(u32, pc, 0xe12fff10); // BX r0
        bus.writeData(u16, pc + 34, 0x4770); // BX lr
        bus.writeData(u32, pc + 64, 0xe2899001); // ADD r9,r9,#1
        bus.writeData(u32, pc + 68, 0xeafffffe);
        machine.cpu.instruction_address = pc;
        machine.cpu.refillArmPipeline(bus);
        machine.cpu.registers[0] = pc + 35;
        machine.cpu.writeGeneralRegister(Cpu.link_register, pc + 66);
        machine.advanceClock(timing.hblank_start - deadline);
        var reference = machine;
        // Enter the same pair with an instruction limit of one and with room for both refills.
        for ([_]usize{ if (deadline == 30) 1 else 2, 2, 2, 2 }) |limit| {
            const count = try machine.stepBatch(limit);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        }
        try std.testing.expectEqual(@as(u32, 1), machine.cpu.registers[9]);
    }
}

test "mixed ARM work RAM runs preserve stores to code, load timing and branch refills" {
    const std = @import("std");
    var batched: Machine = undefined;
    batched.initCartridge(&.{});
    const code = Bus.iwram_base;
    const words = [_]u32{
        0xE582_3008, // STR r3, [r2, #8] overwrites the word fetched by this instruction.
        0xE5C1_3001, // STRB r3, [r1, #1]
        0xE280_0001, // ADD r0, r0, #1 (already queued on the first pass)
        0xE491_4004, // LDR r4, [r1], #4 (unaligned)
        0xE754_5004, // LDRB r5, [r4, -r4] (BIOS fallback)
        0xE251_1004, // SUBS r1, r1, #4
        0x05C1_3000, // STRBEQ r3, [r1] (condition fails)
        0x1BFF_FFF7, // BLNE to the first store
    };
    for (words, 0..) |word, i| {
        batched.bus.writeData(u32, code + @as(u32, @intCast(i * 4)), word);
    }
    batched.cpu.instruction_address = code;
    batched.cpu.refillArmPipeline(&batched.bus);
    batched.cpu.registers[1] = Bus.ewram_base + 1;
    batched.cpu.registers[2] = code;
    batched.cpu.registers[3] = 0xE280_0002; // ADD r0, r0, #2
    var reference = batched;
    for ([_]usize{ 3, 1, 8, 4, 17, 45, 900, 900, 900 }) |limit| {
        const count = try batched.stepBatch(limit);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
}

test "batched ARM halfword and signed transfers match timed steps in both work RAM regions" {
    const std = @import("std");
    const words = [_]u32{
        0xE1E1_00B1, // STRH r0, [r1, #1]! (odd store aligns down)
        0xE1D1_20B0, // LDRH r2, [r1]
        0xE1D1_30F0, // LDRSH r3, [r1]
        0xE111_40D5, // LDRSB r4, [r1, -r5]
        0xE151_60F1, // LDRSH r6, [r1, #-1]
        0xE1C7_01B2, // STRH r0, [r7, #0x12] (split immediate)
        0xE0C7_71B2, // STRH r7, [r7], #0x12 (store the old base)
        0xE0D1_10B2, // LDRH r1, [r1], #2 (loaded value wins over writeback)
    };
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base }) |region| {
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        for (words, 0..) |word, i| {
            batched.bus.writeData(u32, Bus.iwram_base + @as(u32, @intCast(i * 4)), word);
        }
        batched.cpu.instruction_address = Bus.iwram_base;
        batched.cpu.refillArmPipeline(&batched.bus);
        batched.cpu.registers[0] = 0x1234_80AB;
        batched.cpu.registers[1] = region + 0x100;
        batched.cpu.registers[5] = 1;
        batched.cpu.registers[7] = region + 0x200;
        var reference = batched;

        // One cycle is enough to fetch, but the store must wait for its data access.
        const short = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), words.len, 1, false);
        try std.testing.expectEqual(@as(usize, 0), short.steps);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);

        // Finish exactly on the cycle budget with all instructions in the runner.
        const data_cycles = timing.ramAccessCycles(u16, @truncate(region >> 24));
        const budget = words.len * (1 + @as(u64, data_cycles)) + 5;
        const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), words.len, budget, false);
        try std.testing.expectEqual(words.len, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        batched = reference;

        try std.testing.expectEqual(words.len, try batched.stepBatch(words.len));
        for (words) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expectEqual(region + 0x212, batched.cpu.registers[7]);
        try std.testing.expectEqual(@as(u32, 0xAB00_0080), batched.cpu.registers[1]);
        try std.testing.expectEqual(@as(u32, 0xAB00_0080), batched.cpu.registers[2]);
        try std.testing.expectEqual(@as(u32, 0xFFFF_FF80), batched.cpu.registers[3]);
        try std.testing.expectEqual(@as(u32, 0xFFFF_FFAB), batched.cpu.registers[4]);
        try std.testing.expectEqual(@as(u32, 0xFFFF_80AB), batched.cpu.registers[6]);
    }
}

test "IWRAM positive-offset word loads preserve PC reads, rotation and the device deadline" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const code = Bus.iwram_base;
    machine.bus.writeData(u32, code, 0xE59F_8004); // LDR r8, [pc, #4]
    machine.bus.writeData(u32, code + 4, 0xE598_8001); // LDR r8, [r8, #1]
    machine.bus.writeData(u32, code + 12, Bus.ewram_base);
    machine.bus.writeData(u32, Bus.ewram_base, 0x0102_0304);
    machine.cpu.cpsr = 0x11; // FIQ banks r8.
    machine.cpu.instruction_address = code;
    machine.cpu.refillArmPipeline(&machine.bus);
    var reference = machine;
    try std.testing.expectEqual(@as(usize, 1), try machine.stepBatch(1));
    try reference.stepTimed();
    const deadline = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, 7, false);
    try std.testing.expectEqual(@as(usize, 0), deadline.steps);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqual(@as(usize, 1), try machine.stepBatch(1));
    try reference.stepTimed();
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(@as(u32, 0x0401_0203), machine.cpu.readRegister(8));
}

test "IWRAM indexed byte transfers use the active registers and respect the RAM deadline" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const code = Bus.iwram_base;
    const data = Bus.ewram_base;
    const words = [_]u32{
        0xE7DD_2001, // LDRB r2, [sp, r1]
        0xE7CD_2003, // STRB r2, [sp, r3]
        0xE7D4_500F, // LDRB r5, [r4, pc]
        0xE7DD_6041, // LDRB r6, [sp, r1, ASR #32]
        0xE7FD_7003, // LDRB r7, [sp, r3]!
    };
    for (words, 0..) |word, i| machine.bus.writeData(u32, code + @as(u32, @intCast(i * 4)), word);
    machine.bus.writeData(u8, data, 0xA5);
    machine.bus.writeData(u8, data + 1, 0x42);
    machine.bus.writeData(u8, code + 0x100, 0x96);
    machine.cpu.cpsr = 0x12; // IRQ mode has its own SP.
    machine.cpu.banked.irq[0] = data;
    machine.cpu.registers[1] = 1;
    machine.cpu.registers[3] = 3;
    machine.cpu.registers[4] = 0xF0; // The third instruction reads PC as code + 16.
    machine.cpu.instruction_address = code;
    machine.cpu.refillArmPipeline(&machine.bus);
    var reference = machine;

    // Fetch, EWRAM byte read and load completion need five cycles.
    try std.testing.expectEqual(@as(usize, 0), machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, 4, false).steps);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(words.len, try machine.stepBatch(words.len));
    for (words) |_| try reference.stepTimed();
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(@as(u32, 0x96), machine.cpu.readRegister(5));
    try std.testing.expectEqual(@as(u32, 0xA5), machine.cpu.readRegister(6));
    try std.testing.expectEqual(@as(u32, 0x42), machine.cpu.readRegister(7));
}

test "Work RAM ARM Game Pak byte reads preserve writeback, timing and the last data access" {
    try checkArmGamePakReads(.iwram);
    try checkArmGamePakReads(.ewram);
}

fn checkArmGamePakReads(comptime region: Bus.CodeRegion) !void {
    const base = if (region == .iwram) Bus.iwram_base else Bus.ewram_base;
    const std = @import("std");
    const rom = [_]u8{ 0, 0x80, 0x7F, 0xFE };
    const words = [_]u32{
        0xE7D5_9646, // LDRB r9, [r5, r6, ASR #12] with a negative offset.
        0xE555_A001, // LDRB r10, [r5, #-1]
        0xE5D5_B001, // LDRB r11, [r5, #1]
        0x0555_C001, // LDRBEQ r12, [r5, #-1] (condition fails)
        0xE1F3_80D1, // LDRSB r8, [r3, #1]!
        0xE193_90D4, // LDRSB r9, [r3, r4]
        0xE0D3_30D1, // LDRSB r3, [r3], #1 (loaded value wins)
        0xE1A0_0000, // MOV r0, r0 ends the last Game Pak data sequence.
    };
    for ([_]u16{ 0, 0x45B7 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        machine.bus.waitcnt = waitcnt;
        machine.cpu.cpsr = 0x11; // FIQ banks the high registers used by these reads.
        machine.cpu.registers[3] = Bus.rom_base;
        machine.cpu.registers[4] = 1;
        machine.cpu.registers[6] = 0xFFFF_F000;
        machine.cpu.registers[5] = Bus.rom_base + 2;
        for (words, 0..) |word, i| machine.bus.writeData(u32, base + @as(u32, @intCast(i * 4)), word);
        machine.cpu.instruction_address = base;
        machine.cpu.refillArmPipeline(&machine.bus);
        const cost = @TypeOf(machine.bus.codeMapping(region)).fetchCycles(u32) + 1 + timing.gamePakAccessCycles(u8, .nonsequential, waitcnt, 0);
        var reference = machine;
        const short = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(region), 1, cost - 1, false);
        try std.testing.expectEqual(@as(usize, 0), short.steps);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        for (1..words.len + 1) |count| {
            try reference.stepTimed();
            var batched = machine;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(region), count, reference.elapsed_cycles, false);
            try std.testing.expectEqual(count, run.steps);
            try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
            batched = machine;
            try std.testing.expectEqual(count, try batched.stepBatch(count));
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
        }
        for (1..cost + 2) |edge| {
            var batched = machine;
            batched.advanceClock(batched.next_display_edge - edge);
            reference = batched;
            const count = try batched.stepBatch(words.len);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
        }
    }
}

test "ROM ARM block transfers preserve fetch timing and VRAM effects within a transfer span" {
    const std = @import("std");
    const words = [_]u32{
        0xe591_4000, // LDR r4,[r1].
        0xe8b1_000c, // LDMIA r1!,{r2,r3}.
        0xe8a0_000c, // STMIA r0!,{r2,r3}.
        0xe280_0e1e, // ADD r0,r0,#480.
        0xe8b1_000c, // LDMIA r1!,{r2,r3}.
        0x18a0_000c, // STMNEIA r0!,{r2,r3}.
        0,
        0,
    };
    for ([_]u16{ 0, 0x4314, 0x0200 }) |waitcnt| {
        for ([_]u32{ Bus.ewram_base + 0x100, 0x0600_0000 }) |destination| {
            var machine: Machine = undefined;
            machine.initCartridge(std.mem.asBytes(&words));
            const bus = &machine.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            if (waitcnt == 0x0200) {
                machine.cpu.instruction_address = 0x0c00_0000;
                machine.cpu.refillArmPipeline(bus);
            }
            for (0..4) |index| {
                const offset: u32 = @intCast(4 * index);
                bus.writeData(u32, Bus.ewram_base + offset, 0x1234_5678 + offset);
            }
            machine.cpu.registers[0] = destination;
            machine.cpu.registers[1] = Bus.ewram_base;
            var reference = machine;
            const limit = 6;
            for (0..limit) |_| try reference.stepTimed();
            const budget = bus.timers.cyclesUntilOverflow();
            const span = @import("arm.zig").runRomTransfers(&machine.cpu, bus, limit, budget);
            try std.testing.expectEqual(limit, span.steps);
            try std.testing.expectEqual(reference.elapsed_cycles, span.cycles);
            bus.advanceWithinDisplayInterval(span.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}

test "ROM ARM RAM polls preserve a spilled word on both branch outcomes" {
    const std = @import("std");
    const words = [_]u32{
        0xe590_5000, // LDR r5, [r0].
        0xe50b_5024, // STR r5, [r11, #-36].
        0xe51b_2024, // LDR r2, [r11, #-36].
        0xe152_0001, // CMP r2, r1.
        0x0aff_fffa, // BEQ to the first load.
        0,
        0,
        0,
    };
    for ([_]u16{ 0, 0x4314 }) |waitcnt| {
        for ([_]bool{ false, true }) |equal| {
            var machine: Machine = undefined;
            machine.initCartridge(std.mem.asBytes(&words));
            const bus = &machine.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            const value = 0x9786_4567;
            const src = Bus.iwram_base + 0x100;
            const scratch = Bus.ewram_base + 0x300;
            bus.writeData(u32, src, value);
            bus.writeData(u32, scratch, 0xdead_beef);
            machine.cpu.registers[0] = src;
            machine.cpu.registers[1] = if (equal) value else value + 1;
            machine.cpu.registers[11] = scratch + 36;
            machine.cpu.refillArmPipeline(bus);

            var reference = machine;
            const limit: usize = if (equal) 40 else 5;
            for (0..limit) |_| try reference.stepTimed();
            const budget = if (equal) reference.elapsed_cycles else 400;
            const span = @import("arm.zig").runRomTransfers(&machine.cpu, bus, limit, budget);
            try std.testing.expectEqual(limit, span.steps);
            try std.testing.expectEqual(reference.elapsed_cycles, span.cycles);
            bus.advanceWithinDisplayInterval(span.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}

test "ROM ARM transfer spans preserve cartridge byte and VRAM pixel timing" {
    const std = @import("std");
    const words = [_]u32{
        0xe5d2_1001, // LDRB r1, [r2, #1].
        0xe351_0000, // CMP r1, #0.
        0x1550_3001, // LDRBNE r3, [r0, #-1].
        0x1183_3401, // ORRNE r3, r3, r1, LSL #8.
        0x1140_30b1, // STRHNE r3, [r0, #-1].
        0xe1d0_40f1, // LDRSH r4, [r0, #1].
        0,
        0,
        0x0088_eb27,
    };
    for ([_]u16{ 0, 0x4314 }) |waitcnt| {
        for ([_]u32{ 1, 3 }) |texel| {
            var machine: Machine = undefined;
            machine.initCartridge(std.mem.asBytes(&words));
            const bus = &machine.bus;
            bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            bus.writeData(u16, Bus.dispcnt_address, 4);
            bus.writeData(u16, Bus.vram_base + 0xfffe, 0xc781);
            machine.cpu.registers[0] = Bus.vram_base + 0xffff;
            machine.cpu.registers[2] = Bus.rom_base + 0x1f + texel;
            machine.cpu.refillArmPipeline(bus);

            var reference = machine;
            const limit = 6;
            for (0..limit) |_| try reference.stepTimed();
            const span = @import("arm.zig").runRomTransfers(&machine.cpu, bus, limit, 400);
            try std.testing.expectEqual(limit, span.steps);
            try std.testing.expectEqual(reference.elapsed_cycles, span.cycles);
            bus.advanceWithinDisplayInterval(span.cycles);
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
        }
    }
}

test "IWRAM ARM block transfers copy consecutive registers across the VRAM bank boundary" {
    const std = @import("std");
    const entry = Bus.iwram_base + 0x200;
    for ([_]u32{ 0x1f, 0x11 }) |mode| {
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        initial.cpu.cpsr = mode;
        initial.cpu.registers[0] = Bus.ewram_base + 1;
        initial.cpu.registers[1] = Bus.vram_base + 0xfff2;
        initial.bus.writeData(u32, entry, 0xe8b0_07f8); // LDMIA r0!, {r3-r10}
        initial.bus.writeData(u32, entry + 4, 0xe8a1_07f8); // STMIA r1!, {r3-r10}
        for (0..32) |i| initial.bus.ewram[i] = @intCast(i);
        initial.cpu.instruction_address = entry;
        initial.cpu.refillArmPipeline(&initial.bus);
        var reference = initial;
        for (1..3) |steps| {
            try reference.stepTimed();
            for (0..2) |short| {
                var machine = initial;
                const run = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 2, reference.elapsed_cycles - short, false);
                try std.testing.expectEqual(steps - short, run.steps);
                if (short != 0) continue;
                machine.bus.advanceWithinDisplayInterval(run.cycles);
                try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
            }
        }
    }
}

test "IWRAM ARM block transfers respect device budgets, physical RAM boundaries and VRAM holes" {
    const std = @import("std");
    const words = [_]u32{
        0xE8A1_0105, // STMIA r1!, {r0,r2,r8}
        0xE931_0218, // LDMDB r1!, {r3,r4,r9}
        0xE581_2000, // STR r2, [r1]
        0xE1D1_A0F1, // LDRSH r10, [r1, #1]
    };
    const cases = [_]struct { address: u32, contiguous: bool = true }{
        .{ .address = Bus.iwram_base + 0x101 },
        .{ .address = Bus.ewram_base + 0x101 },
        .{ .address = Bus.vram_base + 0x101 },
        .{ .address = Bus.iwram_base + 0x7FFC, .contiguous = false },
        .{ .address = Bus.vram_base + 0x17FFC, .contiguous = false },
        .{ .address = Bus.vram_base + 0x18000, .contiguous = false },
        .{ .address = Bus.vram_base + 0x1C000 },
    };
    for (cases) |case| {
        const address = case.address;
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        batched.bus.dispcnt = 4;
        batched.cpu.registers[0] = 0x1234_5678;
        batched.cpu.registers[2] = 0xFF80_8000;
        batched.cpu.registers[8] = 0xAABB_CCDD;
        batched.cpu.registers[1] = address;
        // Keep code clear of the physical mirror that the wrapping STM writes.
        const code = Bus.iwram_base + 0x1000;
        for (words, 0..) |word, i| batched.bus.writeData(u32, code + @as(u32, @intCast(i * 4)), word);
        batched.cpu.instruction_address = code;
        batched.cpu.refillArmPipeline(&batched.bus);
        var reference = batched;
        const data_cycles = 3 * @as(u64, timing.ramAccessCycles(u32, @truncate(address >> 24)));
        const short = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), 1, data_cycles, false);
        try std.testing.expectEqual(@as(usize, 0), short.steps);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        const complete = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), 1, data_cycles + 1, false);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.contiguous)), complete.steps);
        batched = reference;
        try std.testing.expectEqual(words.len, try batched.stepBatch(words.len));
        for (words) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
}

test "IWRAM loads into PC commit the read and ARM refill together before the deadline" {
    const std = @import("std");
    const code = Bus.iwram_base;
    const cases = [_]struct {
        word: u32 = 0xE79C_F101, // LDR pc, [r12, r1, LSL #2]
        address: u32 = code + 0x104,
        target: u32 = code + 0x7FFF, // Align PC and refill across the physical IWRAM mirror.
        budget: u64 = 5,
        handled: bool = false,
        mapped_refill: bool = true,
    }{
        .{ .handled = true },
        .{ .word = 0xE59F_F0FC, .handled = true }, // LDR pc, [pc, #252]
        .{ .word = 0x079C_F101 }, // Failed EQ.
        .{ .budget = 4 },
        .{ .address = code + 0x105 },
        .{ .address = Bus.ewram_base + 4 },
        .{ .target = Bus.ewram_base },
        .{ .target = 0x03FF_FFFC, .mapped_refill = false }, // Second fetch would be in I/O.
        .{ .word = 0xE49C_F004 }, // Post-indexed load must write back.
        .{ .word = 0xE79C_F0A1 }, // LDR pc, [r12, r1, LSR #1]
        .{ .word = 0xE78C_F101 }, // STR pc, [r12, r1, LSL #2]
    };
    for (cases) |case| {
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        batched.cpu.cpsr = 0x1F;
        batched.cpu.registers[1] = 1;
        batched.cpu.registers[12] = case.address - 4;
        batched.bus.writeData(u32, case.address - 4, case.target); // Post-indexed base.
        // The scalar LDR rotates an unaligned read right before loading PC.
        const table_word = std.math.rotl(u32, case.target, (case.address & 3) * 8);
        batched.bus.writeData(u32, case.address, table_word);
        batched.bus.writeData(u32, code, case.word);
        batched.cpu.instruction_address = code;
        batched.cpu.refillArmPipeline(&batched.bus);
        if (case.budget == 4) batched.advanceClock(batched.next_display_edge - 5);
        var reference = batched;

        const loaded = batched.cpu.tryIwramLoadPc(&batched.bus, case.budget);
        try std.testing.expectEqual(case.handled, loaded);
        if (!loaded) {
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
        }
        if (!case.mapped_refill) continue;
        batched = reference;
        try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
    }
}

test "IWRAM jumps reload a modified table and honor the remaining cycle budget" {
    const std = @import("std");
    const code = Bus.iwram_base;
    const table = code + 0x100;
    const first = code + 0x200;
    const second = code + 0x300;
    var initial: Machine = undefined;
    initial.initCartridge(&.{});
    initial.bus.writeData(u32, code, 0xE3A0_0001); // MOV r0, #1
    initial.bus.writeData(u32, code + 4, 0xE79C_F100); // LDR pc, [r12, r0, LSL #2]
    initial.bus.writeData(u32, first, 0xE58C_4004); // STR r4, [r12, #4]
    initial.bus.writeData(u32, first + 4, 0x179C_F100); // LDRNE pc, [r12, r0, LSL #2]
    initial.bus.writeData(u32, second, 0xE280_0002); // ADD r0, r0, #2
    initial.bus.writeData(u32, table + 4, first);
    initial.cpu.cpsr = 0x11; // FIQ uses a banked r12.
    initial.cpu.banked.fiq[4] = table;
    initial.cpu.registers[4] = second;
    initial.cpu.instruction_address = code;
    initial.cpu.refillArmPipeline(&initial.bus);

    var uninterrupted = initial;
    const run = uninterrupted.cpu.runMappedArm(&uninterrupted.bus, uninterrupted.bus.codeMapping(.iwram), 5, 14, true);
    try std.testing.expectEqual(@as(usize, 5), run.steps);
    try std.testing.expectEqual(@as(u64, 14), run.cycles);
    try std.testing.expectEqual(second + 4, uninterrupted.cpu.instruction_address);

    // Sweep the display edge across both refills and the intervening table write.
    for (1..17) |cycles_to_edge| {
        var batched = initial;
        batched.advanceClock(batched.next_display_edge - cycles_to_edge);
        var reference = batched;
        var remaining: usize = 5;
        while (remaining != 0) {
            const count = try batched.stepBatch(remaining);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            remaining -= count;
        }
        try std.testing.expectEqual(second + 4, batched.cpu.instruction_address);
        try std.testing.expectEqual(@as(u32, 3), batched.cpu.registers[0]);
    }
}

test "IWRAM dispatch branches preserve flags, signed displacements, and refills" {
    const std = @import("std");
    const entry = Bus.iwram_base + 0x200;
    const words = [_]u32{
        0xe319_0080, 0xe3a0_0002, 0x124c_f004, 0xe5da_1001,
        0xe1a0_1c01, 0xe080_1c41, 0xe08a_a001, 0xe1a0_f00c,
    };
    for ([_]u32{ 0x024c_f004, 0x124c_f004 }) |branch| {
        for ([_]u32{ 0, 0x80 }) |mask| {
            var initial: Machine = undefined;
            initial.initCartridge(&.{ 0, 0xfb, 0, 0 });
            initial.cpu.cpsr = 0xf000_0011;
            initial.cpu.writeGeneralRegister(9, mask);
            initial.cpu.writeGeneralRegister(10, Bus.rom_base);
            initial.cpu.writeGeneralRegister(12, entry + 0x100);
            for (words, 0..) |word, i| initial.bus.writeData(u32, entry + @as(u32, @intCast(i * 4)), word);
            initial.bus.writeData(u32, entry + 8, branch);
            initial.cpu.instruction_address = entry;
            initial.cpu.refillArmPipeline(&initial.bus);
            const skip = (mask == 0) == (branch == 0x024c_f004);
            const steps: usize = if (skip) 3 else 8;
            const cycles: u64 = if (skip) 5 else 16;
            for (0..cycles + 1) |budget| {
                var machine = initial;
                const run = @import("arm.zig").runIwramOpcodeHandlers(&machine.cpu, &machine.bus, machine.bus.codeMapping(.iwram), steps, budget);
                try std.testing.expect(run.cycles <= budget);
                if (budget == cycles) try std.testing.expectEqual(steps, run.steps);
                var reference = initial;
                for (0..run.steps) |_| try reference.step();
                try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
                try std.testing.expectEqualDeep(reference.bus, machine.bus);
            }
        }
    }
}

test "IWRAM dispatch spans match the timed ARM reads and refills" {
    const std = @import("std");
    const entry = Bus.iwram_base + 0x100;
    const target = entry + 0x100;
    const halfword_table = Bus.iwram_base + 0x500;
    const rom = [_]u8{ 0, 0x22, 0x34, 0x12, 0, 0, 0, 0 };
    const scenarios = [_]struct {
        words: [4]u32,
        steps: usize = 4,
        flags: u32 = 0xf000_001f,
        r10: u32 = Bus.rom_base,
        data_cycles: u64,
    }{
        // Opcode table with a Game Pak, EWRAM or IWRAM opcode byte.
        .{ .words = .{ 0xe5da_0000, 0xe1a0_0080, 0xe19b_30b0, 0xe383_f403 }, .data_cycles = 1 + 5 },
        .{ .words = .{ 0xe5da_0000, 0xe1a0_0080, 0xe19b_30b0, 0xe383_f403 }, .flags = 0xf000_0011, .r10 = Bus.ewram_base, .data_cycles = 1 + 3 },
        .{ .words = .{ 0xe5da_0000, 0xe1a0_0080, 0xe19b_30b0, 0xe383_f403 }, .r10 = Bus.iwram_base, .data_cycles = 1 + 1 },
        // Word table with carry set by the ANDS or cleared by the ORRS.
        .{ .words = .{ 0xe1a0_28a0, 0xe21f_34ff, 0xe383_3c71, 0xe793_f102 }, .data_cycles = 1 },
        .{ .words = .{ 0xe1a0_28a1, 0xe20f_34ff, 0xe393_3c73, 0xe793_f102 }, .data_cycles = 1 },
        .{ .words = .{ 0xe5da_0001, 0xe5da_3002, 0xe180_0403, 0xe1a0_0000 }, .steps = 3, .r10 = Bus.rom_base + 1, .data_cycles = 10 },
    };
    for (scenarios) |case| {
        var initial: Machine = undefined;
        initial.initCartridge(&rom);
        initial.cpu.cpsr = case.flags;
        initial.cpu.registers[0..2].* = .{ 1 << 17, 1 << 17 };
        initial.cpu.writeGeneralRegister(10, case.r10);
        initial.cpu.writeGeneralRegister(11, halfword_table);
        initial.bus.writeData(u8, Bus.ewram_base, 0);
        initial.bus.writeData(u8, Bus.iwram_base, 0);
        initial.bus.writeData(u16, halfword_table, @truncate(target | 3));
        initial.bus.writeData(u32, Bus.iwram_base + 0x7104, target | 3);
        initial.bus.writeData(u32, Bus.iwram_base + 0x7304, target | 3);
        for (case.words, 0..) |word, index|
            initial.bus.writeData(u32, entry + @as(u32, @intCast(index * 4)), word);
        initial.bus.writeData(u32, target, 0xe3a0_7007); // MOV r7,#7.
        initial.bus.writeData(u32, target + 4, 0xe3a0_7008); // MOV r7,#8.
        initial.cpu.instruction_address = entry;
        initial.cpu.refillArmPipeline(&initial.bus);

        const word_table = case.words[3] == 0xe793_f102;
        const refills: u64 = if (case.steps == 4) 2 else 0;
        const completions: u64 = if (word_table) 1 else 2;
        const exact = case.steps + refills + case.data_cycles + completions;
        for (0..exact + 1) |budget| {
            var batched = initial;
            var scalar = initial;
            const code = batched.bus.codeMapping(.iwram);
            const run = @import("arm.zig").runIwramOpcodeHandlers(
                &batched.cpu,
                &batched.bus,
                code,
                case.steps,
                budget,
            );
            try std.testing.expect(run.cycles <= budget);
            if (budget == exact) try std.testing.expectEqual(case.steps, run.steps);
            for (0..run.steps) |_| try scalar.step();
            try std.testing.expectEqualDeep(scalar.cpu, batched.cpu);
            try std.testing.expectEqualDeep(scalar.bus, batched.bus);
        }
    }
}

test "mapped ARM round trip across VRAM honors both refill deadlines and live writes" {
    const std = @import("std");
    const entry = Bus.iwram_base;
    const stub = Bus.vram_base + 0xb000;
    const table = entry + 0x100;
    var initial: Machine = undefined;
    initial.initCartridge(&.{});
    initial.cpu.cpsr = 0x11; // r12 and lr use the FIQ bank.
    initial.cpu.banked.fiq[4] = table;
    initial.cpu.registers[1] = 1;
    initial.cpu.registers[2] = entry + 0x200;
    initial.cpu.registers[3] = stub + 12;
    initial.bus.writeData(u32, entry, 0xe79c_f101); // LDR pc, [r12, r1, LSL #2]
    initial.bus.writeData(u32, table + 4, stub);
    initial.bus.writeData(u32, stub, 0xe583_2000); // STR r2, [r3] changes the return literal.
    initial.bus.writeData(u32, stub + 4, 0xe59f_f000); // LDR pc, [pc]
    initial.bus.writeData(u32, stub + 12, entry);
    initial.cpu.instruction_address = entry;
    initial.cpu.refillArmPipeline(&initial.bus);

    for (1..25) |cycles_to_edge| {
        var batched = initial;
        batched.advanceClock(batched.next_display_edge - cycles_to_edge);
        var reference = batched;
        var cache = BatchCache(.standard){ .ran_vram_arm = true };
        var retired: usize = 0;
        while (retired < 3) {
            const count = try batched.stepBatchCached(3 - retired, .standard, &cache);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            retired += count;
        }
        try std.testing.expectEqual(entry + 0x200, batched.cpu.instruction_address);
    }
}

test "IWRAM block store replaces code after its prefetched words retire" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const words = [_]u32{
        0xE8A1_000C, // STMIA r1!, {r2,r3} replaces both following instructions
        0xE3A0_0001, // MOV r0, #1
        0xE280_0001, // ADD r0, r0, #1
        0xEAFF_FFFC, // B to the replaced MOV
    };
    for (words, 0..) |word, i| machine.bus.writeData(u32, Bus.iwram_base + @as(u32, @intCast(i * 4)), word);
    machine.cpu.instruction_address = Bus.iwram_base;
    machine.cpu.refillArmPipeline(&machine.bus);
    machine.cpu.registers[1] = Bus.iwram_base + 4;
    machine.cpu.registers[2] = 0xE3A0_0007; // MOV r0, #7
    machine.cpu.registers[3] = 0xE280_0004; // ADD r0, r0, #4
    try std.testing.expectEqual(@as(usize, 3), try machine.stepBatch(3));
    try std.testing.expectEqual(@as(u32, 2), machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(usize, 3), try machine.stepBatch(3));
    try std.testing.expectEqual(@as(u32, 11), machine.cpu.registers[0]);
}

test "batched timer reads and IRQ propagation agree with individual timed steps" {
    const std = @import("std");
    const rom = [_]u8{
        0x01, 0x20, 0x82, 0xE2, // ADD r2, r2, #1
        0x01, 0x20, 0x82, 0xE2, // ADD r2, r2, #1
        0xB0, 0x00, 0xD1, 0xE1, // LDRH r0, [r1] (timer counter)
        0xFB, 0xFF, 0xFF, 0xEA, // B to first ADD
    };
    var batched: Machine = undefined;
    batched.initCartridge(&rom);
    batched.cpu.registers[1] = 0x0400_0100;
    batched.bus.writeData(u32, 0x0400_0100, 0x00C0_FF83);
    var reference = batched;
    var longest: usize = 0;
    while (batched.elapsed_cycles < timing.cycles_per_line * 2) {
        const count = try batched.stepBatch(16);
        longest = @max(longest, count);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expectEqual(reference.bus.display_phase, batched.bus.display_phase);
        try std.testing.expectEqualDeep(reference.bus.timers, batched.bus.timers);
        try std.testing.expectEqual(reference.bus.irq_flags, batched.bus.irq_flags);
        try std.testing.expectEqual(reference.bus.peripheral_irq_pending, batched.bus.peripheral_irq_pending);
        try std.testing.expectEqual(reference.bus.peripheral_irq_new, batched.bus.peripheral_irq_new);
        try std.testing.expectEqual(reference.bus.peripheral_irq_sync, batched.bus.peripheral_irq_sync);
    }
    try std.testing.expect(longest > 1);
}

test "a BIOS SWI can read its literal and leaves a protected fetch word after return" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x20, 0x91, 0xE5, // LDR r2, [r1], before the first SWI.
        0x01, 0x00, 0x00, 0xEF, // SWI
        0x00, 0x30, 0x91, 0xE5, // LDR r3, [r1], after the SWI returns.
        0x00, 0x00, 0x00, 0x00,
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0..4], 0x1122_3344, .little);
        std.mem.writeInt(u32, bytes[8..12], 0xE59F_0010, .little); // LDR r0, [pc, #16]
        std.mem.writeInt(u32, bytes[12..16], 0xE1B0_F00E, .little); // MOVS pc, lr
        std.mem.writeInt(u32, bytes[20..24], 0xE1A0_0000, .little); // Return instruction's lookahead.
        std.mem.writeInt(u32, bytes[32..36], 0x1234_5678, .little);
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(&rom, &bios);
    // A single interval crosses SWI entry and return with instruction-specific BIOS visibility.
    var batched = machine;
    try std.testing.expectEqual(@as(usize, 5), try batched.stepBatch(5));
    try std.testing.expectEqual(@as(u32, 0xe129_f000), batched.cpu.readRegister(2));
    try std.testing.expectEqual(@as(u32, 0xe1a0_0000), batched.cpu.readRegister(3));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), batched.cpu.readRegister(0));

    try std.testing.expectEqual(@as(u32, 0x0300_7F00), machine.cpu.readRegister(13));
    try machine.step();
    try std.testing.expectEqual(@as(u32, 0xe129_f000), machine.cpu.readRegister(2));
    try machine.step();
    try std.testing.expectEqual(@as(u32, 8), machine.cpu.instruction_address);
    try std.testing.expectEqual(@as(u32, 0x0300_7FE0), machine.cpu.readRegister(13));
    try machine.step();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), machine.cpu.readRegister(0));
    try std.testing.expectEqual(@as(u32, 0), machine.bus.readData(u32, 0));
    try machine.step();
    try std.testing.expectEqual(Bus.rom_base + 8, machine.cpu.instruction_address);
    try machine.step();
    try std.testing.expectEqual(@as(u32, 0xE1A0_0000), machine.cpu.readRegister(3));
}

test "masked ARM batches preserve BIOS read protection and sample IRQ on unmask" {
    const std = @import("std");
    for ([_]u32{ 0x100, Bus.iwram_base, Bus.rom_base }) |entry| {
        for ([_]bool{ false, true }) |acknowledge| {
            const words = [_]u32{
                0xE595_6000, // LDR r6, [r5] reads BIOS data or its protected latch.
                if (acknowledge) 0xE1C0_10B2 else 0xE1A0_0000,
                0xE121_F003, // MSR CPSR_c, r3
                0xE284_4001, // ADD r4, r4, #1
                0xE1A0_0000,
                0xE1A0_0000,
            };
            var rom: [words.len * 4]u8 = undefined;
            for (words, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
            var bios: [Bus.bios_size_bytes]u8 = @splat(0);
            @memcpy(bios[0x100..][0..rom.len], &rom);
            std.mem.writeInt(u32, bios[0..4], 0x12345678, .little);
            var batched: Machine = undefined;
            batched.initCartridgeWithBios(&rom, &bios);
            @memcpy(batched.bus.iwram[0..rom.len], &rom);
            batched.cpu.instruction_address = entry;
            batched.cpu.refillArmPipeline(&batched.bus);
            batched.cpu.cpsr = 0x92;
            batched.cpu.registers[0] = Bus.ie_address;
            batched.cpu.registers[1] = 2;
            batched.cpu.registers[3] = 0x1F; // System mode, IRQs enabled.
            batched.bus.writeData(u16, Bus.ie_address, 2);
            batched.bus.writeData(u16, Bus.ime_address, 1);
            batched.bus.requestInterrupt(2);

            var reference = batched;
            var remaining: usize = 3;
            while (remaining != 0) {
                const count = try batched.stepBatch(remaining);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                remaining -= count;
            }
            try std.testing.expectEqual(@as(u32, if (entry == 0x100) 0x12345678 else 0xe129_f000), batched.cpu.registers[6]);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
            try reference.stepTimed();
            // An already asserted IRQ can outlive the acknowledgement through
            // a single-clock BIOS/IWRAM unmask. A ROM fetch gives it time to fall.
            try std.testing.expectEqual(@as(u32, @intFromBool(acknowledge and entry == Bus.rom_base)), batched.cpu.registers[4]);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        }
    }
}

test "masked work RAM execution observes HBlank DMA and takes a pending IRQ on exception return" {
    const std = @import("std");
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    const words = [_]u32{
        0xe1d0_20f0, // LDRSH r2,[r0]
        0xe282_2003, // ADD r2,r2,#3
        0xe0c0_20b2, // STRH r2,[r0],#2
        0xe253_3001, // SUBS r3,r3,#1
        0x1aff_fffa, // BNE to LDRSH
        0xe25e_f004, // SUBS pc,lr,#4 restores the unmasked CPSR.
    };
    const data = Bus.iwram_base + 0x1000;
    for ([_]Bus.CodeRegion{ .iwram, .ewram }) |region| {
        for ([_]u32{ 2, 7, 31 }) |until_hblank| {
            var batched: Machine = undefined;
            batched.initCartridgeWithBios(&.{}, &bios);
            const code: []u8 = if (region == .iwram) &batched.bus.iwram else &batched.bus.ewram;
            const start = @as(u32, @intFromEnum(region)) << 24;
            for (words, 0..) |word, i| std.mem.writeInt(u32, code[4 * i ..][0..4], word, .little);
            std.mem.writeInt(u32, code[0x100..][0..4], 0xe284_4001, .little); // ADD r4,r4,#1
            batched.cpu.instruction_address = start;
            batched.cpu.refillArmPipeline(&batched.bus);
            batched.cpu.cpsr = 0x92;
            batched.cpu.spsr[3] = 0x1f;
            batched.cpu.banked.irq[1] = start + 0x104;
            batched.cpu.registers[0] = data;
            batched.cpu.registers[3] = 32;
            batched.bus.writeData(u32, data + 64, 0xfedc_1234);
            batched.bus.writeData(u32, 0x0400_00d4, data + 64);
            batched.bus.writeData(u32, 0x0400_00d8, data + 32);
            batched.bus.writeData(u32, 0x0400_00dc, 0xa400_0001);
            batched.bus.irq_enable = 2;
            batched.bus.ime_enabled = true;
            batched.bus.requestInterrupt(2);
            batched.advanceClock(timing.hblank_start - until_hblank);
            var reference = batched;
            for (0..256) |_| {
                const steps = try batched.stepBatch(29);
                for (0..steps) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
                if (batched.cpu.instruction_address == 0x18) break;
            } else return error.ExpectedIrq;
            try std.testing.expectEqual(0, batched.cpu.registers[4]);
            try std.testing.expectEqual(0xfedf_1237, std.mem.readInt(u32, batched.bus.iwram[0x1020..][0..4], .little));
        }
    }
}

test "ROM ARM display transfers match timed steps across HBlank with and without prefetch" {
    const std = @import("std");
    const words = [_]u32{
        0xe1d0_10b6, // LDRH r1, [r0, #6] (VCOUNT)
        0xe59f_2008, // LDR r2, [pc, #8] (literal)
        0xe082_2001, // ADD r2, r2, r1
        0xe1c0_21b0, // STRH r2, [r0, #16] (BG0HOFS)
        0xe1a0_0000,
        0x0000_016a,
    };
    const rom = comptime blk: {
        var bytes: [words.len * 4]u8 = undefined;
        for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
        break :blk bytes;
    };
    for ([_]u16{ 0, 1 << 14 }) |waitcnt| {
        for (1..5) |limit| {
            var machine: Machine = undefined;
            machine.initCartridge(&rom);
            machine.bus.waitcnt = waitcnt;
            machine.cpu.registers[0] = Bus.dispcnt_address;
            machine.advanceClock(51 * timing.cycles_per_line);
            var reference = machine;
            const span = @import("arm.zig").runRomTransfers(&machine.cpu, &machine.bus, limit, 200);
            try std.testing.expectEqual(limit, span.steps);
            machine.advanceClock(span.cycles);
            for (0..limit) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
        }

        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        machine.bus.waitcnt = waitcnt;
        machine.cpu.registers[0] = Bus.dispcnt_address;
        machine.advanceClock(51 * timing.cycles_per_line + timing.hblank_start - 5);
        var reference = machine;
        var remaining: usize = 4;
        while (remaining != 0) {
            const count = try machine.stepBatch(remaining);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            remaining -= count;
        }
    }
}

test "batched ARM IRQ register accesses match timed steps at timer and HBlank edges" {
    const std = @import("std");
    const words = [_]u32{
        0xE591_2000, // LDR r2, [r1] reads IE and IF.
        0xE1C1_00B2, // STRH r0, [r1, #2] acknowledges Timer 0.
        0xE581_3008, // STR r3, [r1, #8] enables IME.
        0xE284_4001, // ADD r4, r4, #1.
        0xE1A0_0000, // NOP and lookahead.
        0xE1A0_0000,
        0xE1A0_0000,
        0xE1A0_0000,
    };
    const rom = comptime blk: {
        var bytes: [words.len * 4]u8 = undefined;
        for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
        break :blk bytes;
    };
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    const offsets_per_order = 29;
    for (0..4 * offsets_per_order) |index| {
        const offset = index % offsets_per_order + 1;
        const timer_first = index / offsets_per_order % 2 == 1;
        const hblank_offset = offset + @as(usize, if (timer_first) 7 else 0);
        const timer_offset = offset + @as(usize, if (timer_first) 0 else 7);
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &bios);
        if (index >= 2 * offsets_per_order) {
            @memcpy(batched.bus.iwram[0..rom.len], &rom);
            batched.bus.writeData(u32, Bus.iwram_base + 8, 0xe1c1_30b8); // STRH r3,[r1,#8]
            batched.cpu.instruction_address = Bus.iwram_base;
            batched.cpu.refillArmPipeline(&batched.bus);
        }
        batched.cpu.registers[0] = 8;
        batched.cpu.registers[1] = Bus.ie_address;
        batched.cpu.registers[3] = 1;
        batched.bus.writeData(u16, Bus.ie_address, 10);
        batched.bus.writeData(u16, Bus.dispstat_address, 1 << 4);
        batched.advanceClock(timing.hblank_start - hblank_offset);
        const reload = 0x10000 - @as(u32, @intCast(timer_offset));
        batched.bus.writeData(u32, 0x0400_0100, 0x00C0_0000 | reload);
        // IME exposes the latched HBlank request before either device deadline.
        const pending_hblank = offset == offsets_per_order and !timer_first;
        if (pending_hblank) batched.bus.requestInterrupt(2);
        var reference = batched;
        var remaining: usize = 6;
        while (remaining != 0) {
            const count = try batched.stepBatch(remaining);
            if (pending_hblank and remaining == 6) {
                try std.testing.expectEqual(@as(usize, 3), count);
            }
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqualDeep(reference.bus, batched.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
            remaining -= count;
        }
    }
}

pub fn snapshotMode3(self: *const Machine, frame: *video.Frame) error{NotMode3}!void {
    if (self.bus.dispcnt & 0b111 != 3) return error.NotMode3;
    video.decodeMode3(self.bus.vram[0..video.bitmap_size_bytes], frame);
}

/// Capture the current display configuration for instruction stepping and inspection.
pub fn snapshotBitmap(self: *const Machine, frame: *video.Frame) error{UnsupportedDisplayMode}!void {
    if (!self.supportsDisplayMode()) return error.UnsupportedDisplayMode;
    var display = self.currentDisplay();
    var latch = self.text_bg_latch;
    // For a static snapshot, settle the current limits through a complete VCOUNT cycle.
    for (0..timing.lines_per_frame) |line| display.vertical_windows.beginLine(line, display.registers);
    for (frame, 0..) |*row, y| {
        display.vertical_windows.beginLine(y, display.registers);
        display.renderLine(y, row, &latch);
    }
}

fn supportsDisplayMode(self: *const Machine) bool {
    return switch (self.bus.dispcnt & 7) {
        0...5 => true,
        else => false,
    };
}

/// Return the completed scanlines when called at the end of runFrame.
pub fn snapshotFrame(self: *const Machine, frame: *video.Frame) error{UnsupportedDisplayMode}!void {
    // STOP can suspend scanout before the first blanked scanline reaches HBlank.
    if (self.bus.power_mode == .stop and self.bus.dispcnt & (1 << 7) != 0) {
        if (self.affine_output) |out| out.rows = .initEmpty();
        frame.* = @splat(@splat(video.decodeColor(0x7FFF)));
        return;
    }
    if (self.rendered_frame_number == self.elapsed_cycles / timing.cycles_per_frame) {
        frame.* = self.rendered_frame;
        return;
    }
    if (self.affine_output) |out| out.rows = .initEmpty();
    try self.snapshotBitmap(frame);
}

fn currentDisplay(self: *const Machine) Display {
    return .{
        .control = self.bus.dispcnt,
        .vertical_windows = self.vertical_windows,
        .green_swap = self.bus.greenswap != 0,
        .registers = &self.bus.display_registers,
        .vram = &self.bus.vram,
        .palette = &self.bus.palette,
        .oam = &self.bus.oam,
    };
}

test "Mode 0 composites sprites through window masks, alpha and affine sampling" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0xB100);
    bus.writeData(u16, 0x0400_0008, 0x0400);
    @memset(bus.vram[0..32], 0x11); // A solid red BG0 tile.
    @memset(bus.vram[0x10020..0x10040], 0x22); // A solid blue OBJ tile.
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 512 + 4, 0x7C00);
    bus.writeData(u32, Bus.oam_base, 0x0000_0400); // Semi-transparent OBJ at (0, 0).
    bus.writeData(u16, Bus.oam_base + 4, 1);
    bus.writeData(u32, Bus.oam_base + 8, 0x0008_0800); // OBJ window at (8, 0).
    bus.writeData(u16, Bus.oam_base + 12, 1);
    bus.writeData(u16, 0x0400_0040, 4);
    bus.writeData(u16, 0x0400_0044, 8);
    // Window 0 draws BG0 and OBJ with effects off. The OBJ window hides both.
    bus.writeData(u32, 0x0400_0048, 0x0031_0011);
    bus.writeData(u32, 0x0400_0050, 0x0808_0100);

    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x7C00), frame[0][3]);
    try std.testing.expectEqual(video.decodeColor(0x3C0F), frame[0][4]);
    try std.testing.expectEqual(video.decodeColor(0), frame[0][8]);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][16]);

    // A wrapped WIN0 can include all, none, or only part of the visible scanline.
    for ([_]u16{ 0xFFF0, 0xFF00, 0x0402 }) |limits| {
        bus.writeData(u16, 0x0400_0040, limits);
        try machine.snapshotBitmap(&frame);
        const blue = video.decodeColor(0x7C00);
        const blended = video.decodeColor(0x3C0F);
        try std.testing.expectEqual(if (limits == 0xFF00) blended else blue, frame[0][0]);
        try std.testing.expectEqual(if (limits == 0xFFF0) blue else blended, frame[0][2]);
        try std.testing.expectEqual(if (limits == 0xFF00) blended else blue, frame[0][4]);
    }

    bus.writeData(u16, Bus.dispcnt_address, 0x1100);
    // A semitransparent OBJ still blends with BG0 when all windows are disabled.
    var row: [video.width]video.Rgb = undefined;
    machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
    try std.testing.expectEqual(video.decodeColor(0x3C0F), row[0]);

    // Compare with the per-pixel compositor when a semitransparent sprite wraps
    // vertically. A uniform row can still require alpha, even in brightness mode.
    bus.writeData(u16, Bus.oam_base, 0x04FC);
    bus.writeData(u16, 0x0400_0054, 8);
    const all_backgrounds: [video.width]u8 = @splat(0x0F);
    for ([_]u32{
        0x0808_0100, // BG0 behind a semitransparent OBJ.
        0x0808_1000, // Only OBJ is a second target.
        0x0808_0241, // The second target BG1 is disabled.
        0x0010_0150, // Identity alpha.
        0x0010_0191, // Identity alpha on OBJ, brighten exposed BG0.
        0x0808_0181, // Blend OBJ with BG0, brighten exposed BG0.
    }) |blend| {
        bus.writeData(u32, 0x0400_0050, blend);
        const display = machine.currentDisplay();
        var reference = display;
        reference.bg_pixel_mask = &all_backgrounds;
        for ([_]usize{ 0, 3, 4, 64 }) |y| {
            var expected: [video.width]video.Rgb = undefined;
            var latch = machine.text_bg_latch;
            display.renderLine(y, &row, &machine.text_bg_latch);
            reference.renderLine(y, &expected, &latch);
            try std.testing.expectEqualSlices(video.Rgb, &expected, &row);
            try std.testing.expectEqual(latch, machine.text_bg_latch);
        }
    }
    bus.writeData(u32, 0x0400_0050, 0x0808_0100);
    bus.writeData(u16, Bus.oam_base, 0x0300); // Double-size affine OBJ.
    bus.writeData(u16, Bus.oam_base + 6, 0x0100);
    bus.writeData(u16, Bus.oam_base + 30, 0x0100);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[3][4]);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[4][3]);
    try std.testing.expectEqual(video.decodeColor(0x7C00), frame[4][4]);
}

test "cached Mode 0 effects match a fresh draw through layer, palette and compositor changes" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.dispcnt = 0x0300;
    bus.bg_enable_ready = 3;
    bus.writeData(u16, 0x0400_0008, 0x1000);
    bus.writeData(u16, 0x0400_000A, 0x1101);
    bus.writeData(u32, 0x0400_0050, 0x0808_0241);
    var random = std.Random.DefaultPrng.init(411);
    random.random().bytes(&bus.vram);
    random.random().bytes(&bus.palette);
    for (0..11) |frame| {
        switch (frame) {
            2 => bus.writeData(u16, 0x0400_0010, 5), // New BG indices.
            3 => random.random().bytes(&bus.palette),
            4 => bus.writeData(u16, 0x0400_0052, 0x0402),
            5 => bus.greenswap = 1,
            6 => bus.greenswap = 0,
            7 => bus.dispcnt = 0x0080, // A different path overwrites the row.
            8 => bus.dispcnt = 0x0300,
            9 => {
                bus.bg_pixels_changed = true;
                @memset(&bus.bg_pixel_mask, 1);
            },
            else => {},
        }
        var display = machine.currentDisplay();
        // The scanline starts after both BG enable delays have elapsed.
        bus.bg_enable_ready = @truncate(bus.dispcnt >> 8);
        if (bus.bg_pixels_changed) display.bg_pixel_mask = &bus.bg_pixel_mask;
        var latch = machine.text_bg_latch;
        var expected: [video.width]video.Rgb = undefined;
        display.renderLine(0, &expected, &latch);
        machine.renderAtHBlank(frame * timing.cycles_per_frame + timing.hblank_start);
        try std.testing.expectEqualSlices(video.Rgb, &expected, &machine.rendered_frame[0]);
        try std.testing.expectEqual(latch, machine.text_bg_latch);
        try std.testing.expectEqual(frame != 5 and frame != 7, machine.scanline_cache.effects.valid.isSet(0));
    }
}

test "offscreen sprite columns spend the scanline budget before a sprite wraps into view" {
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x1020); // OBJ enabled, 954 cycles per line.
    @memset(bus.vram[0x10000..0x10020], 0x11);
    bus.writeData(u16, Bus.palette_base + 514, 0x001F);

    // 119 invisible eight-pixel sprites leave two columns for sprite 119.
    for (0..119) |i| bus.writeData(u32, Bus.oam_base + @as(u32, @intCast(i * 8)), 0x0100_00FF);
    bus.writeData(u32, Bus.oam_base + 119 * 8, 0x01FF_00FF);
    var row: [video.width]video.Rgb = undefined;
    machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
    try @import("std").testing.expectEqual(video.decodeColor(0x001F), row[0]);
    for (row[1..]) |pixel| try @import("std").testing.expectEqual(video.decodeColor(0), pixel);
}

test "full-width windows match per-pixel composition in every mode" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    var random = std.Random.DefaultPrng.init(73);
    random.random().bytes(&bus.vram);
    random.random().bytes(&bus.palette);
    // WIN0 covers the screen. Vary its visible layers and fade below.
    bus.writeData(u16, 0x0400_0040, 0x00FF);
    bus.writeData(u16, 0x0400_0050, 0x00BF);
    const all_backgrounds: [video.width]u8 = @splat(0x0F);
    // Overlap sprites with all four BG priorities, including across an eight-pixel boundary.
    for (0..4) |i| {
        const oam = Bus.oam_base + @as(u32, @intCast(i * 8));
        bus.writeData(u16, oam + 2, @intCast(4 + i * 6));
        bus.writeData(u16, oam + 4, @intCast(i * 1024 + i));
    }
    for (0..6) |mode| {
        bus.writeData(u16, Bus.dispcnt_address, @intCast(0x3F00 | mode));
        var plain = machine.currentDisplay();
        plain.green_swap = true;
        plain.vertical_windows.active[0] = true;
        var windowed = plain;
        // Supplying the per-dot BG mask forces the general compositor.
        windowed.bg_pixel_mask = &all_backgrounds;
        var plain_latch: u16 = 0;
        var windowed_latch: u16 = 0;
        for ([_]u16{ 1, 4, 7 }) |mosaic_width| {
            bus.writeData(u16, 0x0400_004C, 0x0020 | (mosaic_width - 1));
            for (0..4) |bg| {
                const address = 0x0400_0008 + @as(u32, @intCast(bg * 2));
                const priority = if (mosaic_width == 7) 0 else 3 - bg;
                bus.writeData(u16, address, @intCast(0xC0 | priority | (bg << 8)));
            }
            for ([_]usize{ 0, 5, 47, 159 }, [_]u16{ 0x1F, 0x3E, 0x20, 0x33 }) |y, mask| {
                bus.writeData(u16, 0x0400_0048, mask);
                bus.writeData(u16, 0x0400_0054, if (y == 0 or y == 159) 8 else 0);
                var actual: [video.width]video.Rgb = undefined;
                var expected: [video.width]video.Rgb = undefined;
                plain.renderLine(y, &actual, &plain_latch);
                windowed.renderLine(y, &expected, &windowed_latch);
                try std.testing.expectEqualSlices(video.Rgb, &expected, &actual);
                try std.testing.expectEqual(windowed_latch, plain_latch);
            }
        }
    }
}

test "bitmap BG2 priority and transparency compose with upper OBJ VRAM" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.writeData(u16, Bus.palette_base + 0x202, 0x7C00);
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.vram_base + 0x14000, 0x1111);
    bus.writeData(u16, Bus.oam_base + 4, 0x600); // Tile 512, priority 1.
    var row: [video.width]video.Rgb = undefined;
    for ([_]u16{ 3, 4, 5 }) |mode| {
        bus.writeData(u16, Bus.dispcnt_address, 0x1400 | mode);
        bus.writeData(u16, Bus.vram_base, if (mode == 4) 1 else 0x001F);
        bus.writeData(u16, 0x0400_000C, 0);
        machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
        try std.testing.expectEqual(video.decodeColor(0x001F), row[0]);
        try std.testing.expectEqual(video.decodeColor(if (mode == 4) 0x7C00 else 0), row[1]);
        bus.writeData(u16, 0x0400_000C, 1);
        machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
        try std.testing.expectEqual(video.decodeColor(0x7C00), row[0]);
    }
    // Lower OBJ tiles overlap the bitmap pages and cannot supply sprite pixels.
    bus.writeData(u16, Bus.oam_base + 4, 0);
    bus.writeData(u16, Bus.vram_base + 0x10000, 0x1111);
    machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
    try std.testing.expectEqual(video.decodeColor(0x001F), row[0]);
}

test "a tile fetched beyond the last pixel can change only the cached row's bus latch" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.dispcnt = 0x0300;
    bus.bg_enable_ready = 3;
    bus.bg_enable_previous = 3;
    bus.writeData(u16, 0x0400_0008, 30 << 8);
    bus.writeData(u16, 0x0400_000a, 31 << 8);
    // Both layers draw transparent tile 0. Only BG1's fetch past pixel 239
    // sees tile 64, on a separate character page.
    const final_entry = Bus.vram_base + 31 * 2048 + 30 * 2;
    bus.writeData(u16, final_entry, 64);
    bus.writeData(u16, Bus.vram_base + 64 * 32 + 2, 0x9876);
    bus.writeData(u16, Bus.vram_base + 128 * 32 + 2, 0x1234);
    for (0..6) |frame| {
        switch (frame) {
            // A different block in tile 64's page leaves the row reusable.
            2 => bus.writeData(u16, Bus.vram_base + 64 * 32 + 64, 1),
            3 => bus.writeData(u16, final_entry, 128),
            5 => bus.writeData(u16, Bus.vram_base + 128 * 32 + 2, 0x4321),
            else => {},
        }
        machine.text_bg_latch = 0;
        machine.renderAtHBlank(frame * timing.cycles_per_frame + timing.hblank_start);
        const expected: u16 = if (frame < 3) 0x9876 else if (frame < 5) 0x1234 else 0x4321;
        try std.testing.expectEqual(expected, machine.text_bg_latch);
        if (frame == 2) {
            try std.testing.expect(machine.scanline_cache.tiled.keys[0].dependencies != null);
        }
        for (machine.rendered_frame[0]) |pixel| try std.testing.expectEqual(video.decodeColor(0), pixel);
    }
}

test "machine clock routes timer overflow IRQs while delivery is masked" {
    const std = @import("std");
    // Keep the CPU idle to isolate shared-clock device advancement and IRQ latching.
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    machine.bus.writeData(u32, 0x0400_0100, 0x00C0_FFFE);
    machine.advanceClock(3);
    try std.testing.expectEqual(@as(u16, 0), machine.bus.irq_flags);
    machine.advanceClock(1);
    try std.testing.expectEqual(@as(u16, 8), machine.bus.irq_flags);
    try std.testing.expect(!machine.bus.irqLine());
    try std.testing.expectEqual(@as(u16, 0xFFFF), machine.bus.readData(u16, 0x0400_0100));
}

test "Mode 0 shares open bus between text layers and across invalid map reads" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    var row: [video.width]video.Rgb = undefined;
    bus.writeData(u16, Bus.palette_base + 6, 0x001F);
    bus.writeData(u16, Bus.dispcnt_address, 0x0300);
    bus.writeData(u16, 0x0400_0008, 0x010C); // BG0 tile 512 exceeds character block 3.
    bus.writeData(u16, 0x0400_000A, 0x0200);
    bus.writeData(u16, Bus.vram_base + 0x800, 512);
    bus.writeData(u16, Bus.vram_base + 0x1000, 3);
    machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
    try std.testing.expectEqual(video.decodeColor(0x001F), row[0]);

    // Start in the right half of a wide map beginning at screen block 31.
    // The retained value selects tile 1. Both VRAM[0] and OBJ VRAM contain zero.
    bus.writeData(u16, Bus.dispcnt_address, 0x0100);
    bus.writeData(u16, 0x0400_0008, 0x5F00);
    bus.writeData(u16, 0x0400_0010, 256);
    bus.writeData(u16, Bus.vram_base + 32, 3);
    machine.text_bg_latch = 1;
    machine.currentDisplay().renderLine(0, &row, &machine.text_bg_latch);
    try std.testing.expectEqual(video.decodeColor(0x001F), row[0]);
}

test "Thumb OAM stores across HBlank match timed execution" {
    const std = @import("std");
    const rom = [_]u8{ 0x08, 0x80, 0x88, 0x52, 0x00, 0x20, 0x00, 0x20, 0, 0, 0, 0 };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for (1..12) |before_edge| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.registers[0] = 0x1234;
            batched.cpu.registers[1] = Bus.oam_base + 0x7ff;
            batched.cpu.registers[2] = 2;
            batched.cpu.pipeline = batched.bus.fetchThumbPair(Bus.rom_base);
            batched.advanceClock(timing.hblank_start - before_edge);
            var reference = batched;
            var remaining: usize = 3;
            while (remaining != 0) {
                const n = try batched.stepBatch(remaining);
                for (0..n) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                remaining -= n;
            }
            try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12 }, batched.bus.oam[0..2]);
        }
    }
}

test "Thumb cartridge register stores update OAM across mirrors and HBlank" {
    const std = @import("std");
    const words = [_]u16{
        0xc808, // LDMIA r0!, {r3}.
        0xc108, // STMIA r1!, {r3}.
        0xc10b, // STMIA r1!, {r0,r1,r3}, storing the updated base.
        0x2000,
        0x2000,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for ([_]u32{ 0x724, 0x725, 0x7f8 }) |offset| {
            for ([_]u64{ 1, 9, 30 }) |before_edge| {
                var batched: Machine = undefined;
                batched.initCartridge(std.mem.asBytes(&words));
                const bus = &batched.bus;
                bus.writeData(u16, Bus.waitcnt_address, waitcnt);
                bus.writeData(u32, Bus.iwram_base, 0x1234_5678);
                bus.oam_latch = .clean;
                batched.cpu.cpsr |= Cpu.thumb_bit;
                batched.cpu.registers[0] = Bus.iwram_base;
                batched.cpu.registers[1] = Bus.oam_base + offset;
                batched.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
                batched.advanceClock(timing.hblank_start - before_edge);
                var reference = batched;
                var remaining: usize = 3;
                while (remaining != 0) {
                    const steps = try batched.stepBatch(remaining);
                    for (0..steps) |_| try reference.stepTimed();
                    try std.testing.expectEqualDeep(reference.bus, batched.bus);
                    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                    remaining -= steps;
                }
                try std.testing.expectEqualSlices(u8, &.{ 0x78, 0x56, 0x34, 0x12 }, bus.oam[(offset & 0x3fc)..][0..4]);
            }
        }
    }
}

test "Thumb cartridge halfword palette accesses preserve timing and mirrored colors" {
    const std = @import("std");
    const words = [_]u16{
        0x880a, // LDRH r2,[r1].
        0x8008, // STRH r0,[r1].
        0x880b, // LDRH r3,[r1].
        0,
        0,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for ([_]u32{ 0x401, 0x601 }) |offset| {
            for (1..12) |before_edge| {
                var batched: Machine = undefined;
                batched.initCartridge(std.mem.asBytes(&words));
                const bus = &batched.bus;
                bus.writeData(u16, Bus.waitcnt_address, waitcnt);
                bus.writeData(u16, Bus.palette_base + offset, 0x1234);
                bus.bg_palette_dirty = false;
                batched.cpu.cpsr |= Cpu.thumb_bit;
                batched.cpu.registers[0] = 0x1f;
                batched.cpu.registers[1] = Bus.palette_base + offset;
                batched.cpu.refillThumbPipeline(bus);
                batched.advanceClock(timing.hblank_start - before_edge);
                var reference = batched;
                var remaining: usize = 3;
                while (remaining != 0) {
                    const count = try batched.stepBatch(remaining);
                    for (0..count) |_| try reference.stepTimed();
                    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                    try std.testing.expectEqualDeep(reference.bus, batched.bus);
                    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                    try std.testing.expectEqualDeep(reference.rendered_frame, batched.rendered_frame);
                    remaining -= count;
                }
            }
        }
    }
}

test "indexed rows observe host palette edits and HBlank DMA on the next line" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA }); // B to self.
    const bus = &machine.bus;
    bus.dispcnt = 0;
    bus.writeData(u16, Bus.palette_base, 0x001F);
    try machine.runToVBlank(timing.cycles_per_frame);
    try std.testing.expectEqual(video.decodeColor(0x001F), machine.rendered_frame[1][0]);

    // The host can change palette memory directly between frame calls.
    std.mem.writeInt(u16, bus.palette[0..2], 0x03E0, .little);
    const channel = @import("../hardware/dma.zig").end - 12;
    bus.writeData(u16, Bus.iwram_base, 0x7C00);
    bus.writeData(u32, channel, Bus.iwram_base);
    bus.writeData(u32, channel + 4, Bus.palette_base + 0x400); // Mirrored backdrop.
    bus.writeData(u32, channel + 8, 0xA000_0001);
    try machine.runToVBlank(timing.cycles_per_frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), machine.rendered_frame[0][0]);
    try std.testing.expectEqual(video.decodeColor(0x7C00), machine.rendered_frame[1][0]);
}

test "reused text rows still fetch VRAM and respect palette and backdrop effects" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.dispcnt = 0x0100;
    bus.bg_enable_ready = 1;
    bus.bg_enable_previous = 1;
    bus.display_registers.write(0x0400_0008, 31 << 8);
    @memset(bus.vram[32..36], 0x11); // First row of 4bpp tile 1.
    for (0..32) |column| {
        bus.writeData(u16, Bus.vram_base + 0xF800 + @as(u32, @intCast(column * 2)), 1);
    }
    bus.writeData(u16, Bus.palette_base, 0x7C00);
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    const red = video.decodeColor(0x001F);
    const green = video.decodeColor(0x03E0);
    const blue = video.decodeColor(0x7C00);
    const white = video.decodeColor(0x7FFF);

    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expect(machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(red, machine.rendered_frame[0][0]);
    const expected_latch = machine.text_bg_latch;
    try std.testing.expectEqual(@as(u16, 0x1111), expected_latch);
    machine.text_bg_latch = 0xABCD;
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(expected_latch, machine.text_bg_latch);

    bus.writeData(u16, Bus.palette_base + 2, 0x03E0);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(green, machine.rendered_frame[0][0]);
    bus.dispcnt = 0;
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(blue, machine.rendered_frame[0][0]);
    try std.testing.expectEqual(expected_latch, machine.text_bg_latch);

    bus.display_registers.write(0x0400_0050, 0x00A0); // Brighten the backdrop.
    bus.display_registers.write(0x0400_0054, 16);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expect(!machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(white, machine.rendered_frame[0][0]);
}

test "aligned text rows match the compositor when the last tile changes" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.dispcnt = 0x0100;
    bus.bg_enable_ready = 1;
    bus.bg_enable_previous = 1;
    bus.display_registers.write(0x0400_0008, (31 << 8) | (3 << 2));
    bus.display_registers.write(0x0400_0010, 8);
    bus.writeData(u16, Bus.vram_base + 0xF802, 0x2C01); // Both flips, bank 2.
    const offscreen_entry = Bus.vram_base + 0xF800 + 31 * 2;
    bus.writeData(u16, offscreen_entry, 0x0402); // Flip the offscreen fetch.
    bus.writeData(u32, Bus.vram_base + 0xC000 + 32 + 7 * 4, 0x8765_4321);
    bus.writeData(u16, Bus.palette_base + (32 + 8) * 2, 0x001F);

    for ([_]u16{ 0xABCD, 0x0123, 0xFFFF }, 0..) |word, frame| {
        bus.writeData(u16, Bus.vram_base + 0xC000 + 64, word);
        // An unbacked final tile uses the ordered open-bus fetch path.
        if (frame == 2) bus.writeData(u16, offscreen_entry, 0x03FF);
        var expected: [video.width]video.Rgb = undefined;
        var latch = machine.text_bg_latch;
        machine.currentDisplay().renderLine(0, &expected, &latch);
        machine.renderAtHBlank(frame * timing.cycles_per_frame + timing.hblank_start);
        try std.testing.expectEqualSlices(video.Rgb, &expected, &machine.rendered_frame[0]);
        try std.testing.expectEqual(video.decodeColor(0x001F), machine.rendered_frame[0][0]);
        try std.testing.expectEqual(latch, machine.text_bg_latch);
        if (frame < 2) try std.testing.expectEqual(word, machine.text_bg_latch);
    }
}

test "plain row reuse checks latched OAM for vertically wrapped sprites" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.dispcnt = 0x1040; // OBJ enabled with 1D mapping.
    bus.writeData(u16, Bus.palette_base, 0x7C00);
    bus.writeData(u16, Bus.palette_base + 514, 0x001F);
    @memset(bus.vram[0x10000..][0..128], 0x11);
    for (0..128) |index| {
        bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(index * 8)), 0x0200);
    }
    machine.line_oam = bus.oam;
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expect(machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(video.decodeColor(0x7C00), machine.rendered_frame[0][0]);

    // A 16x16 affine sprite at Y=250 wraps into line zero once OAM is latched.
    bus.writeData(u16, Bus.oam_base, 0x0100 | 250);
    bus.writeData(u16, Bus.oam_base + 2, 1 << 14);
    bus.writeData(u16, Bus.oam_base + 6, 0x0100);
    bus.writeData(u16, Bus.oam_base + 30, 0x0100);
    machine.renderAtHBlank(timing.cycles_per_frame + timing.hblank_start);
    try std.testing.expect(machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(video.decodeColor(0x7C00), machine.rendered_frame[0][0]);

    machine.renderAtHBlank(2 * timing.cycles_per_frame + timing.hblank_start);
    try std.testing.expect(!machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(video.decodeColor(0x001F), machine.rendered_frame[0][0]);

    // Toggling OBJ only changes whether we consult the cached result.
    bus.dispcnt &= ~@as(u16, 0x1000);
    machine.renderAtHBlank(3 * timing.cycles_per_frame + timing.hblank_start);
    try std.testing.expectEqual(video.decodeColor(0x7C00), machine.rendered_frame[0][0]);
    bus.dispcnt |= 0x1000;
    bus.oam_latch = .clean;
    bus.writeData(u16, Bus.oam_base, 0x0200);
    machine.renderAtHBlank(4 * timing.cycles_per_frame + timing.hblank_start);
    try std.testing.expectEqual(video.decodeColor(0x001F), machine.rendered_frame[0][0]);
    machine.renderAtHBlank(5 * timing.cycles_per_frame + timing.hblank_start);
    try std.testing.expect(machine.scanline_cache.valid.isSet(0));
    try std.testing.expectEqual(video.decodeColor(0x7C00), machine.rendered_frame[0][0]);
}

test "sprite coverage follows the latched canvas across HBlank" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.dispcnt = 0x1040;
    bus.writeData(u16, Bus.palette_base, 0x7C00);
    bus.writeData(u16, Bus.palette_base + 514, 0x001F);
    @memset(bus.vram[0x10000..][0..32], 0x11);
    for (1..128) |i| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(i * 8)), 0x0200);
    machine.latchOam();
    bus.oam_latch = .clean;

    // The 8x8 sprite ends on line 7. Its new Y is latched after drawing line 8.
    for (0..12) |y| {
        if (y == 8) bus.writeData(u16, Bus.oam_base, 9);
        if (y == 10) bus.writeData(u16, Bus.oam_base, 40);
        machine.renderAtHBlank(y * timing.cycles_per_line + timing.hblank_start);
        const covered = y < 8 or y == 9 or y == 10;
        const expected = video.decodeColor(if (covered) 0x001F else 0x7C00);
        try std.testing.expectEqual(expected, machine.rendered_frame[y][0]);
        try std.testing.expectEqual(!covered, machine.scanline_cache.valid.isSet(y));
    }
}

test "composited rows track sprite moves and matrix writes between scanlines" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.dispcnt = 0x1300;
    bus.bg_enable_ready = 3;
    bus.bg_enable_previous = 3;
    for (0..128) |i| bus.oam[i * 8 + 1] = 2;
    bus.writeData(u16, Bus.palette_base + 514, 0x001f);
    // Only the left half of the affine sprite's tile is opaque.
    for (0..8) |y| bus.writeData(u16, Bus.vram_base + 0x10000 + @as(u32, @intCast(y)) * 4, 0x1111);
    bus.writeData(u16, Bus.oam_base + 30, 0x100);

    for (0..3) |frame| {
        bus.writeData(u16, Bus.oam_base, 0x0104);
        bus.writeData(u16, Bus.oam_base + 6, 0x100);
        machine.latchOam();
        for (0..20) |y| {
            if (frame == 1 and y == 1) bus.writeData(u16, Bus.oam_base, 0x0108);
            if (frame == 2 and y == 1) bus.writeData(u16, Bus.oam_base + 6, 0);
            var reference = machine.currentDisplay();
            reference.oam = &machine.line_oam;
            var expected: [video.width]video.Rgb = undefined;
            var latch = machine.text_bg_latch;
            reference.renderLine(y, &expected, &latch);
            machine.renderAtHBlank(frame * timing.cycles_per_frame + y * timing.cycles_per_line + timing.hblank_start);
            try std.testing.expectEqualSlices(video.Rgb, &expected, &machine.rendered_frame[y]);
            try std.testing.expectEqual(latch, machine.text_bg_latch);
            if (frame != 0 and y == 2) try std.testing.expect(machine.scanline_cache.tiled.valid.isSet(y));
        }
    }
}

test "cached text layers follow tile writes, scrolling, palettes and host edits" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.dispcnt = 0x1340;
    bus.bg_enable_ready = 3;
    bus.bg_enable_previous = 3;
    for (0..128) |i| bus.oam[i * 8 + 1] = 2;
    bus.writeData(u16, 0x0400_0008, 0x0100);
    bus.writeData(u16, 0x0400_000a, 0x0201);
    for (0..8) |y| bus.writeData(u32, Bus.vram_base + @as(u32, @intCast(y * 4)), 0x12311231);
    bus.writeData(u16, Bus.palette_base + 4, 0x03e0);
    bus.writeData(u16, Bus.palette_base + 6, 0x7c00);
    machine.scanline_cache.track_palette_writes = true;

    for (0..5) |frame| {
        bus.writeData(u16, Bus.palette_base + 2, @intCast(frame + 1));
        if (frame == 2) bus.vram[0] = 0x22;
        if (frame == 3) bus.writeData(u16, 0x0400_0010, 1);
        for (0..8) |y| {
            if (frame == 4 and y == 3) bus.writeData(u32, Bus.vram_base + 12, 0x33333333);
            var reference = machine.currentDisplay();
            reference.oam = &machine.line_oam;
            var expected: [video.width]video.Rgb = undefined;
            var latch = machine.text_bg_latch;
            reference.renderLine(y, &expected, &latch);
            machine.renderAtHBlank(frame * timing.cycles_per_frame + y * timing.cycles_per_line + timing.hblank_start);
            try std.testing.expectEqualSlices(video.Rgb, &expected, &machine.rendered_frame[y]);
            try std.testing.expectEqual(latch, machine.text_bg_latch);
        }
        try std.testing.expect(machine.scanline_cache.effects.entries[0] == .text);
    }
}

test "composited bitmap rows track pixels in upper VRAM, affine origins and palette" {
    const std = @import("std");
    var machine: Machine = undefined;
    for ([_]u16{ 3, 4, 5 }) |mode| {
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        bus.dispcnt = 0x0400 | mode | (if (mode == 3) @as(u16, 0) else 0x10);
        bus.bg_enable_ready = 4;
        bus.bg_enable_previous = 4;
        bus.greenswap = 1; // Exercise the composited row path.
        const y: u16 = if (mode == 3) 140 else 120;
        bus.display_registers.write(0x0400_002c, y << 8);
        const stride: u32 = switch (mode) {
            3 => 480,
            4 => 240,
            else => 320,
        };
        const page: u32 = if (mode == 3) 0 else 0xa000;
        const address = Bus.vram_base + page + y * stride;
        try std.testing.expect(address >= Bus.vram_base + 0x10000);
        bus.writeData(u16, Bus.palette_base + 2, 0x001f);
        bus.writeData(u16, Bus.palette_base + 4, 0x7c00);
        for (0..5) |frame| {
            if (frame == 0 or frame == 2) {
                const pixel: u16 = if (mode == 4)
                    (if (frame == 0) @as(u16, 0x0101) else 0x0202)
                else if (frame == 0) 0x001f else 0x7c00;
                bus.writeData(u16, address, pixel);
                bus.writeData(u16, address + 2, pixel);
            }
            if (frame == 3 and mode == 4) bus.writeData(u16, Bus.palette_base + 4, 0x001f);
            if (frame == 4) bus.display_registers.write(0x0400_0028, 4 << 8);
            machine.renderAtHBlank(frame * timing.cycles_per_frame + timing.hblank_start);
            try std.testing.expect(machine.scanline_cache.tiled.valid.isSet(0));
            const expected: u16 = if (frame == 4) 0 else if (frame < 2 or (frame == 3 and mode == 4)) 0x001f else 0x7c00;
            try std.testing.expectEqual(video.decodeColor(expected), machine.rendered_frame[0][0]);
        }
    }
}

test "HBlank DMA reloads the affine origin for the following bitmap row" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initBios(&.{}, @embedFile("emibios"));
    const bus = &machine.bus;
    bus.dispcnt = 0x0404;
    bus.bg_enable_ready = 4;
    bus.bg_enable_previous = 4;
    bus.writeData(u16, Bus.palette_base + 2, 0x001f);
    bus.writeData(u16, Bus.palette_base + 4, 0x7c00);
    bus.writeData(u16, Bus.palette_base + 6, 0x03e0);
    @memset(bus.vram[0..video.width], 1);
    @memset(bus.vram[7 * video.width ..][0..video.width], 2);
    @memset(bus.vram[4 * video.width ..][0..video.width], 3);
    @memset(bus.vram[6 * video.width ..][0..video.width], 1);
    bus.writeData(u32, Bus.iwram_base, 7 << 8);
    bus.writeData(u32, Bus.iwram_base + 4, 4 << 8);
    bus.writeData(u32, Dma.base, Bus.iwram_base);
    bus.writeData(u32, Dma.base + 4, 0x0400_002c);
    bus.writeData(u16, Dma.base + 8, 1);
    bus.writeData(u16, Dma.base + 10, 0xa660);

    bus.power_mode = .halt;
    machine.advanceClock(timing.hblank_start);
    try std.testing.expectEqual(video.decodeColor(0x001f), machine.rendered_frame[0][0]);
    while (machine.elapsed_cycles < timing.hblank_start + timing.cycles_per_line) try machine.stepTimed();
    try std.testing.expectEqual(video.decodeColor(0x7c00), machine.rendered_frame[1][0]);
    // Let the second HBlank request update the affine origin before disabling.
    while (bus.display_dma_requests != 0) try machine.stepTimed();
    bus.writeData(u16, Dma.base + 10, 0);
    bus.writeData(u16, 0x0400_0026, 0x0200);
    while (machine.elapsed_cycles < timing.hblank_start + 2 * timing.cycles_per_line) try machine.stepTimed();
    try std.testing.expectEqual(video.decodeColor(0x03e0), machine.rendered_frame[2][0]);
    while (machine.elapsed_cycles < timing.hblank_start + 3 * timing.cycles_per_line) try machine.stepTimed();
    try std.testing.expectEqual(video.decodeColor(0x001f), machine.rendered_frame[3][0]);
    machine.advanceClock(timing.vblank_start - machine.elapsed_cycles);
    try std.testing.expectEqualDeep(@as([2][2]i32, @splat(@splat(0))), bus.display_registers.affine_bias);
}

test "forced blank rows follow mid-frame transitions and checkpoint restore" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const saved = try std.testing.allocator.create(Checkpoint);
    defer std.testing.allocator.destroy(saved);
    const white = video.decodeColor(0x7FFF);
    const red = video.decodeColor(0x001F);
    const first = timing.hblank_start;
    const second = first + timing.cycles_per_line;

    machine.bus.writeData(u16, Bus.palette_base, 0x001F);
    machine.bus.writeData(u16, Bus.dispcnt_address, 0x80);
    machine.renderAtHBlank(first);
    machine.bus.writeData(u16, Bus.dispcnt_address, 0);
    machine.renderAtHBlank(second);
    machine.checkpoint(saved);
    try std.testing.expectEqual(white, machine.rendered_frame[0][0]);
    try std.testing.expectEqual(red, machine.rendered_frame[1][0]);

    machine.renderAtHBlank(first + timing.cycles_per_frame);
    machine.bus.writeData(u16, Bus.dispcnt_address, 0x80);
    machine.renderAtHBlank(second + timing.cycles_per_frame);
    try std.testing.expectEqual(red, machine.rendered_frame[0][0]);
    try std.testing.expectEqual(white, machine.rendered_frame[1][0]);

    saved.restore(&machine, null);
    machine.bus.writeData(u16, Bus.dispcnt_address, 0x80);
    machine.renderAtHBlank(first + timing.cycles_per_frame);
    machine.renderAtHBlank(second + timing.cycles_per_frame);
    try std.testing.expectEqual(@as(usize, 2), machine.rendered_lines);
    for (machine.rendered_frame[0..2]) |row| {
        for (row) |pixel| try std.testing.expectEqual(white, pixel);
    }
}

test "timed bitmap rows use live data across page flips and format changes" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.dispcnt = 0x0404;
    bus.bg_enable_ready = 4;
    bus.bg_enable_previous = 4;
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.writeData(u16, Bus.vram_base, 0x0101);
    bus.writeData(u16, Bus.vram_base + video.width, 0x0101);
    bus.writeData(u16, Bus.vram_base + 0xA000, 0x0202);
    const red = video.decodeColor(0x001F);
    const green = video.decodeColor(0x03E0);
    const blue = video.decodeColor(0x7C00);

    machine.renderAtHBlank(timing.hblank_start);
    machine.renderAtHBlank(timing.hblank_start + timing.cycles_per_line);
    try std.testing.expect(machine.scanline_cache.valid.isSet(0));
    try std.testing.expect(machine.scanline_cache.valid.isSet(1));
    try std.testing.expectEqual(red, machine.rendered_frame[0][0]);

    bus.writeData(u16, Bus.palette_base + 2, 0x7C00);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(blue, machine.rendered_frame[0][0]);
    try std.testing.expect(!machine.scanline_cache.valid.isSet(1));
    machine.renderAtHBlank(timing.hblank_start + timing.cycles_per_line);
    try std.testing.expectEqual(blue, machine.rendered_frame[1][0]);

    bus.writeData(u8, Bus.dispcnt_address, 0x14);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(green, machine.rendered_frame[0][0]);
    // Simulate a direct VRAM mutation without passing through the regular bus write handler.
    bus.vram[0xA000] = 1;
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(blue, machine.rendered_frame[0][0]);

    bus.writeData(u8, Bus.dispcnt_address, 0x94);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(video.decodeColor(0x7FFF), machine.rendered_frame[0][0]);
    try std.testing.expect(!machine.scanline_cache.valid.isSet(0));
    bus.writeData(u8, Bus.dispcnt_address, 0x14);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(blue, machine.rendered_frame[0][0]);

    // The same raw bytes have different meanings in direct and indexed color.
    bus.writeData(u16, Bus.vram_base, 0x0201);
    bus.writeData(u8, Bus.dispcnt_address, 0x04);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(blue, machine.rendered_frame[0][0]);
    bus.writeData(u8, Bus.dispcnt_address, 0x03);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(video.decodeColor(0x0201), machine.rendered_frame[0][0]);
    bus.writeData(u16, Bus.vram_base, 0x03E0);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(green, machine.rendered_frame[0][0]);
    bus.writeData(u8, Bus.dispcnt_address, 0x04);
    machine.renderAtHBlank(timing.hblank_start);
    try std.testing.expectEqual(video.decodeColor(0), machine.rendered_frame[0][0]);
}

test {
    _ = @import("arm_bios_intrwait.zig");
    _ = @import("arm_irq_return.zig");
    _ = @import("../tests/machine_execution_tests.zig");
    _ = @import("../tests/machine_timing_tests.zig");
    _ = @import("../tests/machine_display_tests.zig");
}

test "HALT advances quiet scanlines up to DMA, VCOUNT and cascaded IRQ edges" {
    const std = @import("std");
    const cases = enum { vblank_dma, vcount, cascade, fifo_dma, hblank_dma, masked, unlatched };
    for (std.enums.values(cases)) |case| {
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&.{}, @embedFile("emibios"));
        const bus = &batched.bus;
        batched.advanceClock(timing.vblank_start - 8 * timing.cycles_per_line - batched.elapsed_cycles);
        bus.power_mode = .halt;
        bus.writeData(u16, Bus.palette_base, 0x7c00);
        bus.writeData(u32, Bus.ewram_base, 0x001f);
        switch (case) {
            .vblank_dma, .hblank_dma => {
                bus.writeData(u16, Bus.dispstat_address, 1 << 3);
                bus.writeData(u32, 0x0400_00D4, Bus.ewram_base);
                bus.writeData(u32, 0x0400_00D8, Bus.palette_base);
                bus.writeData(u32, 0x0400_00DC, if (case == .vblank_dma) 0x9400_0001 else 0xA400_0001);
            },
            .vcount => {
                bus.writeData(u16, Bus.dispstat_address, (157 << 8) | (1 << 5));
                bus.writeData(u16, Bus.ie_address, 1 << 2);
            },
            .cascade => {
                bus.timers.write(u32, Timers.base, 0x0080_ff00);
                bus.timers.write(u32, Timers.base + 4, 0x00c4_fff0);
                bus.writeData(u16, Bus.ie_address, 1 << 4);
            },
            .fifo_dma => {
                bus.audio.master_enabled = true;
                bus.audio.direct_control = 0x0100;
                for (0..7) |_| bus.audio.write(u32, 0x0400_00A0, 0x1234_5678);
                bus.timers.write(u32, Timers.base, 0x0080_ff00);
                bus.writeData(u32, 0x0400_00BC, Bus.ewram_base);
                bus.writeData(u32, 0x0400_00C0, 0x0400_00A0);
                bus.writeData(u32, 0x0400_00C4, 0xb600_0004);
            },
            .masked, .unlatched => {
                bus.writeData(u16, Bus.dispstat_address, (1 << 3) | (1 << 4));
                bus.writeData(u16, Bus.ie_address, 1);
                if (case == .masked) bus.requestInterrupt(1 << 1);
            },
        }
        var reference = batched;
        var cache: BatchCache(.standard) = .{};
        cache.thumb.frame_end = timing.vblank_start;
        try std.testing.expectEqual(1, try batched.stepBatchCached(100, .standard, &cache));
        const elapsed = batched.elapsed_cycles - reference.elapsed_cycles;
        const quiet = case != .hblank_dma and case != .unlatched;
        try std.testing.expectEqual(quiet, elapsed > 2 * timing.cycles_per_line);
        while (reference.elapsed_cycles < batched.elapsed_cycles) try reference.stepTimed();
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
        try std.testing.expectEqual(reference.next_display_edge, batched.next_display_edge);
        try std.testing.expectEqual(reference.dma_cycles_pending, batched.dma_cycles_pending);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqualDeep(reference.rendered_frame, batched.rendered_frame);
    }
}

test "hardware HALT restart overlaps DMA for each final timer sample phase" {
    const std = @import("std");
    for ([_]u16{ 8, 32 }) |count| {
        var sampled: u13 = 0;
        for (0..25) |offset| {
            var machine: Machine = undefined;
            machine.initCartridge(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 });
            const bus = &machine.bus;
            bus.writeData(u32, 0x0400_00b0, Timers.base);
            bus.writeData(u32, 0x0400_00b4, Bus.iwram_base);
            bus.writeData(u32, 0x0400_00b8, 0x8100_0000 | @as(u32, count));
            bus.irq_enable = 8;
            bus.power_mode = .halt;
            const ticks = 2 * @as(u32, count) - 10 + @as(u32, @intCast(offset));
            bus.timers.write(u32, Timers.base, 0x00c0_0000 | (0x10000 - ticks));
            bus.timers.write(u16, Timers.base, 0);
            const overflow = machine.elapsed_cycles + bus.timers.cyclesUntilOverflow();
            const pc = machine.cpu.instruction_address;
            for (0..20) |_| {
                try machine.stepTimed();
                if (bus.power_mode == .running) break;
            } else return error.HaltDidNotWake;
            const last: i16 = @bitCast(std.mem.readInt(u16, bus.iwram[(count - 1) * 2 ..][0..2], .little));
            const resumed = @as(i64, @intCast(machine.elapsed_cycles)) - @as(i64, @intCast(overflow));
            // Console END minus BASE follows max(0, LAST - 2). The BIOS
            // return cost cancels, leaving the first resumed fetch boundary.
            try std.testing.expectEqual(@max(@as(i64, 3), @as(i64, last) + 1), resumed);
            try std.testing.expectEqual(pc, machine.cpu.instruction_address);
            if (last >= -4 and last <= 8) sampled |= @as(u13, 1) << @intCast(last + 4);
        }
        try std.testing.expectEqual(std.math.maxInt(u13), sampled);
    }
}

test "hardware DMA completion wakes HALT two clocks later than the timer control" {
    const std = @import("std");
    for ([_]u16{ 8, 32 }) |count| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 });
        const bus = &machine.bus;
        bus.writeData(u32, 0x0400_00b0, Timers.base);
        bus.writeData(u32, 0x0400_00b4, Bus.iwram_base);
        bus.writeData(u32, 0x0400_00b8, 0xc100_0000 | @as(u32, count));
        bus.irq_enable = 1 << 8;
        bus.power_mode = .halt;
        bus.timers.write(u32, Timers.base, 0x0080_0000);
        const pc = machine.cpu.instruction_address;
        for (0..20) |_| {
            try machine.stepTimed();
            if (bus.power_mode == .running) break;
        } else return error.HaltDidNotWake;
        const last = std.mem.readInt(u16, bus.iwram[(count - 1) * 2 ..][0..2], .little);
        const now = bus.timers.read(u16, Timers.base);
        try std.testing.expectEqual(@as(u16, 5), now -% last);
        try std.testing.expectEqual(pc, machine.cpu.instruction_address);
        try std.testing.expectEqual(@as(u16, 1 << 8), bus.irq_flags);
    }
}

test "DMA to HALTCNT before a BIOS fetch leaves the instruction queued until wake" {
    const std = @import("std");
    const words = [_]u32{ 0xE1A00000, 0xE1A00000, 0xE3A0202A, 0xE1A00000, 0xE1A00000 };
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    @memcpy(bios[0..@sizeOf(@TypeOf(words))], std.mem.asBytes(&words));
    var machine: Machine = undefined;
    machine.initBios(&.{}, &bios);
    const bus = &machine.bus;
    bus.post_boot = true;
    bus.irq_enable = 1;
    bus.requestInterrupt(1);
    bus.writeData(u16, Bus.iwram_base, 0);
    bus.writeData(u32, Dma.base, Bus.iwram_base);
    bus.writeData(u32, Dma.base + 4, 0x0400_0300);
    bus.writeData(u32, Dma.base + 8, 0x8000_0001);
    try machine.stepTimed();
    try machine.stepTimed();
    const queued = machine.cpu;
    var batched = machine;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
    try std.testing.expectEqualDeep(machine.cpu, batched.cpu);
    try std.testing.expectEqualDeep(machine.bus, batched.bus);
    try std.testing.expectEqualDeep(queued, machine.cpu);
    try std.testing.expectEqual(.halt, bus.power_mode);
    try std.testing.expectEqual(@as(u64, 7), machine.elapsed_cycles);
    try std.testing.expect(bus.post_boot);
    try machine.stepTimed();
    try std.testing.expectEqual(.running, bus.power_mode);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[2]);
}

test "BIOS HALT wake and IRQ entry match timed execution before the next device edge" {
    const std = @import("std");
    for ([_]bool{ false, true }) |near_edge| {
        var batch: Machine = undefined;
        batch.initCartridgeWithBios(&.{}, @embedFile("emibios"));
        const bus = &batch.bus;
        batch.cpu.cpsr = 0x13;
        batch.cpu.instruction_address = @import("arm_bios_intrwait.zig").resume_pc;
        batch.cpu.refillArmPipeline(bus);
        bus.power_mode = .halt;
        bus.irq_enable = 2;
        bus.irq_flags = 2;
        bus.ime_enabled = true;
        if (near_edge) batch.next_display_edge = batch.elapsed_cycles + 3;

        var reference = batch;
        const steps = try batch.stepBatch(2);
        try std.testing.expectEqual(@as(usize, if (near_edge) 1 else 2), steps);
        for (0..steps) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batch.cpu);
        try std.testing.expectEqualDeep(reference.bus, batch.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batch.elapsed_cycles);
    }
}

test "IRQ prefix replay validates mutable code, input bytes and device deadlines" {
    const std = @import("std");
    var bios = [_]u8{0} ** Bus.bios_size_bytes;
    std.mem.writeInt(u32, bios[0x18..0x1c], 0xe59ff000, .little); // LDR pc,[pc]
    std.mem.writeInt(u32, bios[0x20..0x24], Bus.iwram_base, .little);
    const rom = [_]u8{0} ** 0x100;
    var vector: Machine = undefined;
    vector.initCartridgeWithBios(&rom, &bios);
    const code = [_]u32{
        0xe5902000, // LDR r2,[r0]
        0xe2822001, // ADD r2,r2,#1
        0xe5c12001, // STRB r2,[r1,#1]
        0xe5d13001, // LDRB r3,[r1,#1] reads the preceding store
        0xe5813004, // STR r3,[r1,#4]
        0xe1c540b0, // STRH r4,[r5] acknowledges IF
        0xe25ef004, // SUBS pc,lr,#4
    };
    for (code, 0..) |word, i| std.mem.writeInt(u32, vector.bus.iwram[4 * i ..][0..4], word, .little);
    vector.cpu.registers[0] = Bus.ewram_base;
    vector.cpu.registers[1] = Bus.ewram_base + 8;
    vector.cpu.registers[4] = 2;
    vector.cpu.registers[5] = Bus.if_address;
    vector.bus.irq_enable = 2;
    vector.bus.irq_flags = 2;
    vector.bus.ime_enabled = true;
    try vector.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x18), vector.cpu.instruction_address);
    vector.bus.rtc = .{ .seconds = 59, .phase = std.math.maxInt(u24) - 4 };
    vector.bus.solar = .{ .readable = true };

    var cache: BatchCache(.standard) = .{};
    cache.irq.last_return = vector.cpu.banked.irq[1];
    var trained = vector;
    const length = try trained.stepBatchCached(32, .standard, &cache);
    try std.testing.expectEqual(code.len + 1, length);
    try std.testing.expectEqual(@as(usize, 1), cache.irq.len);
    // Force subsequent misses down the normal interpreter path.
    cache.irq.attempts = 8;
    for (0..9) |scenario| {
        var candidate = vector;
        var budget: usize = 32;
        switch (scenario) {
            0 => candidate.bus.ewram[8] = 0xdb, // unrelated byte next to a replayed byte store
            1 => candidate.bus.ewram[0] = 21, // live input
            2 => candidate.bus.iwram[4] = 4, // change ADD immediate
            3 => candidate.cpu.registers[0] += 4,
            4 => candidate.next_display_edge = trained.elapsed_cycles, // last cycle is an event
            5 => budget = 3,
            6 => candidate.bus.irq_flags |= 4,
            7 => {
                candidate.cpu.internal_cycles += 128;
                candidate.bus.cpu_internal_cycles += 128;
            },
            8 => candidate.bus.rtc.?.battery.status |= 8,
            else => unreachable,
        }
        var reference = candidate;
        // A replay miss can now interpret the entire handler in the same interval.
        var probe = candidate;
        const replayed = try cache.irq.run(&probe, budget, candidate.next_display_edge - candidate.elapsed_cycles);
        try std.testing.expectEqual(if (scenario == 0 or scenario == 7) length else 0, replayed);
        const count = try candidate.stepBatchCached(budget, .standard, &cache);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, candidate.cpu);
        try std.testing.expectEqualDeep(reference.bus, candidate.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, candidate.elapsed_cycles);
        try std.testing.expectEqual(reference.next_display_edge, candidate.next_display_edge);
    }

    // Fill the remaining slots with distinct foreground states. A later recurring
    // state can earn a slot even after those initial recordings are exhausted.
    cache.irq.attempts = 1;
    for (1..cache.irq.entries.len) |i| {
        var other = vector;
        other.cpu.registers[7] = @intCast(i);
        _ = try other.stepBatchCached(32, .standard, &cache);
    }
    try std.testing.expectEqual(cache.irq.entries.len, cache.irq.len);
    var replacement = vector;
    replacement.cpu.registers[7] = 0xff;
    cache.irq.attempts = 31;
    var hot = vector;
    try std.testing.expectEqual(length, try cache.irq.run(&hot, 32, hot.next_display_edge - hot.elapsed_cycles));
    var short = replacement;
    try std.testing.expectEqual(@as(usize, 0), try cache.irq.run(&short, 32, 1));
    try std.testing.expectEqual(@as(usize, 1), try cache.irq.run(&short, 32, 1));
    var prior = vector;
    try std.testing.expectEqual(length, try cache.irq.run(&prior, 32, prior.next_display_edge - prior.elapsed_cycles));
    try std.testing.expect(prior.bus.deferred_cycles != 0); // The failed trial preserved slot zero.
    var reference = replacement;
    for (0..length) |_| try reference.stepTimed();
    for (0..128) |_| {
        var probe = replacement;
        const n = try cache.irq.run(&probe, 32, probe.next_display_edge - probe.elapsed_cycles);
        if (probe.bus.deferred_cycles == 0) continue; // A miss or a training run.
        try std.testing.expectEqual(length, n);
        probe.bus.flushDeferred();
        try std.testing.expectEqualDeep(reference.cpu, probe.cpu);
        try std.testing.expectEqualDeep(reference.bus, probe.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, probe.elapsed_cycles);
        break;
    } else return error.ExpectedReplacementReplay;

    // A device write terminates the recording. It runs once during training and
    // remains queued after replay, so the display samples it at its live bus beat.
    vector.cpu.registers[6] = Bus.dispcnt_address;
    std.mem.writeInt(u32, vector.bus.iwram[24..28], 0xe1c640b0, .little); // STRH r4,[r6]
    cache = .{};
    cache.irq.last_return = vector.cpu.banked.irq[1];
    trained = vector;
    try std.testing.expectEqual(length, try trained.stepBatchCached(32, .standard, &cache));
    var replayed = vector;
    try std.testing.expectEqual(length - 1, try replayed.stepBatchCached(32, .standard, &cache));
    try std.testing.expectEqual(vector.bus.dispcnt, replayed.bus.dispcnt);
    try replayed.stepTimed();
    try std.testing.expectEqualDeep(trained.cpu, replayed.cpu);
    try std.testing.expectEqualDeep(trained.bus, replayed.bus);
    try std.testing.expectEqual(trained.elapsed_cycles, replayed.elapsed_cycles);

    // A GPIO load stays live even if the prefix was recorded with another solar level.
    vector.cpu.registers[6] = Bus.rom_base + 0xc4;
    vector.bus.solar.?.threshold = 1;
    std.mem.writeInt(u32, vector.bus.iwram[24..28], 0xe1d640b0, .little); // LDRH r4,[r6]
    cache = .{};
    cache.irq.last_return = vector.cpu.banked.irq[1];
    trained = vector;
    try std.testing.expectEqual(length, try trained.stepBatchCached(32, .standard, &cache));
    try std.testing.expectEqual(@as(u32, 0), trained.cpu.registers[4]);
    replayed = vector;
    replayed.bus.solar.?.count = 1;
    try std.testing.expectEqual(length - 1, try replayed.stepBatchCached(32, .standard, &cache));
    try replayed.stepTimed();
    try std.testing.expectEqual(@as(u32, 8), replayed.cpu.registers[4]);
}

test "IRQ template replays live foreground registers across different return addresses" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    const words = [_]u32{
        0xe92d_500f, // PUSH {r0-r3,r12,lr}
        0xe3a0_0007, // MOV r0,#7
        0xe280_1005, // ADD r1,r0,#5
        0xe3a0_2001, // MOV r2,#1
        0xe3a0_3009, // MOV r3,#9
        0xe3a0_c00a, // MOV r12,#10
        0xe59d_0000, // Re-read the parameterized save of r0.
    };
    for (words, 0..) |word, i| std.mem.writeInt(u32, bios[0x18 + 4 * i ..][0..4], word, .little);
    var vector: Machine = undefined;
    const rom: [64]u8 = @splat(0);
    vector.initCartridgeWithBios(&rom, &bios);
    vector.bus.irq_enable = 2;
    vector.bus.ime_enabled = true;
    vector.bus.requestInterrupt(2);
    try vector.stepTimed();
    vector.cpu.banked.irq[0] = Bus.iwram_base + 64;
    var cache: BatchCache(.standard) = .{};
    cache.irq.last_return = 0;
    var training = vector;
    try std.testing.expectEqual(@as(usize, 7), try training.stepBatchCached(16, .standard, &cache));
    try std.testing.expectEqual(@as(usize, 1), cache.irq.template_count);
    // Even at a fixed return PC, the foreground registers and flags can change.
    cache.irq.attempts = 8;
    for ([_]u32{ 32, 64 }) |seed| {
        var live = vector;
        for (&live.cpu.registers, 0..) |*reg, i| reg.* = seed + @as(u32, @intCast(i));
        live.cpu.cpsr ^= 0xa0000000;
        live.cpu.banked.irq[1] += 8;
        live.cpu.spsr[3] ^= 0x20000020;
        var reference = live;
        try std.testing.expectEqual(@as(usize, 6), try live.stepBatchCached(16, .standard, &cache));
        for (0..6) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, live.cpu);
        try std.testing.expectEqualDeep(reference.bus, live.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, live.elapsed_cycles);
    }
}

test "IRQ replay guards writable handler code and preserves live flags across branches" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0x18..0x1c], 0xe59f_f000, .little); // LDR pc,[pc]
    std.mem.writeInt(u32, bios[0x20..0x24], Bus.iwram_base, .little);
    const words = [_]u32{
        0xe14f0000, // MRS r0,SPSR
        0xe3a00001, // MOV r0,#1 overwrites the live status value
        0xe3a01002, // MOV r1,#2
        0xe00120a1, // AND r2,r1,r1,LSR #1
        0xe2103001, // ANDS r3,r0,#1 preserves carry
        0x0a000000, // BEQ skips the next instruction if Z is set
        0xe10f4000, // MRS r4,CPSR captures live C and V
        0xe2123102, // ANDS r3,r2,#0x80000000 replaces carry
        0x0a000000, // BEQ skips MOV
        0xe3a06007, // MOV r6,#7
        0xe10f5000, // MRS r5,CPSR captures the updated flags
        0xe129f000, // MSR ends the reusable prefix
    };
    var entry: Machine = undefined;
    const rom: [64]u8 = @splat(0);
    entry.initCartridgeWithBios(&rom, &bios);
    for (words, 0..) |word, i| std.mem.writeInt(u32, entry.bus.iwram[4 * i ..][0..4], word, .little);
    entry.bus.irq_enable = 2;
    entry.bus.ime_enabled = true;
    entry.bus.requestInterrupt(2);
    try entry.stepTimed();

    var cache: BatchCache(.standard) = .{};
    cache.irq.last_return = 0;
    var training = entry;
    const steps = try training.stepBatchCached(32, .standard, &cache);
    try std.testing.expectEqual(@as(usize, 11), steps);
    try std.testing.expectEqual(@as(usize, 1), cache.irq.template_count);
    for (0..17) |i| {
        var live = entry;
        live.cpu.banked.irq[1] += @intCast(4 * (i + 1));
        live.cpu.cpsr = (live.cpu.cpsr & 0x0fffffff) | (@as(u32, @intCast(i % 16)) << 28);
        live.cpu.spsr[3] = ~live.cpu.cpsr;
        if (i == 16) {
            // Changing the MOV immediate reverses the first branch on this entry.
            std.mem.writeInt(u32, live.bus.iwram[4..8], 0xe3a00000, .little);
        }
        var reference = live;
        const actual = try live.stepBatchCached(32, .standard, &cache);
        if (i < 16) try std.testing.expectEqual(steps, actual);
        for (0..actual) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, live.cpu);
        try std.testing.expectEqualDeep(reference.bus, live.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, live.elapsed_cycles);
    }
}

test "IRQ replay derives stack and register outputs from live status words" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    const words = [_]u32{
        0xe14f1000, // MRS r1,SPSR
        0xe92d0002, // PUSH {r1} before masking
        0xe3c110df, // BIC r1,r1,#0xdf
        0xe381201f, // ORR r2,r1,#0x1f
        0xe20234ff, // AND r3,r2,#0xff000000
        0xe92d000c, // PUSH {r2,r3}
        0xe10f4000, // MRS r4,CPSR
        0xe3a03000, // MOV r3,#0 after saving it
        0xe129f002, // MSR CPSR_fc,r2 ends the reusable prefix
    };
    for (words, 0..) |word, i| std.mem.writeInt(u32, bios[0x18 + 4 * i ..][0..4], word, .little);
    const rom: [64]u8 = @splat(0);
    var entry: Machine = undefined;
    entry.initCartridgeWithBios(&rom, &bios);
    entry.bus.irq_enable = 2;
    entry.bus.ime_enabled = true;
    entry.bus.requestInterrupt(2);
    try entry.stepTimed();
    entry.cpu.banked.irq[0] = Bus.iwram_base + 128;
    var cache: BatchCache(.standard) = .{};
    cache.irq.last_return = 0;
    var training = entry;
    const length = words.len - 1;
    try std.testing.expectEqual(length, try training.stepBatchCached(32, .standard, &cache));
    try std.testing.expectEqual(@as(usize, 1), cache.irq.template_count);
    for (0..16) |i| {
        var live = entry;
        live.cpu.banked.irq[1] += @intCast(4 * (i + 1));
        live.cpu.cpsr = (live.cpu.cpsr & 0x0fffffff) | (@as(u32, @intCast(i)) << 28);
        live.cpu.spsr[3] = ~live.cpu.cpsr;
        var reference = live;
        try std.testing.expectEqual(length, try live.stepBatchCached(32, .standard, &cache));
        for (0..length) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, live.cpu);
        try std.testing.expectEqualDeep(reference.bus, live.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, live.elapsed_cycles);
    }
}

test "IRQ replay updates an isolated live RAM word only while flags and dependencies match" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, bios[0x18..0x1c], 0xe12f_ff10, .little); // BX r0
    for (0..6) |scenario| {
        var rom: [32]u8 = @splat(0);
        const ops = [_]u16{
            0x6822, 0x1cd1, 0x6021, // LDR r2,[r4]; ADDS r1,r2,#3; STR r1,[r4]
            0x2100, 0x2205, // Overwrite both changing registers.
            0x6031, 0xe7fe, // STR r1,[r6]; B .
        };
        for (ops, 0..) |op, i| std.mem.writeInt(u16, rom[8 + 2 * i ..][0..2], op, .little);
        var vector: Machine = undefined;
        vector.initCartridgeWithBios(&rom, &bios);
        vector.cpu.registers[0] = Bus.rom_base + 9;
        vector.cpu.registers[4] = Bus.ewram_base;
        vector.cpu.registers[6] = Bus.ewram_base + 8;
        switch (scenario) {
            1 => vector.cpu.registers[4] += 1, // Rotated load.
            2 => vector.cpu.registers[6] += 0x40000 - 8, // Mirrored store to the live word.
            3 => std.mem.writeInt(u16, rom[14..16], 0x6032, .little), // STR r2,[r6] leaks the input.
            4 => std.mem.writeInt(u16, rom[16..18], 0x6812, .little), // LDR r2,[r2] uses a live address.
            5 => {
                std.mem.writeInt(u16, rom[10..12], 0x3203, .little); // ADDS r2,#3
                std.mem.writeInt(u16, rom[12..14], 0x6022, .little); // STR r2,[r4]
            },
            else => {},
        }
        vector.bus.irq_enable = 2;
        vector.bus.irq_flags = 2;
        vector.bus.ime_enabled = true;
        try vector.stepTimed();
        var cache: BatchCache(.standard) = .{};
        cache.irq.last_return = vector.cpu.banked.irq[1];
        var trained = vector;
        _ = try trained.stepBatchCached(8, .standard, &cache);
        try std.testing.expect(cache.irq.len != 0);
        const reusable = scenario == 0 or scenario == 5;
        try std.testing.expectEqual(reusable, cache.irq.entries[0].update != null);
        cache.irq.attempts = 8;
        for ([_]u32{ 11, 0x7ffffffe, 0xffffffff }) |initial| {
            var candidate = vector;
            std.mem.writeInt(u32, candidate.bus.ewram[0..4], initial, .little);
            var reference = candidate;
            var probe = candidate;
            const hits = try cache.irq.run(&probe, 8, candidate.next_display_edge - candidate.elapsed_cycles);
            try std.testing.expectEqual(reusable and initial == 11, hits != 0);
            const count = try candidate.stepBatchCached(8, .standard, &cache);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, candidate.cpu);
            try std.testing.expectEqualDeep(reference.bus, candidate.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, candidate.elapsed_cycles);
        }
    }
}

test "2x affine presentation samples tile detail per scanline without changing native output or OBJ priority" {
    const std = @import("std");
    var m: Machine = undefined;
    m.initCartridge(&.{});
    var samples: video.AffineFrame = .{};
    m.affine_output = &samples;
    const bus = &m.bus;
    bus.dispcnt = 0x1402; // BG2 + OBJ.
    bus.bg_enable_previous = 4;
    bus.bg_enable_ready = 4;
    bus.display_registers.write(0x0400000c, 0x0801); // Screen block 8, priority 1.
    bus.display_registers.write(0x04000020, 512);
    bus.display_registers.write(0x04000026, 512);
    for (0..64) |i| bus.vram[i] = @intCast(i + 1);
    for (1..65) |index| bus.writeData(u16, Bus.palette_base + @as(u32, @intCast(index * 2)), @intCast(index));
    // Opaque priority-0 OBJ covers x=8..15 on the first two lines.
    @memset(bus.vram[0x10020..0x10040], 0x11);
    bus.writeData(u16, Bus.palette_base + 514, 0x7c00);
    bus.writeData(u32, Bus.oam_base, 8 << 16);
    bus.writeData(u16, Bus.oam_base + 4, 1);
    m.line_oam = bus.oam;
    m.renderAtHBlank(timing.hblank_start);
    try std.testing.expect(samples.rows.isSet(0));
    try std.testing.expectEqual(video.decodeColor(1), m.rendered_frame[0][0]);
    for (samples.samples[0..], [_]u16{ 2, 9, 10 }) |*plane, color| {
        try std.testing.expectEqual(video.decodeColor(color), plane[0][0]);
        try std.testing.expectEqual(video.decodeColor(0x7c00), plane[0][8]);
    }
    // Change the reference in HBlank. The following row must use the new origin.
    bus.display_registers.write(0x04000028, 256);
    m.renderAtHBlank(timing.hblank_start + timing.cycles_per_line);
    try std.testing.expectEqual(video.decodeColor(19), samples.samples[0][1][0]);
    bus.greenswap = 1;
    m.renderAtHBlank(timing.hblank_start + 2 * timing.cycles_per_line);
    try std.testing.expect(!samples.rows.isSet(2));
}

test "Thumb RAM polls recheck a high register used as the mask" {
    const std = @import("std");
    const rom = [_]u8{
        0x29, 0x88, // LDRH r1, [r5].
        0x50, 0x46, // MOV r0, r10.
        0x08, 0x40, // ANDS r0, r1.
        0x00, 0x28, // CMP r0, #0.
        0xfa, 0xd0, // BEQ to LDRH.
        0x2a, 0x24, // MOVS r4, #42.
        0xfe, 0xe7, // B to self.
        0xc0, 0x46,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.bus.writeData(u16, Bus.iwram_base, 2);
    machine.cpu.registers[5] = Bus.iwram_base;
    machine.cpu.registers[10] = 1;
    machine.cpu.cpsr |= Cpu.thumb_bit;
    machine.cpu.pipeline = machine.bus.fetchThumbPair(Bus.rom_base);
    var reference = machine;
    var cache: BatchCache(.standard) = .{};

    for (0..2) |_| {
        const count = try machine.stepBatchCached(25, .standard, &cache);
        for (0..count) |_| try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
    try std.testing.expect(std.mem.indexOfScalar(u32, &cache.thumb.pcs, Bus.rom_base) != null);

    machine.cpu.registers[10] = 2;
    reference.cpu.registers[10] = 2;
    const count = try machine.stepBatchCached(6, .standard, &cache);
    for (0..count) |_| try reference.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[4]);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
}

test "Called Thumb display polls preserve the link, status and event boundary" {
    const std = @import("std");
    const rom = [_]u8{
        0x02, 0x48, // LDR r0, [pc, #8].
        0x01, 0x88, // LDRH r1, [r0].
        0x02, 0x20, // MOVS r0, #2 (HBlank).
        0x08, 0x40, // ANDS r0, r1.
        0x70, 0x47, // BX lr.
        0xc0, 0x46,
        0x04, 0x00, 0x00, 0x04, // DISPSTAT.
        0xff, 0xf7, 0xf6, 0xff, // BL to the helper.
        0x00, 0x28, // CMP r0, #0.
        0xfb, 0xd0, // BEQ to the call.
        0x2a, 0x24, // MOVS r4, #42.
        0xfe, 0xe7, // B to self.
        0xc0, 0x46,
        0xc0, 0x46,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const caller = Bus.rom_base + 16;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        machine.cpu.instruction_address = caller;
        machine.cpu.cpsr |= Cpu.thumb_bit;
        machine.cpu.pipeline = bus.fetchThumbPair(caller);
        var reference = machine;
        var cache: BatchCache(.standard) = .{};
        var learned = false;
        for (0..32) |_| {
            const count = try machine.stepBatchCached(105, .standard, &cache);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            learned = learned or std.mem.indexOfScalar(u32, &cache.thumb.pcs, caller) != null;
            if (machine.cpu.registers[4] == 42) break;
        } else return error.DisplayEdgeNotObserved;
        try std.testing.expect(learned);
    }
}

test "Unsigned Thumb timer compare polls stop at the threshold bus beat" {
    const std = @import("std");
    const words = [_]u16{
        0x8839, // LDRH r1, [r7].
        0x4288, // CMP r0, r1.
        0xd8fc, // BHI to LDRH.
        0x252a, // MOVS r5, #42.
        0xe7fe, // B to self.
        0x46c0,
    };
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        var machine: Machine = undefined;
        machine.initCartridge(std.mem.asBytes(&words));
        const bus = &machine.bus;
        const address = Timers.base + 12;
        bus.writeData(u16, Bus.waitcnt_address, waitcnt);
        bus.timers.write(u32, address, 0x0081_bff0);
        machine.cpu.registers[0] = 0xc000;
        machine.cpu.registers[7] = address;
        machine.cpu.cpsr |= Cpu.thumb_bit;
        machine.cpu.pipeline = bus.fetchThumbPair(Bus.rom_base);
        var reference = machine;
        var longest: usize = 0;
        for (0..64) |_| {
            const count = try machine.stepBatch(99);
            longest = @max(longest, count);
            for (0..count) |_| try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
            try std.testing.expectEqualDeep(reference.bus, machine.bus);
            try std.testing.expectEqual(reference.elapsed_cycles, machine.elapsed_cycles);
            if (machine.cpu.registers[5] == 42) break;
        } else return error.ThresholdNotObserved;
        try std.testing.expect(longest > words.len);
    }
}

test "stereo FIFO DMA timing across Thumb bus boundaries" {
    const std = @import("std");
    // Reproduce test/hardware/fifo.s from the Timer 0 start through both
    // Timer 1 reads. Branch over a NOP to keep the pipeline refill.
    const prefix = [_]u16{ 0x6001, 0x2300, 0x8003, 0x46c0, 0x46c0, 0x46c0, 0x46c0, 0x8881 };
    const suffix = [_]u16{ 0xe000, 0x46c0, 0x8882, 0xe7fe, 0xe7fe };
    inline for (.{ [_]u16{0x3401} ** 16, [_]u16{0xcaf0} }) |body| {
        const code = prefix ++ body ++ suffix;
        for (0..27) |phase| {
            var machine: Machine = undefined;
            machine.initCartridge(&.{});
            const bus = &machine.bus;
            for (code, 0..) |op, i| bus.writeData(u16, Bus.iwram_base + @as(u32, @intCast(i * 2)), op);
            machine.cpu.cpsr = 0x3f;
            machine.cpu.instruction_address = Bus.iwram_base;
            machine.cpu.refillThumbPipeline(bus);
            machine.cpu.registers[0] = Timers.base;
            machine.cpu.registers[1] = 0x810000 - 13 - @as(u32, @intCast(phase));
            machine.cpu.registers[2] = Bus.ewram_base;
            bus.writeData(u16, 0x04000084, 0x80);
            bus.writeData(u16, 0x04000082, 0x9a00);
            bus.writeData(u32, Timers.base + 4, 0x800000);
            if (phase != 0) {
                for (0..2) |i| {
                    const base = Dma.base + @as(u32, @intCast(i + 1)) * 12;
                    bus.writeData(u32, base, Bus.ewram_base);
                    bus.writeData(u32, base + 4, 0x040000a0 + @as(u32, @intCast(i * 4)));
                    bus.writeData(u32, base + 8, 0xb6400004);
                }
            }
            var batched = machine;
            const steps = prefix.len + body.len + 2;
            for (0..steps) |_| try machine.stepTimed();
            var left: usize = steps;
            while (left != 0) left -= try batched.stepBatch(left);
            try std.testing.expectEqual(machine.cpu.registers[1], batched.cpu.registers[1]);
            try std.testing.expectEqual(machine.cpu.registers[2], batched.cpu.registers[2]);
            const elapsed = machine.cpu.registers[2] -% machine.cpu.registers[1];
            const expected: u32 = if (body.len == 16)
                (if (phase == 0 or phase > 12) @as(u32, 22) else 80)
            else switch (phase) {
                0, 23...26 => 32,
                12...17 => 89,
                else => 90,
            };
            errdefer std.debug.print("body {d} phase {d}\n", .{ body.len, phase });
            try std.testing.expectEqual(expected, elapsed);
        }
    }

    // The history controls in fifostate.gba isolate a prior ADD22 trial
    // even with DMA disabled. ADD21 and ADD23 are the adjacent controls.
    const previous_code = prefix ++ [_]u16{0x3401} ** 16 ++ [_]u16{
        0xe000, 0x46c0, 0x8882, 0x2300, 0x6003, 0x46c0, 0xe7fe, 0xe7fe,
    };
    const target = Bus.iwram_base + 0x100;
    const target_code = prefix ++ [_]u16{0xcaf0} ++ suffix;
    for (21..24) |history| {
        for ([_]u2{ 1, 2, 3 }) |channels| {
            var machine: Machine = undefined;
            machine.initCartridge(&.{});
            const bus = &machine.bus;
            for (previous_code, 0..) |op, i| bus.writeData(u16, Bus.iwram_base + @as(u32, @intCast(i * 2)), op);
            for (target_code, 0..) |op, i| bus.writeData(u16, target + @as(u32, @intCast(i * 2)), op);
            machine.cpu.cpsr = 0x3f;
            machine.cpu.instruction_address = Bus.iwram_base;
            machine.cpu.refillThumbPipeline(bus);
            machine.cpu.registers[0] = Timers.base;
            machine.cpu.registers[1] = 0x810000 - 13 - @as(u32, @intCast(history));
            machine.cpu.registers[2] = Bus.ewram_base;
            bus.writeData(u16, 0x04000084, 0x80);
            bus.writeData(u16, 0x04000082, 0x9a00);
            bus.writeData(u32, Timers.base + 4, 0x800000);

            // Retire the ADD measurement, the timer stop and one idle opcode.
            for (0..prefix.len + 16 + 5) |_| try machine.stepTimed();
            try std.testing.expectEqual(history == 22, bus.timers.read(u16, Timers.base) == 0xffff);
            try std.testing.expectEqual(@as(u8, 0), bus.timers.channels[0].control);

            bus.writeData(u16, 0x04000082, 0x9a00);
            for (0..2) |i| {
                if (channels & (@as(u2, 1) << @as(u1, @intCast(i))) == 0) continue;
                const base = Dma.base + @as(u32, @intCast(i + 1)) * 12;
                bus.writeData(u32, base, Bus.ewram_base);
                bus.writeData(u32, base + 4, 0x040000a0 + @as(u32, @intCast(i * 4)));
                bus.writeData(u32, base + 8, 0xb6400004);
            }
            machine.cpu.instruction_address = target;
            machine.cpu.refillThumbPipeline(bus);
            machine.cpu.registers[1] = 0x810000 - 13 - 22;
            machine.cpu.registers[2] = Bus.ewram_base;
            var batched = machine;
            const steps = prefix.len + 3;
            for (0..steps) |_| try machine.stepTimed();
            var left: usize = steps;
            while (left != 0) left -= try batched.stepBatch(left);
            const expected: u32 = if (history == 22) 32 else if (channels == 3) 90 else 62;
            try std.testing.expectEqual(expected, machine.cpu.registers[2] -% machine.cpu.registers[1]);
            try std.testing.expectEqual(machine.cpu.registers[1], batched.cpu.registers[1]);
            try std.testing.expectEqual(machine.cpu.registers[2], batched.cpu.registers[2]);
        }
    }
}

test "hardware IRQ propagation pauses during DMA bus waits and advances on CPU internal clocks" {
    const std = @import("std");
    const start = Bus.iwram_base;
    const destination = start + 0x100;
    const prefix = [_]u32{
        0xe5801000, // STR r1,[r0] - start timer 0
        0xe1c070b0, // STRH r7,[r0] - change reload to zero
        0xe1a00000,
        0xe1a00000,
        0xe5823000, // STR r3,[r2] - enable DMA0
    };
    const Case = struct {
        body: [2]u32,
        no_dma: [10]u8,
        with_dma: [10]u8,
        first_if: [10]u8,
    };
    // December 28 hardware capture, rows 5 through 14 of irqdma.gba.
    const cases = [_]Case{
        .{
            .body = .{ 0xe1a00000, 0xe1a00000 }, // NOPs
            .no_dma = .{ 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 },
            .with_dma = @splat(7),
            .first_if = .{ 0, 0, 0, 1, 1, 2, 2, 3, 3, 4 },
        },
        .{
            .body = .{ 0xe1a00000, 0xe0070696 }, // NOP, MUL r7,r6,r6
            .no_dma = .{ 5, 5, 5, 6, 7, 8, 9, 10, 11, 12 },
            .with_dma = .{ 5, 5, 5, 6, 7, 7, 7, 7, 7, 7 },
            .first_if = .{ 0, 0, 0, 1, 1, 2, 2, 3, 3, 4 },
        },
        .{
            .body = .{ 0xe5987000, 0xe1a00000 }, // LDR r7,[r8], NOP
            .no_dma = .{ 4, 4, 4, 4, 4, 5, 6, 7, 8, 9 },
            .with_dma = .{ 4, 4, 4, 4, 4, 5, 6, 6, 6, 6 },
            .first_if = .{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1 },
        },
    };
    const DmaMode = enum { off, ram, flags };
    inline for (cases) |case| {
        const code = prefix ++ case.body ++ ([_]u32{0xe1a00000} ** 32);
        for (0..10) |phase| {
            for ([_]DmaMode{ .off, .ram, .flags }) |dma_mode| {
                var machine: Machine = undefined;
                machine.initCartridgeWithBios(&.{}, @embedFile("emibios"));
                const bus = &machine.bus;
                for (code, 0..) |op, i| bus.writeData(u32, start + @as(u32, @intCast(i * 4)), op);
                bus.writeData(u16, Bus.ie_address, 8);
                bus.writeData(u16, Bus.ime_address, 1);
                const ram_source = start + 0x180;
                bus.writeData(u16, ram_source, 0x5a5a);
                bus.writeData(u32, Dma.base, if (dma_mode == .flags) Bus.if_address else ram_source);
                bus.writeData(u32, Dma.base + 4, destination);
                machine.cpu.cpsr = 0x1f;
                machine.cpu.instruction_address = start;
                machine.cpu.refillArmPipeline(bus);
                machine.cpu.registers[0] = Timers.base;
                machine.cpu.registers[1] = 0x00c0_0000 | (0x10000 - @as(u32, @intCast(phase + 5)));
                machine.cpu.registers[2] = Dma.base + 8;
                machine.cpu.registers[3] = if (dma_mode == .off) 0 else 0x8100_0010;
                machine.cpu.registers[6] = 0x5555_5555;
                machine.cpu.registers[7] = 0;
                machine.cpu.registers[8] = Bus.ewram_base;
                for (0..40) |_| {
                    try machine.stepTimed();
                    if (machine.cpu.mode() == .irq) break;
                } else return error.IrqDidNotArrive;
                const resumed = (machine.cpu.banked.irq[1] - 4 - (start + 8)) / 4;
                const expected = if (dma_mode == .off) case.no_dma[phase] else case.with_dma[phase];
                errdefer std.debug.print("IRQ DMA tick {d} mode {s}\n", .{ phase + 5, @tagName(dma_mode) });
                try std.testing.expectEqual(@as(u32, expected), resumed);
                if (dma_mode == .flags) {
                    for (0..16) |i| {
                        const flags = std.mem.readInt(u16, bus.iwram[0x100 + i * 2 ..][0..2], .little);
                        try std.testing.expectEqual(i >= case.first_if[phase], flags & 8 != 0);
                    }
                } else if (dma_mode == .ram) {
                    for (0..16) |i| {
                        try std.testing.expectEqual(@as(u16, 0x5a5a), std.mem.readInt(u16, bus.iwram[0x100 + i * 2 ..][0..2], .little));
                    }
                }
            }
        }
    }
}
