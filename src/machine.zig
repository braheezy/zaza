const ScanlineValidRows = @import("std").StaticBitSet(video.height);
const CartridgeProfile = @import("cartridge_profile.zig").Profile;
const Cpu = @import("cpu.zig");
const Bus = @import("bus.zig");
const MatrixMemory = @import("matrix_memory.zig");
const Audio = @import("audio.zig");
const Machine = @This();
const video = @import("video.zig");
const Display = @import("display.zig").Display;
const VerticalWindows = @import("display.zig").VerticalWindows;
const timing = @import("timing.zig");
const input = @import("input.zig");
const SaveMemory = @import("save_memory.zig");
const Serial = @import("serial.zig");

cpu: Cpu,
bus: Bus,
cartridge_profile: CartridgeProfile = .standard,
elapsed_cycles: u64 = 0,
next_display_edge: u64 = timing.hblank_start,
dma_cycles_pending: u64 = 0,
rendered_frame: video.Frame = @splat(@splat(.{ .red = 0, .green = 0, .blue = 0 })),
vertical_windows: VerticalWindows = .{},
text_bg_latch: u16 = 0,
line_oam: [1024]u8 = @splat(0),
rendered_lines: usize = 0,
rendered_frame_number: ?u64 = null,
scanline_cache: ScanlineCache = .{},

const vblank_start = timing.vblank_start;

// A valid row's RGB data is already in rendered_frame. Reuse it when the live
// inputs match or the aligned text row's background VRAM revision still matches.
const ScanlineCache = struct {
    effects: Display.EffectsCache = .{},
    valid: ScanlineValidRows = .initEmpty(),
    format: @import("std").meta.Tag(Display.RowSource) = .indexed,
    source_bytes: [video.bitmap_size_bytes]u8 = undefined,
    palette: [512]u8 = @splat(0),
    aligned_text: [video.height]?Display.AlignedTextRow = @splat(null),
    tiled: @import("tiled_rows.zig") = .{},

    fn reuse(
        self: *ScanlineCache,
        line: usize,
        source: ?Display.RowSource,
        palette: *const [512]u8,
    ) bool {
        const row = source orelse {
            if (self.valid.isSet(line)) self.valid.unset(line);
            return false;
        };
        const mem = @import("std").mem;
        switch (row) {
            inline else => |bytes, format| {
                if (self.format != format) {
                    self.valid = .initEmpty();
                    self.format = format;
                }
                if (comptime format == .indexed) {
                    if (!mem.eql(u8, &self.palette, palette)) {
                        self.valid = .initEmpty();
                        self.palette = palette.*;
                    }
                }

                const row_bytes = bytes.len;
                const cached = self.source_bytes[line * row_bytes ..][0..row_bytes];
                if (self.valid.isSet(line) and (cached == bytes or mem.eql(u8, cached, bytes)))
                    return true;
                if (cached != bytes) cached.* = bytes.*;
                self.valid.set(line);
                return false;
            },
        }
    }
};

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
}

// Start directly at the cartridge entry point without running the BIOS.
pub fn initCartridge(self: *Machine, rom: []const u8) void {
    self.* = .{
        .cartridge_profile = CartridgeProfile.detect(rom),
        .cpu = .{ .instruction_address = Bus.rom_base },
        .bus = .{
            .rom = rom,
            .matrix = MatrixMemory.detect(rom),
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
    // Reproduce the BIOS setup for the banked stacks and serial port.
    self.cpu.cpsr = 0x1F; // System mode, ARM state.
    self.cpu.registers[13] = 0x0300_7F00;
    self.cpu.banked.irq[0] = 0x0300_7FA0;
    self.cpu.banked.supervisor[0] = 0x0300_7FE0;
    self.bus.serial.write(u16, Serial.rcnt_address, 0x8000);
    self.bus.post_boot = true;
}

pub fn initBios(self: *Machine, rom: []const u8, bios: *const [Bus.bios_size_bytes]u8) void {
    self.* = .{
        .cartridge_profile = CartridgeProfile.detect(rom),
        .cpu = .{},
        .bus = .{
            .rom = rom,
            .matrix = MatrixMemory.detect(rom),
            .save = .{ .kind = SaveMemory.Kind.detect(rom) },
            .bios = bios,
            .dispcnt = 0x0080,
        },
    };
    self.cpu.refillArmPipeline(&self.bus);
}

pub fn step(self: *Machine) !void {
    const internal_cycles = try self.stepCpu();
    self.bus.cpu_internal_cycles += internal_cycles;
}

fn stepCpu(self: *Machine) !u64 {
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
    const internal_before = self.cpu.internal_cycles;
    const result = self.cpu.step(&self.bus);
    self.bus.executing_bios = false;
    try result;
    self.bus.dma_bus_word = null;
    return self.cpu.internal_cycles - internal_before;
}

/// Advance the clock for one CPU instruction, IRQ entry, or halted interval.
/// Bus and internal cycles advance the shared device clock.
pub fn stepTimed(self: *Machine) !void {
    if (self.bus.power_mode == .stop) {
        if (self.bus.waitingInStop()) return;
        self.bus.power_mode = .running;
    }
    if (self.dma_cycles_pending != 0) {
        // A display-triggered DMA owns the bus before the CPU can step again.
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
            self.bus.arbitrateDma();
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
        const timer_cycles = if (self.bus.peripheral_irq_pending != 0) 1 else self.bus.timers.cyclesUntilOverflow();
        self.advanceClock(@min(display_cycles, timer_cycles, self.bus.serial.cyclesUntilCompletion()));
        return;
    }
    self.advanceClock(try self.stepInstruction(false));
}

fn stepInstruction(self: *Machine, comptime batched_arm: bool) !u64 {
    const bus_cycles_before = self.bus.bus_cycles;
    self.bus.instruction_bus_origin = bus_cycles_before;
    defer self.bus.instruction_bus_origin = null;
    const internal_cycles = if (batched_arm) blk: {
        const before = self.cpu.internal_cycles;
        try self.cpu.stepArm(&self.bus);
        self.bus.dma_bus_word = null;
        break :blk self.cpu.internal_cycles - before;
    } else try self.stepCpu();
    self.bus.instruction_bus_origin = null;
    const bus_cycles = self.bus.bus_cycles - bus_cycles_before;
    self.finishInternalCycles(internal_cycles);
    return bus_cycles + internal_cycles;
}

inline fn finishInternalCycles(self: *Machine, cycles: u64) void {
    if (cycles == 0) return;
    self.bus.cpu_internal_cycles += cycles;
    self.bus.next_fetch_nonsequential = true;
    self.bus.cartridge_prefetch.advance(cycles);
}

/// Apply a full keypad snapshot and run to the next VBlank for frontends and replay.
pub fn runFrame(self: *Machine, buttons: input.Buttons) !void {
    self.bus.setPressedButtons(buttons);
    try self.runToVBlank(timing.cycles_per_frame);
}

/// Return at the next VBlank or yield for external input when STOP suspends the LCD clock.
pub fn runToVBlank(self: *Machine, instruction_budget: usize) !void {
    self.bus.oam_latch = .dirty;
    defer self.bus.oam_latch = .untracked;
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
    var cache: BatchCache(profile) = .{};
    var remaining = instruction_budget;
    while (remaining != 0) {
        remaining -= try self.stepBatchCached(remaining, profile, &cache);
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
        arm: [8]Cpu.ArmDispatchHint = @splat(.{}),
        thumb: Cpu.PollCache = .{},
        trace: switch (profile) {
            .standard => struct {},
            .advance_wars_2_usa => @import("cartridge_profile.zig").Aw2PollTrace,
        } = .{},
    };
}

fn stepBatchCached(self: *Machine, limit: usize, comptime profile: CartridgeProfile, cache: *BatchCache(profile)) !usize {
    // Ordinary CPU execution breaks trace continuity. DMA rechecks the live inputs.
    const trace = &cache.trace;
    const next = if (profile != .standard) trace.next else null;
    if (profile != .standard) trace.next = null;
    const bus = &self.bus;
    if (bus.vblank_irq_delay != 0 or self.dma_cycles_pending != 0 or bus.power_mode != .running or bus.immediate_dma_at != null or
        bus.pending_timer_write != null or bus.peripheral_irq_pending | bus.peripheral_irq_new | bus.peripheral_irq_sync != 0)
    {
        const dma_stall = self.dma_cycles_pending != 0;
        try self.stepTimed();
        if (profile != .standard and dma_stall) {
            if (next) |phase| trace.afterDma(bus, phase);
        }
        return 1;
    }
    var interval = @min(self.next_display_edge - self.elapsed_cycles, bus.timers.cyclesUntilOverflow(), bus.serial.cyclesUntilCompletion());
    if (bus.audio.capture != null) interval = @min(interval, @as(u64, Audio.sample_period) - bus.audio.sample_phase);
    bus.batch_deadline = self.elapsed_cycles + interval;
    defer {
        bus.flushDeferred();
        bus.batch_deadline = 0;
    }
    // With no asserted IRQ, only a device deadline or a peripheral access can raise one.
    const region = bus.codeRegion(self.cpu.instruction_address) orelse return self.runBatch(limit, .generic);
    const arm = self.cpu.inArmState();
    if (bus.irqLine()) {
        if (region == .rom and arm and self.cpu.irqMasked()) return self.runBatch(limit, .arm_masked);
        return self.runBatch(limit, .generic);
    }
    return switch (region) {
        inline .ewram, .iwram, .vram => |ram| blk: {
            if (!arm) break :blk self.runBatch(limit, .{ .ram_thumb = ram });
            const page = (self.cpu.instruction_address >> 8) ^ @intFromEnum(ram);
            const hint = &cache.arm[page % cache.arm.len];
            if (ram == .vram) cache.ran_vram_arm = true;
            if (ram == .vram or (ram == .iwram and cache.ran_vram_arm))
                break :blk self.runBatchWithHint(limit, .{ .ram_arm = ram }, hint, true);
            break :blk self.runBatchWithHint(limit, .{ .ram_arm = ram }, hint, false);
        },
        .bios => if (arm) self.runBatch(limit, .bios) else self.runBatch(limit, .generic),
        .rom => blk: {
            if (arm) break :blk self.runBatch(limit, .rom);
            if (profile != .standard) {
                if (try trace.run(self, next, limit, interval)) |run| {
                    if (run.cycles > run.edge_cycles) self.advanceClock(run.cycles - run.edge_cycles);
                    if (run.edge_cycles != 0) self.advanceClock(run.edge_cycles);
                    break :blk run.instructions;
                }
            }
            if (profile.observedRead()) |address| bus.observed_read = address;
            defer if (profile.observedRead() != null) {
                bus.observed_read = null;
            };
            break :blk self.runThumbBatch(limit, interval, &cache.thumb);
        },
    };
}

// Skip stable polling iterations, then stream cartridge code up to a device event.
// The ordinary handler executes any instruction that needs the full bus.
fn runThumbBatch(self: *Machine, limit: usize, interval: u64, cache: *Cpu.PollCache) !usize {
    const bus = &self.bus;
    const code = bus.codeMapping(.rom);
    const prefix = self.cpu.runReadOnlyThumbUntil(bus, code, limit, interval, cache);
    var count = prefix.instructions;
    var edge_cycles = prefix.edge_cycles;
    var elapsed = prefix.cycles - edge_cycles;
    bus.deferred_cycles = elapsed;

    // Peripheral accesses flush earlier instructions at the actual bus beat.
    // The instruction that reaches or changes a deadline advances devices separately.
    defer {
        bus.instruction_bus_origin = null;
        self.elapsed_cycles += elapsed;
        if (edge_cycles != 0) {
            bus.flushDeferred();
            self.advanceClock(edge_cycles);
        }
    }
    if (edge_cycles != 0) return count;
    while (count < limit) {
        const run = self.cpu.runRomThumb(bus, code, limit - count, interval - elapsed);
        count += run.steps;
        elapsed += run.cycles - run.edge_cycles;
        edge_cycles = run.edge_cycles;
        bus.deferred_cycles = elapsed;
        if (edge_cycles != 0 or count == limit) break;
        const before = bus.bus_cycles;
        bus.instruction_bus_origin = before;
        const internal_before = self.cpu.internal_cycles;
        try self.cpu.stepQueuedThumb(bus);
        bus.dma_bus_word = null;
        const internal = self.cpu.internal_cycles - internal_before;
        self.finishInternalCycles(internal);

        count += 1;
        const cycles = bus.bus_cycles - before + internal;
        if (elapsed + cycles >= interval or bus.batch_deadline == 0) {
            edge_cycles = cycles;
            break;
        }
        elapsed += cycles;
        bus.deferred_cycles = elapsed;
        const region = self.cpu.instruction_address >> 24;
        if (region < 0x08 or region > 0x0D or self.cpu.inArmState()) break;
    }
    return count;
}

const BatchMode = union(enum) {
    generic,
    bios,
    arm_dispatch,
    arm_masked,
    rom,
    ram_arm: Bus.CodeRegion,
    ram_thumb: Bus.CodeRegion,
    iwram_jumps,
};

inline fn runBatch(self: *Machine, limit: usize, comptime mode: BatchMode) !usize {
    return self.runBatchWithHint(limit, mode, null, false);
}

fn runBatchWithHint(self: *Machine, limit: usize, comptime mode: BatchMode, hint: ?*Cpu.ArmDispatchHint, comptime cross_mappings: bool) !usize {
    const bus = &self.bus;
    const ram: ?Bus.CodeRegion = switch (mode) {
        .ram_arm, .ram_thumb => |region| region,
        .iwram_jumps => .iwram,
        else => null,
    };
    const code = if (ram) |region| bus.codeMapping(region) else switch (mode) {
        .bios => bus.codeMapping(.bios),
        .rom => bus.codeMapping(.rom),
        else => {},
    };
    const iwram = mode == .iwram_jumps or (mode == .ram_arm and ram == .iwram);
    const thumb = mode == .ram_thumb;
    const region = self.cpu.instruction_address >> 24;
    const arm_state = if (mode == .generic) self.cpu.inArmState() else !thumb;
    const defer_irq_access = mode == .arm_dispatch or mode == .arm_masked or mode == .generic or mode == .bios;
    if (defer_irq_access and arm_state) {
        bus.irq_access_deadline = bus.bus_cycles + bus.cpu_internal_cycles +
            (bus.batch_deadline - self.elapsed_cycles);
    }
    defer if (defer_irq_access) {
        bus.irq_access_deadline = 0;
    };
    var index: usize = 0;
    while (index < limit) {
        if (ram != null or mode == .rom or mode == .bios) {
            const before_edge = bus.batch_deadline - self.elapsed_cycles;
            const budget = before_edge -| 1;
            const run = if (mode == .bios)
                self.cpu.runBiosArm(bus, code, limit - index, budget)
            else if (thumb)
                self.cpu.runMappedThumb(bus, code, limit - index, budget)
            else if (mode == .ram_arm)
                self.cpu.runMappedArmAdaptive(bus, code, limit - index, budget, hint.?)
            else if (ram != null)
                self.cpu.runMappedArm(bus, code, limit - index, budget, mode == .iwram_jumps)
            else
                self.cpu.runRomAluSpan(bus, code, u32, limit - index, budget);
            // For mixed ROM code, amortize the next span probe across a device interval.
            if (mode == .rom and run.steps == 0) {
                return index + try self.runBatch(limit - index, .arm_dispatch);
            }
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
        }
        const cycles = try self.stepInstruction(mode != .generic and mode != .bios and !thumb);
        index += 1;
        if (self.elapsed_cycles + cycles >= bus.batch_deadline) {
            bus.flushDeferred();
            self.advanceClock(cycles);
            return index;
        }
        self.elapsed_cycles += cycles;
        bus.deferred_cycles += cycles;
        // Resample the IRQ line before the next instruction can take an exception.
        if (mode == .arm_masked and !self.cpu.irqMasked()) return index;
        // An IRQ or a return from BIOS can change which runner handles the next instruction.
        if (self.cpu.instruction_address >> 24 != region or self.cpu.inArmState() != arm_state)
            return index;
    }
    return limit;
}

fn advanceClock(self: *Machine, cycles: u64) void {
    const end = self.elapsed_cycles + cycles;
    const before_dma = self.bus.bus_cycles;
    if (end < self.next_display_edge) {
        self.bus.advanceWithinDisplayInterval(cycles);
    } else {
        const old_phase = self.bus.display_phase;
        self.next_display_edge = self.renderVisibleLines(end);
        self.bus.advanceDevices(old_phase, cycles);
    }
    self.elapsed_cycles = end;
    self.dma_cycles_pending += self.bus.bus_cycles - before_dma;
}

fn renderVisibleLines(self: *Machine, end: u64) u64 {
    const line_phase = self.elapsed_cycles % timing.cycles_per_line;
    const next_hblank = timing.cyclesUntil(line_phase, timing.hblank_start, timing.cycles_per_line);
    var edge = self.elapsed_cycles + next_hblank;
    var line_start = self.elapsed_cycles + timing.cycles_per_line - line_phase;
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
    if (self.bus.oam_latch == .dirty) self.bus.oam_latch = .clean;
}

fn renderAtHBlank(self: *Machine, edge: u64) void {
    const line: usize = @intCast((edge % timing.cycles_per_frame) / timing.cycles_per_line);
    const control = self.bus.scanlineDisplayControl();
    defer self.bus.bg_pixels_changed = false;
    // OBJ evaluation for the next line precedes OAM writes during HBlank.
    if (line == timing.lines_per_frame - 1) self.latchOam();
    if (line >= video.height) return;
    defer self.latchOam();
    if (line == 0) {
        self.rendered_lines = 0;
        self.scanline_cache.tiled.startFrame(&self.bus);
    }
    defer if (line == video.height - 1) self.scanline_cache.tiled.finishFrame(&self.bus);
    if (!self.supportsDisplayMode() or self.rendered_lines != line) return;

    // Sample the visible line before the bus applies HBlank DMA writes.
    var display = self.currentDisplay();
    display.control = control;
    if (self.bus.bg_pixels_changed) display.bg_pixel_mask = &self.bus.bg_pixel_mask;
    display.oam = &self.line_oam;
    var text_pixels: [4][video.width]u8 = undefined;
    var text_cache: Display.TextRowCache = .{
        .revision = self.bus.bg_vram_revision,
        .previous = if (self.scanline_cache.format == .indexed and
            self.scanline_cache.valid.isSet(line)) self.scanline_cache.aligned_text[line] else null,
        .pixels = self.scanline_cache.source_bytes[line * video.width ..][0..video.width],
    };
    const source = display.plainRowSource(line, &text_pixels, &self.text_bg_latch, &text_cache);
    self.scanline_cache.aligned_text[line] = text_cache.next;
    if (source != null) {
        self.scanline_cache.effects.valid.unset(line);
        self.scanline_cache.tiled.valid.unset(line);
    }
    if (!self.scanline_cache.reuse(line, source, self.bus.palette[0..512])) {
        const row = &self.rendered_frame[line];
        if (source) |plain| {
            display.renderPlainRow(row, plain);
        } else {
            const tiled = &self.scanline_cache.tiled;
            if (tiled.skip_frame or !tiled.reuse(&self.bus, display, line, &self.text_bg_latch)) {
                var lookup = self.scanline_cache.effects.begin(line);
                display.effects_row = &lookup;
                display.renderLine(line, row, &self.text_bg_latch);
                if (!tiled.skip_frame) tiled.recordLatch(line, self.text_bg_latch);
            }
        }
    }
    self.rendered_lines += 1;
    if (self.rendered_lines == video.height) {
        self.rendered_frame_number = edge / timing.cycles_per_frame;
    }
}

test "MSR can leave and reenter a register bank without losing its contents" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0xF0, 0x21, 0xE1, // MSR CPSR_c, r0 (reserved mode)
        0x07, 0xD0, 0xA0, 0xE3, // MOV sp, #7
        0x0D, 0x20, 0xA0, 0xE1, // MOV r2, sp
        0x01, 0xF0, 0x21, 0xE1, // MSR CPSR_c, r1 (back to Supervisor)
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = 0x04;
    machine.cpu.registers[1] = 0x13;
    machine.cpu.banked.supervisor[0] = 0x0300_7FE0;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x14), machine.cpu.cpsr);
    for (0..3) |_| try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.readRegister(2));
    try std.testing.expectEqual(@as(u32, 0x13), machine.cpu.cpsr);
    try std.testing.expectEqual(@as(u32, 0x0300_7FE0), machine.cpu.readRegister(13));
}

test "ARM compare with Rd set to PC restores status and continues sequentially" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0xF0, 0x5F, 0x01, // CMPEQ with Rd = PC, skipped with Z clear.
        0x00, 0xF0, 0x5F, 0xE1, // CMP with Rd = PC, restores the FIQ SPSR.
        0x08, 0x00, 0xA0, 0xE1, // MOV r0, r8
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.cpsr = 0x11;
    machine.cpu.spsr[0] = 0x2000_001F;
    machine.cpu.registers[8] = 32;
    machine.cpu.banked.fiq[0] = 64;

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x11), machine.cpu.cpsr);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x2000_001F), machine.cpu.cpsr);
    try std.testing.expectEqual(Bus.rom_base + 8, machine.cpu.instruction_address);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 32), machine.cpu.readRegister(0));
}

test "ARM word and byte swaps preserve aliased register inputs and charge one internal cycle each" {
    const std = @import("std");
    const rom = [_]u8{
        0x90, 0x00, 0x01, 0xE1, // SWP r0, r0, [r1]
        0x92, 0x10, 0x41, 0xE1, // SWPB r1, r2, [r1]
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = 0x4433_2211;
    machine.cpu.registers[1] = Bus.iwram_base + 1;
    machine.cpu.registers[2] = 0xAABB_CC99;
    machine.bus.writeData(u32, Bus.iwram_base, 0xDDCC_BBAA);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xAADD_CCBB), machine.cpu.readRegister(0));
    try std.testing.expectEqual(@as(u32, 0x4433_2211), machine.bus.readData(u32, Bus.iwram_base));
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x22), machine.cpu.readRegister(1));
    try std.testing.expectEqual(@as(u32, 0x4433_9911), machine.bus.readData(u32, Bus.iwram_base));
    try std.testing.expectEqual(@as(u64, 2), machine.cpu.internal_cycles);
}

test "ARM reads from unused memory take their lanes from the lookahead opcode" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xE5, // LDR r0, [r1]
        0x01, 0x20, 0xD1, 0xE5, // LDRB r2, [r1, #1]
        0x00, 0xFF, 0x2F, 0xE1, // First read sees this word.
        0x11, 0x22, 0x33, 0x44, // Second read sees byte lane 1 of this word.
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = 0x8000_0000;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xE12F_FF00), machine.cpu.readRegister(0));
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0x22), machine.cpu.readRegister(2));
}

test "timed cartridge branch loop raises VBlank IF even with IRQ delivery masked" {
    const std = @import("std");
    const rom = [_]u8{
        0xFE, 0xFF, 0xFF, 0xEA, // B to self (20 cycles per iteration).
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    // Seed hardware state directly so inspection does not interrupt the Game Pak burst.
    machine.bus.dispstat |= 1 << 3;
    for (0..vblank_start / 20 - 1) |_| try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, vblank_start - 20), machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u16, 0), machine.bus.irq_flags);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, vblank_start), machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u16, 9), machine.bus.dispstat);
    try std.testing.expectEqual(@as(u16, 1), machine.bus.irq_flags);
    try std.testing.expect(!machine.bus.irqLine());

    machine.bus.writeData(u16, Bus.if_address, 1);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u16, 0), machine.bus.irq_flags);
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

test "BIOS batch hands off to the Thumb cartridge runner" {
    const std = @import("std");
    var bios: [Bus.bios_size_bytes]u8 = @splat(0);
    bios[0..4].* = .{ 0x10, 0xFF, 0x2F, 0xE1 }; // BX r0.
    const rom = [_]u8{ 0x2A, 0x21, 0xFE, 0xE7, 0, 0, 0, 0 }; // MOV r1, #42; B to self.
    var batched: Machine = undefined;
    batched.initBios(&rom, &bios);
    batched.cpu.registers[0] = Bus.rom_base | 1;
    var reference = batched;

    try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(32));
    try reference.stepTimed();
    try std.testing.expectEqual(Bus.rom_base, batched.cpu.instruction_address);
    try std.testing.expect(!batched.cpu.inArmState());
    const count = try batched.stepBatch(32);
    for (0..count) |_| try reference.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), batched.cpu.registers[1]);
    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
    try std.testing.expectEqualDeep(reference.bus, batched.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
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
    batched.cpu.registers[1] = Bus.ime_address;
    batched.cpu.instruction_address = Bus.iwram_base;
    batched.cpu.refillArmPipeline(&batched.bus);
    batched.bus.irq_enable = 1;
    batched.bus.requestInterrupt(1);
    var reference = batched;
    try std.testing.expectEqual(@as(usize, 2), try batched.stepBatch(8));
    _ = try batched.stepBatch(1);
    for (0..3) |_| try reference.stepTimed();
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
    };
    for (roms, [_]u32{ Bus.ewram_base, Bus.iwram_base + 0x100 }) |rom, flag_address| {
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
            const pc = Bus.rom_base + 0x0200_0000;
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.instruction_address = pc;
            batched.cpu.pipeline = .{ bus.fetch16(pc, .nonsequential), bus.fetch16(pc + 2, .sequential) };
            var cache: BatchCache(.standard) = .{};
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
            if (flag_address >> 24 == 3) {
                for (cache.thumb.entries) |entry| {
                    if (entry.pc != 0 and entry.address == flag_address) break;
                } else return error.PollLoopNotCached;
            }
        }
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
        try std.testing.expectEqual(Bus.rom_base, cache.thumb.entries[0].pc);
        try std.testing.expectEqual(@as(u32, 0), cache.thumb.entries[0].address);
        try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, Bus.ewram_base));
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
    for ([_]u32{ 0x0001, 0x18000, 0x1C002 }) |offset| {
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
        }
    }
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
            for (0..32) |_| {
                const count = try batched.stepBatch(30);
                for (0..count) |_| try reference.stepTimed();
                try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
                try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
                try std.testing.expectEqualDeep(reference.bus, batched.bus);
                if (batched.cpu.registers[4] == 42) break;
            } else return error.DisplayEdgeNotObserved;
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
        rom[5] = 0xD0 + @as(u8, @intCast(encoding % 15));
        var batched: Machine = undefined;
        batched.initCartridge(&rom);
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
    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for ([_]u32{ 0x0800_0010, 0x0800_0011, 0x0800_0012, 0x0800_0013, 0x0800_0014, 0x0A00_0011 }) |address| {
            var batched: Machine = undefined;
            batched.initCartridge(&rom);
            batched.bus.writeData(u16, Bus.waitcnt_address, waitcnt);
            batched.cpu.cpsr |= 1 << 5;
            batched.cpu.registers[0] = address;
            batched.cpu.pipeline = batched.bus.fetchThumbPair(Bus.rom_base);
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

test "Thumb decode fault preserves timing of earlier instructions in the batch" {
    const std = @import("std");
    const rom = [_]u8{
        0x01, 0x20, // MOVS r0, #1
        0x08, 0x60, // STR r0, [r1]
        0x00, 0xB1, // Unsupported on ARM7TDMI
        0x00, 0x00,
    };
    var batched: Machine = undefined;
    batched.initCartridge(&rom);
    batched.cpu.registers[1] = Bus.ewram_base;
    const pc = Bus.rom_base + 0x0200_0000;
    batched.cpu.cpsr |= 1 << 5;
    batched.cpu.instruction_address = pc;
    batched.cpu.pipeline = .{ batched.bus.fetch16(pc, .nonsequential), batched.bus.fetch16(pc + 2, .sequential) };
    var reference = batched;
    try reference.stepTimed();
    try reference.stepTimed();
    try std.testing.expectError(error.UnsupportedInstruction, reference.stepTimed());
    try std.testing.expectError(error.UnsupportedInstruction, batched.stepBatch(16));
    try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
    try std.testing.expectEqualDeep(reference.bus, batched.bus);
    try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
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
    initial.bus.cartridge_prefetch = .{ .next_address = 0x0803_6E22, .halfword_cycles = 2, .progress = 2 };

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
        try std.testing.expect(@import("cartridge_profile.zig").aw2Loop(&declined.cpu, &declined.bus) == null);
        try std.testing.expectEqualDeep(expected.cpu, declined.cpu);
        try std.testing.expectEqualDeep(expected.bus, declined.bus);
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

test "IWRAM Game Pak byte reads preserve writeback, timing and the last data access" {
    const std = @import("std");
    const rom = [_]u8{ 0, 0x80, 0x7F, 0xFE };
    const words = [_]u32{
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
        machine.cpu.cpsr = 0x11; // FIQ banks the destinations of the first two reads.
        machine.cpu.registers[3] = Bus.rom_base;
        machine.cpu.registers[4] = 1;
        machine.cpu.registers[5] = Bus.rom_base + 2;
        for (words, 0..) |word, i| machine.bus.writeData(u32, Bus.iwram_base + @as(u32, @intCast(i * 4)), word);
        machine.cpu.instruction_address = Bus.iwram_base;
        machine.cpu.refillArmPipeline(&machine.bus);
        const cost = 2 + timing.gamePakAccessCycles(u8, .nonsequential, waitcnt, 0);
        var reference = machine;
        const short = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, cost - 1, false);
        try std.testing.expectEqual(@as(usize, 0), short.steps);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
        for (1..words.len + 1) |count| {
            try reference.stepTimed();
            var batched = machine;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), count, reference.elapsed_cycles, false);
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

test "IWRAM ARM shifts and multiplies preserve register banks, PC operands and internal cycles" {
    const words = [_]u32{
        0xE28D_8001, // ADD r8, sp, #1
        0xE1B0_911F, // MOVS r9, pc, LSL r1 (sees PC + 12)
        0xE002_0192, // MUL r2, r2, r1 (aliased destination)
        0x1008_029D, // MULNE r8, sp, r2 (banked registers, variable cycles)
        0xE004_029F, // MUL r4, pc, r2 (also sees PC + 12)
        0xE0F7_6294, // SMLALS r6, r7, r4, r2
        0xE089_A008, // ADD r10, r9, r8
        0xE1A0_CD12, // MOV r12, r2, LSL sp (banked shift count in IRQ and FIQ)
        0xE15C_0002, // CMP r12, r2 (shared r12 in IRQ, banked in FIQ)
        0xE28D_E003, // ADD lr, sp, #3
        0xE28E_D005, // ADD sp, lr, #5
    };
    const std = @import("std");
    for ([_]u32{ 0x10, 0x1F, 0x12, 0x11 }) |mode| {
        var batched: Machine = undefined;
        batched.initCartridge(&.{});
        batched.cpu.cpsr = mode;
        batched.cpu.registers[13] = 8;
        batched.cpu.banked.irq[0] = 20;
        batched.cpu.banked.fiq[5] = 32;
        batched.cpu.registers[1] = 1;
        batched.cpu.registers[2] = 0x1234_5678;
        for (words, 0..) |word, i| batched.bus.writeData(u32, Bus.iwram_base + @as(u32, @intCast(i * 4)), word);
        batched.cpu.instruction_address = Bus.iwram_base;
        batched.cpu.refillArmPipeline(&batched.bus);
        var reference = batched;
        const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), words.len, 40, false);
        try std.testing.expectEqual(words.len, run.steps);
        for (words) |_| try reference.stepTimed();
        try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
        try std.testing.expectEqual(reference.bus.cpu_internal_cycles, batched.bus.cpu_internal_cycles);
    }
}

test "IWRAM multiply and arithmetic retire the live queue within each budget" {
    const std = @import("std");
    const words = [_]u32{
        0xE002_0192, // MUL r2, r2, r1
        0xE082_3063, // ADD r3, r2, r3, RRX
        0xE004_0193, // MUL r4, r3, r1
        0xE3C4_48FF, // BIC r4, r4, #0x00FF0000
        0xE084_7467, // ADD r7, r4, r7, ROR #8
        0xE242_2001, // SUB r2, r2, #1
        0xE282_6004, // ADD r6, r2, #4
        0xE092_9003, // ADDS r9, r2, r3
        0x1084_4006, // ADDNE r4, r4, r6
        0xE28F_2000, // ADD r2, pc, #0
    };
    var initial: Machine = undefined;
    initial.initCartridge(&.{});
    initial.cpu.cpsr = 0x2000_001F; // Carry supplies bit 31 of RRX.
    initial.cpu.registers[1] = 0x10203;
    initial.cpu.registers[2] = 0xFFFF_FFE9;
    initial.cpu.registers[3] = 0x789A_BCDE;
    initial.cpu.registers[7] = 0xFFFF_FF01;
    // The third instruction is fetched across the physical IWRAM mirror.
    const start = Bus.iwram_base + @as(u32, initial.bus.iwram.len) - 8;
    for (words, 0..) |word, i| initial.bus.writeData(u32, start + @as(u32, @intCast(4 * i)), word);
    initial.cpu.instruction_address = start;
    initial.cpu.refillArmPipeline(&initial.bus);
    initial.bus.writeData(u32, start + 4, 0xE3A0_3001); // Already prefetched.

    for (1..24) |budget| {
        for (1..words.len + 1) |limit| {
            var batched = initial;
            var reference = initial;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), limit, budget, false);
            try std.testing.expect(run.steps <= limit and run.cycles <= budget);
            if (budget == 23) try std.testing.expectEqual(limit, run.steps);
            for (0..run.steps) |_| try reference.stepTimed();
            try std.testing.expectEqual(reference.elapsed_cycles, run.cycles);
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
            try std.testing.expectEqual(reference.bus.cpu_internal_cycles, batched.bus.cpu_internal_cycles);
            try std.testing.expectEqual(reference.bus.prefetch_word, batched.bus.prefetch_word);
        }
    }
}

test "IWRAM signed work RAM loads commit writeback only when the read fits" {
    const std = @import("std");
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base + 0x100 }) |base| {
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        initial.cpu.registers[3] = base;
        initial.cpu.registers[4] = 1;
        initial.bus.writeData(u8, base + 1, 0x80);
        initial.bus.writeData(u32, Bus.iwram_base, 0xE1B3_20D4); // LDRSB r2, [r3, r4]!
        initial.cpu.instruction_address = Bus.iwram_base;
        initial.cpu.refillArmPipeline(&initial.bus);
        var reference = initial;
        try reference.stepTimed();
        try std.testing.expectEqual(@as(u32, 0xFFFF_FF80), reference.cpu.registers[2]);
        try std.testing.expectEqual(base + 1, reference.cpu.registers[3]);
        for (0..2) |short| {
            var batched = initial;
            const run = batched.cpu.runMappedArm(&batched.bus, batched.bus.codeMapping(.iwram), 1, reference.elapsed_cycles - short, false);
            const expected = if (short == 0) &reference else &initial;
            try std.testing.expectEqual(@as(usize, 1) - short, run.steps);
            try std.testing.expectEqualDeep(expected.cpu, batched.cpu);
            try std.testing.expectEqual(expected.bus.bus_cycles, batched.bus.bus_cycles);
            try std.testing.expectEqual(expected.bus.iwram_data_cycles, batched.bus.iwram_data_cycles);
        }
    }
}

test "contiguous ARM register transfers match individual bus beats" {
    const std = @import("std");
    var rom: [0x20040]u8 = undefined;
    var random = std.Random.DefaultPrng.init(821);
    random.random().bytes(&rom);
    for ([_]u32{ Bus.ewram_base, Bus.iwram_base + 64, Bus.palette_base + 5, Bus.oam_base + 1020, Bus.vram_base + 0x17FFC, Bus.rom_base + 2, Bus.rom_base + 0x1FFFC }) |address| {
        for ([_]bool{ false, true }) |load| {
            var actual: Machine = undefined;
            actual.initCartridge(&rom);
            const bus = &actual.bus;
            const code = Bus.iwram_base;
            // STMIA/LDMIA r0!, {r2-r9}, as used by software block copies.
            bus.writeData(u32, code, if (load) 0xE8B0_03FC else 0xE8A0_03FC);
            actual.cpu.instruction_address = code;
            actual.cpu.refillArmPipeline(bus);
            actual.cpu.registers[0] = address;
            for (2..10) |r| actual.cpu.registers[r] = random.random().int(u32);
            random.random().bytes(&bus.palette);
            random.random().bytes(&bus.oam);
            random.random().bytes(&bus.vram);
            bus.waitcnt = 0x45B7;
            var reference = actual;
            // An arbitration point beyond the end of this instruction selects per-beat accesses.
            reference.bus.immediate_dma_at = std.math.maxInt(u64);
            try reference.cpu.step(&reference.bus);
            try actual.cpu.step(bus);
            reference.bus.immediate_dma_at = null;
            try std.testing.expectEqualDeep(reference.cpu, actual.cpu);
            try std.testing.expectEqualDeep(reference.bus, bus.*);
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

test "mapped ARM round trip redirects registers only when the refill fits" {
    const std = @import("std");
    for ([_]u32{ 0x112f_ff10, 0x11a0_f000 }) |word| { // BXNE r0, MOVNE pc, r0
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        const start = Bus.iwram_base;
        const stub = Bus.vram_base + 0x200;
        initial.bus.writeData(u32, start, word);
        initial.bus.writeData(u32, stub, 0xe1a0_f001); // MOV pc, r1
        initial.cpu.registers[0] = stub;
        initial.cpu.registers[1] = start;
        initial.cpu.instruction_address = start;
        initial.cpu.refillArmPipeline(&initial.bus);
        for (0..17) |budget| {
            var batched = initial;
            var reference = initial;
            const cost = batched.cpu.tryMappedArmRedirect(&batched.bus, batched.bus.codeMapping(.iwram), budget, .either);
            try std.testing.expectEqual(budget >= 5, cost != null);
            const cycles = cost orelse 0;
            if (cost != null) try reference.stepTimed();
            try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
            try std.testing.expectEqual(reference.elapsed_cycles, cycles);
            try std.testing.expectEqual(reference.bus.bus_cycles, batched.bus.bus_cycles);
            try std.testing.expectEqual(reference.bus.prefetch_word, batched.bus.prefetch_word);
        }
        if (word == 0x112f_ff10) {
            var thumb = initial;
            thumb.cpu.registers[0] = stub | 1;
            const before = thumb;
            try std.testing.expect(thumb.cpu.tryMappedArmRedirect(&thumb.bus, thumb.bus.codeMapping(.iwram), 40, .either) == null);
            try std.testing.expectEqualDeep(before.cpu, thumb.cpu);
            try std.testing.expectEqualDeep(before.bus, thumb.bus);
        }
        for ([_]u32{ stub, Bus.vram_base + 0x17ffc, Bus.vram_base + 0x18000 }) |target| {
            var declined = initial;
            declined.cpu.registers[0] = target;
            if (target == stub) declined.cpu.cpsr |= 1 << 30; // NE fails.
            const reference = declined;
            const cost = declined.cpu.tryMappedArmRedirect(&declined.bus, declined.bus.codeMapping(.iwram), 40, .either);
            try std.testing.expect(cost == null);
            try std.testing.expectEqualDeep(reference.cpu, declined.cpu);
            try std.testing.expectEqualDeep(reference.bus, declined.bus);
        }
    }
}

test "IWRAM BX refills an ARM target and hands a Thumb target to timed stepping" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const code = Bus.iwram_base;
    machine.bus.writeData(u32, code, 0xE12F_FF10); // BX r0
    machine.bus.writeData(u32, code + 8, 0xE12F_FF11); // BX r1
    machine.cpu.instruction_address = code;
    machine.cpu.refillArmPipeline(&machine.bus);
    machine.cpu.registers[0] = code + 10;
    machine.cpu.registers[1] = code + 17;
    var reference = machine;
    const short = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 1, 2, false);
    try std.testing.expectEqual(@as(usize, 0), short.steps);
    const branch = machine.cpu.runMappedArm(&machine.bus, machine.bus.codeMapping(.iwram), 2, 12, false);
    try std.testing.expectEqual(@as(usize, 1), branch.steps);
    try std.testing.expectEqual(@as(u64, 3), branch.cycles);
    try reference.stepTimed();
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqual(code + 8, machine.cpu.instruction_address);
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

test "timed ROM fetches use WAITCNT even with prefetch enabled" {
    const std = @import("std");
    const rom = [_]u8{
        0xFE, 0xFF, 0xFF, 0xEA, // B to self.
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 20), machine.elapsed_cycles);

    machine.bus.writeData(u16, Bus.waitcnt_address, 0x0018);
    try machine.stepTimed();
    // The register write breaks the sequence, then the branch breaks it again.
    try std.testing.expectEqual(@as(u64, 20 + 5 + 5 + 4), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 34 + 4 + 5 + 4), machine.elapsed_cycles);

    machine.bus.writeData(u16, Bus.waitcnt_address, 0x4018);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 47 + 5 + 5 + 4), machine.elapsed_cycles);
}

test "timed IWRAM store charges one data cycle and breaks the next ROM fetch" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x00, 0x81, 0xE5, // STR r0, [r1]
        0x01, 0x20, 0xA0, 0xE3, // MOV r2, #1
        0x02, 0x20, 0xA0, 0xE3, // MOV r2, #2
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = 42;
    machine.cpu.registers[1] = Bus.iwram_base;

    try machine.stepTimed();
    try std.testing.expectEqualSlices(u8, &.{ 42, 0, 0, 0 }, machine.bus.iwram[0..4]);
    try std.testing.expectEqual(@as(u64, 0), machine.cpu.internal_cycles);
    try std.testing.expectEqual(@as(u64, 6 + 1), machine.elapsed_cycles);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 7 + 8), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 15 + 6), machine.elapsed_cycles);
}

test "timed IWRAM load charges a data cycle and an internal cycle" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xE5, // LDR r0, [r1]
        0x01, 0x20, 0xA0, 0xE3, // MOV r2, #1
        0x02, 0x20, 0xA0, 0xE3, // MOV r2, #2
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = Bus.iwram_base;
    // Seed the bytes without issuing a bus transaction before the load.
    std.mem.writeInt(u32, machine.bus.iwram[0..4], 42, .little);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(u64, 1), machine.bus.iwram_data_cycles);
    try std.testing.expectEqual(@as(u64, 1), machine.cpu.internal_cycles);
    try std.testing.expectEqual(@as(u64, 6 + 1 + 1), machine.elapsed_cycles);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 8 + 8), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 16 + 6), machine.elapsed_cycles);
}

test "timed Game Pak data load pays the nonsequential data access cost" {
    const std = @import("std");
    const rom = [_]u8{ 0x00, 0x00, 0x91, 0xE5, 0, 0, 0, 0, 0, 0, 0, 0 }; // LDR r0, [r1]
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = Bus.rom_base;
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xE591_0000), machine.cpu.registers[0]);
    try std.testing.expectEqual(@as(u64, 6 + 8 + 1), machine.elapsed_cycles);
}

test "a BIOS SWI can read its literal and leaves a protected fetch word after return" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x20, 0x91, 0xE5, // LDR r2, [r1], before any BIOS fetch.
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
    // The cartridge batch must stop at SWI so the BIOS can read its own literal.
    var batched = machine;
    try std.testing.expectEqual(@as(usize, 2), try batched.stepBatch(8));
    _ = try batched.stepBatch(1);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), batched.cpu.readRegister(0));

    try std.testing.expectEqual(@as(u32, 0x0300_7F00), machine.cpu.readRegister(13));
    try machine.step();
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.readRegister(2));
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

test "fast boot starts with RCNT in the BIOS serial mode" {
    var machine: Machine = undefined;
    const bios: [Bus.bios_size_bytes]u8 = @splat(0);
    machine.initCartridgeWithBios(&.{}, &bios);
    try @import("std").testing.expectEqual(
        @as(u16, 0x8000),
        machine.bus.readData(u16, Serial.rcnt_address),
    );
}

test "cold boot executes BIOS reset code before the cartridge reads POSTFLG and the latch" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x20, 0xD1, 0xE5, // LDRB r2, [r1] (POSTFLG)
        0x00, 0x30, 0x94, 0xE5, // LDR r3, [r4] (protected BIOS)
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0..4], 0xE59F_100C, .little); // LDR r1, [pc, #12]
        std.mem.writeInt(u32, bytes[4..8], 0xE3A0_0001, .little); // MOV r0, #1
        std.mem.writeInt(u32, bytes[8..12], 0xE5C1_0000, .little); // STRB r0, [r1]
        std.mem.writeInt(u32, bytes[12..16], 0xE3A0_0302, .little); // MOV r0, #0x08000000
        std.mem.writeInt(u32, bytes[16..20], 0xE12F_FF10, .little); // BX r0
        std.mem.writeInt(u32, bytes[20..24], 0x0400_0300, .little);
        std.mem.writeInt(u32, bytes[24..28], 0xE1A0_0000, .little); // Last BIOS fetch.
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initBios(&rom, &bios);
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.instruction_address);
    try std.testing.expectEqual(@as(u8, 0), machine.bus.readData(u8, 0x0400_0300));
    for (0..5) |_| try machine.stepTimed();
    try std.testing.expectEqual(Bus.rom_base, machine.cpu.instruction_address);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 1), machine.cpu.readRegister(2));
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 0xE1A0_0000), machine.cpu.readRegister(3));
}

test "BIOS HALT wakes on a cascaded timer interrupt with IME disabled" {
    const std = @import("std");
    const rom = [_]u8{
        0x00, 0x00, 0xC1, 0xE5, // STRB r0, [r1] outside BIOS is ignored.
        0x02, 0x00, 0x00, 0xEF, // SWI
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[8..12], 0xE5C1_0000, .little); // STRB r0, [r1]
        std.mem.writeInt(u32, bytes[12..16], 0xE3A0_202A, .little); // MOV r2, #42
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initCartridgeWithBios(&rom, &bios);
    machine.cpu.registers[1] = Bus.haltcnt_address;

    try machine.stepTimed();
    try std.testing.expectEqual(.running, machine.bus.power_mode);
    try machine.stepTimed();
    try machine.stepTimed();
    try std.testing.expectEqual(.halt, machine.bus.power_mode);

    machine.bus.writeData(u16, Bus.ie_address, 1 << 4);
    machine.bus.requestInterrupt(1); // A pending VBlank cannot wake without IE.
    machine.bus.writeData(u32, 0x0400_0100, 0x0081_FFFF); // Timer 0 ticks every 64 cycles.
    machine.bus.writeData(u32, 0x0400_0104, 0x00C4_FFFE); // Timer 1 overflows on the second cascade tick.
    // Timer 0 samples the free-running divider at cycles 64 and 128.
    const bus_cycles = machine.bus.bus_cycles;

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 64), machine.elapsed_cycles);
    try std.testing.expect(!machine.bus.hasEnabledInterrupt());
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 128), machine.elapsed_cycles);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 129), machine.elapsed_cycles);
    try std.testing.expectEqual(@as(u16, 0x11), machine.bus.irq_flags);
    try std.testing.expectEqual(bus_cycles, machine.bus.bus_cycles);
    try std.testing.expectEqual(@as(u32, 12), machine.cpu.instruction_address);

    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 130), machine.elapsed_cycles);
    try std.testing.expectEqual(.halt, machine.bus.power_mode);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u64, 131), machine.elapsed_cycles);
    try std.testing.expectEqual(.running, machine.bus.power_mode);
    try std.testing.expectEqual(bus_cycles, machine.bus.bus_cycles);
    try std.testing.expectEqual(@as(u32, 12), machine.cpu.instruction_address);
    try machine.stepTimed();
    try std.testing.expectEqual(@as(u32, 42), machine.cpu.registers[2]);
    try std.testing.expectEqual(@as(u16, 0x11), machine.bus.irq_flags);
}

test "masked ARM cartridge batch samples a pending IRQ when MSR unmasks it" {
    const std = @import("std");
    const bios = [_]u8{0} ** Bus.bios_size_bytes;
    for ([_]bool{ false, true }) |acknowledge| {
        // Acknowledge IF or leave it asserted, unmask IRQs, then increment r4.
        const words = [_]u32{
            if (acknowledge) 0xE1C0_10B2 else 0xE1A0_0000, // STRH r1, [r0, #2] or NOP
            0xE121_F003, // MSR CPSR_c, r3
            0xE284_4001, // ADD r4, r4, #1
            0xE1A0_0000,
            0xE1A0_0000,
        };
        var rom: [words.len * 4]u8 = undefined;
        for (words, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &bios);
        batched.cpu.cpsr = 0x92; // IRQ mode, IRQs masked.
        batched.cpu.registers[0] = Bus.ie_address;
        batched.cpu.registers[1] = 2;
        batched.cpu.registers[3] = 0x1F; // System mode, IRQs enabled.
        batched.bus.writeData(u16, Bus.ie_address, 2);
        batched.bus.writeData(u16, Bus.ime_address, 1);
        batched.bus.requestInterrupt(2);

        var reference = batched;
        try std.testing.expectEqual(@as(usize, 2), try batched.stepBatch(5));
        try reference.stepTimed();
        try reference.stepTimed();
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqual(@as(usize, 1), try batched.stepBatch(1));
        try reference.stepTimed();
        try std.testing.expectEqual(@as(u32, @intFromBool(acknowledge)), batched.cpu.registers[4]);
        try std.testing.expectEqualDeep(reference.cpu, batched.cpu);
        try std.testing.expectEqualDeep(reference.bus, batched.bus);
        try std.testing.expectEqual(reference.elapsed_cycles, batched.elapsed_cycles);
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
    for (0..2 * offsets_per_order) |index| {
        const offset = index % offsets_per_order + 1;
        const timer_first = index >= offsets_per_order;
        const hblank_offset = offset + @as(usize, if (timer_first) 7 else 0);
        const timer_offset = offset + @as(usize, if (timer_first) 0 else 7);
        var batched: Machine = undefined;
        batched.initCartridgeWithBios(&rom, &bios);
        batched.cpu.registers[0] = 8;
        batched.cpu.registers[1] = Bus.ie_address;
        batched.cpu.registers[3] = 1;
        batched.bus.writeData(u16, Bus.ie_address, 10);
        batched.bus.writeData(u16, Bus.dispstat_address, 1 << 4);
        batched.advanceClock(timing.hblank_start - hblank_offset);
        const reload = 0x10000 - @as(u32, @intCast(timer_offset));
        batched.bus.writeData(u32, 0x0400_0100, 0x00C0_0000 | reload);
        // IME exposes the latched HBlank request before either device deadline.
        const pending_hblank = index == offsets_per_order - 1;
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

test "Machine takes a pending IRQ at a Thumb instruction boundary" {
    const std = @import("std");
    const rom = [_]u8{
        0x10, 0xFF, 0x2F, 0xE1, // BX r0
        0x2A, 0x21, 0x00, 0x00, // MOV r1, #42, then Thumb lookahead.
        0x00, 0x00, 0x00, 0x00, // ARM lookahead.
    };
    const bios = comptime blk: {
        var bytes: [Bus.bios_size_bytes]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0x18..0x1C], 0xE1A0_0000, .little);
        std.mem.writeInt(u32, bytes[0x1C..0x20], 0xE1A0_1001, .little);
        break :blk bytes;
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[0] = Bus.rom_base + 5;
    machine.bus.requestInterrupt(1);
    machine.bus.writeData(u16, Bus.ie_address, 1);
    machine.bus.writeData(u16, Bus.ime_address, 1);

    // The initial CPU IRQ mask lets BX execute despite the asserted line.
    try machine.step();
    try std.testing.expectEqual(Bus.rom_base + 4, machine.cpu.instruction_address);
    machine.cpu.cpsr &= ~@as(u32, 1 << 7);
    const interrupted_status = machine.cpu.cpsr;
    try std.testing.expectError(error.IrqNeedsBios, machine.step());
    try std.testing.expectEqual(interrupted_status, machine.cpu.cpsr);

    machine.bus.bios = &bios;
    try machine.step();
    try std.testing.expectEqual(@as(u32, 0), machine.cpu.registers[1]);
    try std.testing.expectEqual(@as(u32, 0x18), machine.cpu.instruction_address);
    try std.testing.expectEqual(@as(u32, 0xD2), machine.cpu.cpsr);
    try std.testing.expectEqual(interrupted_status, machine.cpu.spsr[3]);
    try std.testing.expectEqual(Bus.rom_base + 8, machine.cpu.banked.irq[1]);
    try std.testing.expectEqual([2]u32{ 0xE1A0_0000, 0xE1A0_1001 }, machine.cpu.pipeline.?);
    try std.testing.expect(machine.bus.irqLine());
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
        frame.* = @splat(@splat(video.decodeColor(0x7FFF)));
        return;
    }
    if (self.rendered_frame_number == self.elapsed_cycles / timing.cycles_per_frame) {
        frame.* = self.rendered_frame;
        return;
    }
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

test "Mode 0 scrolls and flips 8bpp tiles across a four-block text map" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0100);
    // BG0 uses a 512×512 map at block 4, with both scroll offsets at the wrap point.
    bus.writeData(u32, 0x0400_0008, 0xC480);
    bus.writeData(u32, 0x0400_0010, 0x01FF_01FF);
    bus.writeData(u16, Bus.vram_base + 0x3FFE, 0xFC01);
    bus.writeData(u16, Bus.vram_base + 0x37C0, 2);
    bus.writeData(u16, Bus.vram_base + 64, 1);
    bus.writeData(u16, Bus.vram_base + 128 + 7 * 8, 2);
    bus.writeData(u16, Bus.palette_base + 2, 0x03E0);
    bus.writeData(u16, Bus.palette_base + 4, 0x001F);

    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[0][0]);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][1]);
    try std.testing.expectEqual(video.decodeColor(0), frame[1][0]);
    // A two-dot mosaic repeats the sample before the scroll coordinate wraps.
    bus.writeData(u16, 0x0400_0008, 0xC4C0);
    bus.writeData(u16, 0x0400_004C, 0x0011);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[1][1]);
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

test "Mode 0 replay samples visible lines before HBlank DMA updates the backdrop" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA }); // B to self.
    const bus = &machine.bus;
    bus.writeData(u32, Bus.iwram_base, 0x03E0_001F);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.palette_base);
    bus.writeData(u32, 0x0400_00DC, 0xA240_0001);
    try machine.runFrame(0);

    var frame: video.Frame = undefined;
    try machine.snapshotFrame(&frame);
    try std.testing.expectEqual(video.decodeColor(0), frame[0][0]);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[1][0]);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[2][0]);
}

test "HBlank VRAM DMA invalidates a cached text row before the next line" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA }); // B to self.
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0100);
    bus.writeData(u16, 0x0400_0008, 31 << 8);
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.writeData(u32, Bus.vram_base, 0x1111_1111);
    bus.writeData(u32, Bus.vram_base + 4, 0x1111_1111);
    const red = video.decodeColor(0x001F);
    const green = video.decodeColor(0x03E0);
    try machine.runFrame(0); // Allow the BG enable to latch.
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[1][0]);
    try std.testing.expect(machine.scanline_cache.aligned_text[1] != null);

    // DMA3 replaces the second tile row at HBlank 0.
    bus.writeData(u32, Bus.iwram_base, 0x2222_2222);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.vram_base + 4);
    bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[0][0]);
    try std.testing.expectEqual(green, machine.rendered_frame[1][0]);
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

test "tiled rows follow wrapped OBJ tiles, palette banks, movement and HBlank DMA" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xFE, 0xFF, 0xFF, 0xEA });
    const bus = &machine.bus;
    // BG0 behind an 8bpp OBJ. With 1D mapping the bottom half of tile 1023
    // wraps through the OBJ VRAM mirror to tile 0.
    bus.writeData(u16, Bus.dispcnt_address, 0x1140);
    bus.writeData(u16, 0x0400_0008, 31 << 8);
    for (0..128) |i| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(i)) * 8, 0x0200);
    bus.writeData(u16, Bus.oam_base, 0x2000);
    bus.writeData(u16, Bus.oam_base + 4, 1023);
    bus.writeData(u32, Bus.vram_base + 0x18008, 0x1111_1111);
    bus.writeData(u16, Bus.palette_base + 0x222, 0x001F);
    bus.writeData(u16, Bus.palette_base + 0x244, 0x03E0);
    for (0..3) |_| try machine.runFrame(0);
    const red = video.decodeColor(0x001F);
    const green = video.decodeColor(0x03E0);
    try std.testing.expect(machine.scanline_cache.tiled.valid.isSet(5));
    try std.testing.expectEqual(red, machine.rendered_frame[5][0]);

    bus.writeData(u32, Bus.vram_base + 0x18008, 0x2222_2222);
    try machine.runFrame(0);
    try std.testing.expectEqual(green, machine.rendered_frame[5][0]);
    bus.writeData(u16, Bus.palette_base + 0x244, 0x001F);
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[5][0]);

    // Move the same OBJ to Y=255 so its canvas crosses line 0.
    bus.writeData(u16, Bus.oam_base, 0x20ff);
    bus.writeData(u16, Bus.oam_base + 2, 8);
    try machine.runFrame(0);
    try std.testing.expectEqual(video.decodeColor(0), machine.rendered_frame[5][0]);
    try std.testing.expectEqual(red, machine.rendered_frame[4][8]);

    bus.writeData(u32, Bus.iwram_base, 0x1111_1111);
    bus.writeData(u16, Bus.palette_base + 0x222, 0x03E0);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.vram_base + 0x18008);
    bus.writeData(u32, 0x0400_00DC, 0xA400_0001);
    try machine.runFrame(0);
    try std.testing.expectEqual(green, machine.rendered_frame[4][8]);
}

test "HBlank DMA changes latched OAM on the following evaluation" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0xfe, 0xff, 0xff, 0xea });
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x1000);
    for (0..128) |i| bus.writeData(u16, Bus.oam_base + @as(u32, @intCast(i)) * 8, 0x0200);
    bus.writeData(u16, Bus.oam_base, 0);
    @memset(bus.vram[0x10000..0x10020], 0x11);
    bus.writeData(u16, Bus.palette_base + 0x202, 0x001f);
    try machine.runFrame(0);
    try machine.runFrame(0);

    // DMA moves sprite 0 to X=8 at HBlank 0, after line 1 has latched OAM.
    bus.writeData(u16, Bus.iwram_base, 8);
    bus.writeData(u32, 0x0400_00D4, Bus.iwram_base);
    bus.writeData(u32, 0x0400_00D8, Bus.oam_base + 2);
    bus.writeData(u32, 0x0400_00DC, 0xA000_0001);
    try machine.runFrame(0);
    const red = video.decodeColor(0x001f);
    try std.testing.expectEqual(red, machine.rendered_frame[1][0]);
    try std.testing.expectEqual(video.decodeColor(0), machine.rendered_frame[2][0]);
    try std.testing.expectEqual(red, machine.rendered_frame[2][8]);

    // A host can also edit the backing memory between frame calls.
    bus.oam[2] = 16;
    try machine.runFrame(0);
    try std.testing.expectEqual(red, machine.rendered_frame[2][16]);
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

test "a Thumb VCOUNT polling loop writes palette RAM once on each VBlank" {
    const std = @import("std");
    const rom = [_]u8{
        0x14, 0xFF, 0x2F, 0xE1, // BX r4
        0,    0,    0,    0,
        0,    0,    0,    0,
        0x08, 0x78, // wait_draw: LDRB r0, [r1]
        0xA0, 0x28, // CMP r0, #160
        0xFC, 0xD2, // BHS wait_draw
        0x08, 0x78, // wait_blank: LDRB r0, [r1]
        0xA0, 0x28, // CMP r0, #160
        0xFC, 0xD3, // BLO wait_blank
        0x01, 0x33, // ADDS r3, #1
        0x13, 0x80, // STRH r3, [r2]
        0xF6, 0xE7, // B wait_draw
        0,    0,
        0,    0,
    };
    var machine: Machine = undefined;
    machine.initCartridge(&rom);
    machine.cpu.registers[1] = Bus.vcount_address;
    machine.cpu.registers[2] = Bus.palette_base;
    machine.cpu.registers[4] = Bus.rom_base + 13;
    machine.bus.writeData(u16, Bus.waitcnt_address, 0x4317);

    for (0..3) |frame| {
        try machine.runToVBlank(timing.cycles_per_frame);
        try std.testing.expectEqual(@as(u8, 160), machine.bus.vcount);
        const edge = timing.vblank_start + frame * timing.cycles_per_frame;
        try std.testing.expect(machine.elapsed_cycles >= edge);
        try std.testing.expect(machine.elapsed_cycles < edge + 32);
        // Let the polling branch observe line 160 and execute its palette store.
        for (0..16) |_| try machine.stepTimed();
        const color = std.mem.readInt(u16, machine.bus.palette[0..2], .little);
        try std.testing.expectEqual(@as(u16, @intCast(frame + 1)), color);
    }
}

test "Mode 4 selects the front and back pages and uses the live background palette" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    // The default BG2 transform maps bitmap pixels directly to the screen.
    bus.writeData(u16, Bus.palette_base, 0x7C00);
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 510, 0x03E0);
    bus.writeData(u16, Bus.palette_base + 512, 0x7FFF);
    bus.writeData(u16, Bus.vram_base, 0x0001);
    bus.writeData(u16, Bus.vram_base + 0xA000, 0xFF00);
    bus.writeData(u16, Bus.vram_base + 0xA000 + 0x95FE, 0xFF00);

    const red: video.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: video.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: video.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const white: video.Rgb = .{ .red = 255, .green = 255, .blue = 255 };
    var frame: video.Frame = undefined;
    bus.writeData(u16, Bus.dispcnt_address, 6);
    try std.testing.expectError(error.UnsupportedDisplayMode, machine.snapshotBitmap(&frame));
    bus.writeData(u16, Bus.dispcnt_address, 0x0404);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(red, frame[0][0]);
    try std.testing.expectEqual(blue, frame[0][1]);
    bus.writeData(u8, Bus.dispcnt_address, 0x14);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(blue, frame[0][0]);
    try std.testing.expectEqual(green, frame[0][1]);
    try std.testing.expectEqual(green, frame[video.height - 1][video.width - 1]);
    bus.writeData(u16, Bus.palette_base + 510, 0x801F);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(red, frame[0][1]);
    bus.writeData(u16, Bus.palette_base + 510, 0x03E0);
    bus.writeData(u16, Bus.dispcnt_address + 2, 1);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.Rgb{ .red = 0, .green = 255, .blue = 255 }, frame[0][0]);
    try std.testing.expectEqual(video.Rgb{ .red = 0, .green = 0, .blue = 0 }, frame[0][1]);
    bus.writeData(u16, Bus.dispcnt_address + 2, 0);
    bus.writeData(u16, Bus.dispcnt_address, 0x0014);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(blue, frame[0][1]);
    bus.writeData(u16, Bus.dispcnt_address, 0x0494);
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(white, frame[0][0]);
    try std.testing.expectEqual(white, frame[video.height - 1][video.width - 1]);
}

test "Mode 4 samples signed BG2 coordinates with mosaic and backdrop clipping" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0404);
    bus.writeData(u16, 0x0400_0020, 0x0100);
    bus.writeData(u16, 0x0400_0026, 0x0100);
    bus.writeData(u32, 0x0400_0028, 0x0FFF_FF00); // BG2X = -1.0.
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.writeData(u16, Bus.palette_base + 6, 0x7C00);
    bus.writeData(u16, Bus.vram_base, 0x0201);
    bus.writeData(u16, Bus.vram_base + video.width, 0x0303);

    const red: video.Rgb = .{ .red = 255, .green = 0, .blue = 0 };
    const green: video.Rgb = .{ .red = 0, .green = 255, .blue = 0 };
    const blue: video.Rgb = .{ .red = 0, .green = 0, .blue = 255 };
    const black: video.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(black, frame[0][0]);
    try std.testing.expectEqual(red, frame[0][1]);
    try std.testing.expectEqual(green, frame[0][2]);
    try std.testing.expectEqual(blue, frame[1][1]);

    bus.writeData(u16, 0x0400_000C, 1 << 6); // Enable BG2 mosaic.
    bus.writeData(u16, 0x0400_004C, 0x0011); // 2 x 2 mosaic blocks.
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(black, frame[0][1]);
    try std.testing.expectEqual(green, frame[0][2]);
    try std.testing.expectEqual(green, frame[1][3]);
}

test "Mode 2 composes two affine tilemaps with signed coordinates, scaling and overflow" {
    const std = @import("std");
    var machine: Machine = undefined;
    machine.initCartridge(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    const bus = &machine.bus;
    bus.writeData(u16, Bus.dispcnt_address, 0x0C02);
    bus.writeData(u16, 0x0400_000C, 0x0400); // BG2 map at 0x2000.
    bus.writeData(u16, 0x0400_000E, 0x0500); // BG3 map at 0x2800.
    bus.writeData(u16, 0x0400_0020, 0x0200); // Sample every second BG2 texel.
    bus.writeData(u32, 0x0400_0028, 0x0FFF_FF00); // BG2 starts at x = -1.
    bus.writeData(u16, Bus.palette_base + 2, 0x001F);
    bus.writeData(u16, Bus.palette_base + 4, 0x03E0);
    bus.vram[0x2000] = 1;
    bus.vram[0x200F] = 1;
    bus.vram[0x2800] = 2;
    bus.vram[64 + 1] = 1;
    bus.vram[64 + 7] = 1;
    @memset(bus.vram[128..136], 2);

    var frame: video.Frame = undefined;
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[0][0]); // BG2 clips.
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][1]); // BG2 wins the tie.
    try std.testing.expectEqual(video.decodeColor(0x03E0), frame[0][2]); // Transparent texel.
    bus.writeData(u16, 0x0400_000C, 0x2400); // Wrap x = -1 to 127.
    try machine.snapshotBitmap(&frame);
    try std.testing.expectEqual(video.decodeColor(0x001F), frame[0][0]);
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
