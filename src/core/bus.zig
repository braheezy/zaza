const std = @import("std");
const Bus = @This();
const video = @import("../display/video.zig");
const timing = @import("timing.zig");
const DisplayRegisters = @import("../display/registers.zig");
const SpriteTiming = @import("../display/sprite_timing.zig");
const contention = @import("../display/contention.zig");
const Audio = @import("../audio/audio.zig");
const Timers = @import("../hardware/timers.zig");
const DMA = @import("../hardware/dma.zig");
const Serial = @import("../hardware/serial.zig");
const SaveMemory = @import("../hardware/save_memory.zig");
const DebugPort = @import("../hardware/debug_port.zig");
const MatrixMemory = @import("../hardware/matrix_memory.zig");

pub const rom_base: u32 = 0x0800_0000;
pub const ewram_base: u32 = 0x0200_0000;
const ewram_size_bytes = 256 * 1024;
pub const iwram_base: u32 = 0x0300_0000;
pub const dispcnt_address: u32 = 0x0400_0000;
pub const dispstat_address: u32 = 0x0400_0004;
pub const vcount_address: u32 = dispstat_address + 2;
const vblank_status: u16 = 1 << 0;
const hblank_status: u16 = 1 << 1;
const vcount_match_status: u16 = 1 << 2;
const display_status_mask: u16 = 7;
const display_write_mask: u16 = 0xFF38;
pub const keyinput_address: u32 = 0x0400_0130;
pub const keycnt_address: u32 = keyinput_address + 2;
const keypad_irq: u14 = 1 << 12;
const keypad_irq_enable: u16 = 1 << 14;
const keypad_match_all: u16 = 1 << 15;
const keypad_control_mask: u16 = 0xC3FF;
pub const ie_address: u32 = 0x0400_0200;
pub const if_address: u32 = 0x0400_0202;
pub const waitcnt_address: u32 = 0x0400_0204;
const waitcnt_write_mask: u16 = 0x5FFF;
const waitcnt_prefetch_enable: u16 = 1 << 14;
pub const ime_address: u32 = 0x0400_0208;
const postflg_address: u32 = 0x0400_0300;
pub const haltcnt_address: u32 = 0x0400_0301;
const haltcnt_stop: u8 = 1 << 7;
pub const bios_size_bytes = 16 * 1024;
const irq_source_mask: u16 = 0x3FFF;
pub const palette_base: u32 = 0x0500_0000;
const palette_size_bytes = 1024;
pub const vram_base: u32 = 0x0600_0000;
const iwram_size_bytes = 32 * 1024;
const vram_size_bytes = 96 * 1024;
pub const oam_base: u32 = 0x0700_0000;
const oam_size_bytes = 1024;
pub const unused_high_base: u32 = 0x1000_0000;

// The caller owns both images and keeps them alive while the bus uses them.
rom: []const u8,
matrix: ?MatrixMemory = null,
debug_port: DebugPort = .{},
save: SaveMemory = .{},
serial: Serial = .{},
dma: DMA = .{},
timers: Timers = .{},
audio: Audio = .{},
sound_dma_requests: u2 = 0,
video_dma_armed: bool = false,
// Display requests remain pending until the channel can take the bus.
display_dma_requests: u4 = 0,
pressed_buttons: u10 = 0,
// Host observation for the current input sample, independent of keypad IRQs.
input_polled: bool = false,
keypad_control: u16 = 0,
// Aligned register word where an active cartridge profile inspects the next PC.
observed_read: ?u32 = null,
display_registers: DisplayRegisters = .{},
bios: ?*const [bios_size_bytes]u8 = null,
executing_bios: bool = false,
// Protected BIOS reads return the last word fetched from the BIOS.
bios_fetch_word: u32 = 0,
post_boot: bool = false,
// Running and HALT retain their original save-state byte values.
power_mode: enum(u8) { running = 0, halt = 1, stop = 2 } = .running,
ewram: [ewram_size_bytes]u8 = @splat(0),
iwram: [iwram_size_bytes]u8 = @splat(0),
palette: [palette_size_bytes]u8 = @splat(0),
vram: [vram_size_bytes]u8 = @splat(0),
bg_vram_revision: u64 = 0,
oam: [oam_size_bytes]u8 = @splat(0),
sprite_timing: SpriteTiming = .{},
// Display control storage; rendering currently uses only the mode bits.
dispcnt: u16 = 0,
bg_at_latch: ?u4 = null,
bg_pixel_mask: [video.width]u8 = @splat(0),
bg_pixels_changed: bool = false,
bg_enable_previous: u4 = 0,
bg_enable_ready: u4 = 0,
greenswap: u16 = 0,
display_phase: u64 = 0,
vblank_irq_delay: u8 = 0,
// IRQ register changes propagate through the CPU-facing line.
irq_assert_delay: u2 = 0,
// Each bit preserves an already asserted or in-flight IRQ for the corresponding
// clock after a register write deasserts the source.
irq_release_mask: u3 = 0,
// Completed CPU cycles still owed to the devices during a frame run.
deferred_cycles: u64 = 0,
// Absolute machine cycle. Zero ends a batch at the current instruction.
batch_deadline: u64 = 0,
// The same event deadline expressed in bus and CPU internal cycles.
irq_access_deadline: u64 = 0,

dispstat: u16 = vcount_match_status,
vcount: u8 = 0,
irq_enable: u16 = 0,
irq_flags: u16 = 0,
ime_enabled: bool = false,
waitcnt: u16 = 0,
bus_cycles: u64 = 0,
cpu_internal_cycles: u64 = 0,
// Earliest CPU boundary for any pending DMA request.
immediate_dma_at: ?u64 = null,
dma_active: bool = false,
// A grant can outlive the CPU bus access that started it. The frame runner
// pauses it between transfer units, with all higher-priority grants retained.
dma_grant: ?DmaGrant = null,
dma_stop_at: u64 = std.math.maxInt(u64),
// Only a CPU already halted when the grant begins can overlap its restart.
dma_halt_overlap: bool = false,
// Internal CPU clocks that can still retire during the current DMA grant.
dma_cpu_idle_until: u64 = 0,
dma_sequential: bool = false,
// Display edges serviced during a timed instruction, relative to its bus origin.
display_dma_elapsed: u64 = 0,
// Next display edge expressed in bus cycles during a timed instruction.
display_edge_at: u64 = std.math.maxInt(u64),
dma_display_sync: ?*const fn (*Bus, u64) void = null,
// Start of the timed instruction, used to sample peripherals on their MMIO bus beat.
instruction_bus_origin: ?u64 = null,
timer_elapsed: u64 = 0,
// An overflow reaches IF on the following clock and the CPU two clocks later.
peripheral_irq_pending: u14 = 0,
// DMA completion has an additional device clock before the normal IF latch.
dma_irq_pending: u4 = 0,
peripheral_irq_new: u14 = 0,
peripheral_irq_sync: u14 = 0,
pending_timer_write: ?struct { address: u32, value: u32, size: u8 } = null,
rom_fetch_cycles: u64 = 0,
cartridge_prefetch: timing.CartridgePrefetch = .{},
next_rom_data_address: ?u32 = null,
iwram_data_cycles: u64 = 0,
next_fetch_nonsequential: bool = false,
prefetch_word: u32 = 0,
// IWRAM drives independent byte lanes even while the CPU uses another bus.
iwram_bus_word: u32 = 0,
// A DMA reading unused memory can observe a CPU access after its opcode fetch.
cpu_data_latch: ?u32 = null,
// The first instruction after DMA can sample the final transfer on open bus.
dma_bus_word: ?u32 = null,
obj_vram_revision: u64 = 0,
// Track OAM writes while the frame runner owns the bus. Between public
// calls the caller can also change the backing bytes directly.
oam_latch: enum { untracked, dirty, clean } = .untracked,
e_reader: ?@import("../hardware/e_reader.zig") = null,
tilt: ?@import("../hardware/tilt.zig") = null,
gyro: ?@import("../hardware/gyro.zig") = null,
rumble: ?@import("../hardware/rumble.zig") = null,
solar: ?@import("../hardware/solar.zig") = null,
rtc: ?@import("../hardware/rtc.zig") = null,
// Indexed rows consume this flag after checking the background palette.
bg_palette_dirty: bool = true,

/// Sample BG enables for this scanline, then advance their two-line startup delay.
pub fn scanlineDisplayControl(self: *Bus) u16 {
    const enabled: u4 = @truncate(self.dispcnt >> 8);
    const visible = if (self.bg_pixels_changed) self.bg_enable_ready else self.bg_enable_ready & enabled;
    self.bg_enable_ready = self.bg_enable_previous;
    self.bg_enable_previous = self.bg_at_latch orelse enabled;
    self.bg_at_latch = null;
    return (self.dispcnt & ~@as(u16, 0x0F00)) | (@as(u16, visible) << 8);
}

fn recordBackgroundWrite(self: *Bus, value: u16) void {
    const before: u4 = @truncate(self.dispcnt >> 8);
    const after: u4 = @truncate(value >> 8);
    if (before == after) return;
    const elapsed = if (self.instruction_bus_origin) |origin| self.bus_cycles - origin else 0;
    const phase = (self.display_phase + elapsed) % timing.cycles_per_line;
    // Once the line is rendered, HBlank writes feed the next line.
    if (phase >= timing.hblank_start and (self.display_phase + self.display_dma_elapsed) % timing.cycles_per_line >= timing.hblank_start) return;
    if (phase > timing.bg_enable_latch and self.bg_at_latch == null) self.bg_at_latch = before;
    // The compositor samples the live enable bits once per four clocks.
    const drawn_cycles = phase -| timing.first_pixel_merge;
    const x = @min(video.width, std.math.divCeil(u64, drawn_cycles, timing.cycles_per_pixel) catch unreachable);
    if (!self.bg_pixels_changed) @memset(&self.bg_pixel_mask, before);
    @memset(self.bg_pixel_mask[x..], after);
    self.bg_pixels_changed = true;
}

pub fn requestInterrupt(self: *Bus, sources: u14) void {
    // A device latches its request even while IRQ delivery is disabled.
    self.irq_flags |= sources;
}

/// Inject a complete button snapshot between instructions. A set bit means pressed.
/// Bit order is A, B, Select, Start, Right, Left, Up, Down, R, L.
pub fn setPressedButtons(self: *Bus, pressed: u10) void {
    self.input_polled = false;
    const previous_match = self.keypadIrqCondition();
    self.pressed_buttons = pressed;
    if (previous_match or !self.keypadIrqCondition()) return;
    // With the system clock stopped the keypad can wake the CPU without latching IF.
    if (self.power_mode == .stop) {
        if (self.irq_enable & keypad_irq != 0) self.power_mode = .running;
        return;
    }
    self.requestInterrupt(keypad_irq);
}

fn keypadIrqCondition(self: *const Bus) bool {
    if (self.keypad_control & keypad_irq_enable == 0) return false;
    const selected: u10 = @truncate(self.keypad_control);
    if (selected == 0) return false;
    const matching = selected & self.pressed_buttons;
    if (self.keypad_control & keypad_match_all != 0) return matching == selected;
    return matching != 0;
}

fn writeKeypadControl(self: *Bus, value: u16) void {
    const previous_match = self.keypadIrqCondition();
    self.keypad_control = value & keypad_control_mask;
    // Reevaluate on configuration writes as well as on input changes.
    if (!previous_match and self.keypadIrqCondition()) self.requestInterrupt(keypad_irq);
}

pub fn flushDeferred(self: *Bus) void {
    if (self.deferred_cycles == 0) return;
    const cycles = self.deferred_cycles;
    self.deferred_cycles = 0;
    self.advanceWithinDisplayInterval(cycles);
}

/// Materialize the last timer data beat of a CPU batch at its instruction phase.
pub fn sampleBatchedTimer(self: *Bus, address: u32, timing_read: struct {
    preceding_cycles: u64,
    read_cycles: u64,
}) u16 {
    self.deferred_cycles += timing_read.preceding_cycles;
    self.flushDeferred();
    self.advanceTimers(timing_read.read_cycles);
    self.timer_elapsed = timing_read.read_cycles;
    return self.timers.read(u16, address);
}

inline fn isIrqOrWaitcnt(address: u32) bool {
    return address >= ie_address and address < ime_address + 4;
}

inline fn chargeControlAccess(self: *Bus, comptime T: type, address: u32) void {
    self.next_fetch_nonsequential = true;
    self.chargeInternalAccess(T, address);
    // IRQ register accesses before the next device event can use the live flags.
    if (address & ~@as(u32, 3) != waitcnt_address and self.batch_deadline != 0 and
        self.bus_cycles + self.cpu_internal_cycles < self.irq_access_deadline) return;
    self.syncPeripheralAccess(address, false);
}

fn syncPeripheralAccess(self: *Bus, address: u32, comptime halfword_read: bool) void {
    const region = address >> 24;
    if (region != 0x04 and region < 0x0D) return;
    self.flushDeferred();
    // LCD status and EEPROM reads can use the timed bus beat while retirement
    // checks the existing deadline.
    if (halfword_read and self.instruction_bus_origin != null and !self.dma_active and
        (address == dispstat_address or address == vcount_address or self.hasEepromAt(address)) and
        !self.readEndsBatch(address))
    {
        // The cartridge's minute IRQ has no entry in the CPU's device deadline.
        if (!self.rtcMinuteIrqEnabled()) return;
    }
    self.batch_deadline = 0;
    const origin = self.instruction_bus_origin orelse return;
    if (!Audio.contains(address) and !Timers.contains(address) and !Serial.contains(address) and
        address & ~@as(u32, 3) != dispstat_address and (address < ie_address or address > ime_address + 3)) return;
    const elapsed = self.bus_cycles - origin;
    self.advanceTimers(elapsed - self.timer_elapsed);
    self.timer_elapsed = elapsed;
}

pub fn cyclesUntilDisplayIrq(self: *const Bus, phase: u64) u64 {
    const enabled = self.dispstat >> 3 & 7;
    if (enabled == 0) return std.math.maxInt(u64);
    const frame_phase = phase % timing.cycles_per_frame;
    var next: u64 = std.math.maxInt(u64);
    if (enabled & 1 != 0) {
        next = timing.cyclesUntil(frame_phase, timing.vblank_start + 1, timing.cycles_per_frame);
    }
    if (enabled & 2 != 0) {
        next = @min(next, timing.cyclesUntil(frame_phase % timing.cycles_per_line, timing.hblank_start + 1, timing.cycles_per_line));
    }
    const compare = self.dispstat >> 8;
    if (enabled & 4 != 0 and compare < timing.lines_per_frame) {
        next = @min(next, timing.cyclesUntil(frame_phase, @as(u64, compare) * timing.cycles_per_line + 2, timing.cycles_per_frame));
    }
    return next;
}

fn displayIrqRequestsAt(self: *const Bus, phase: u64) u14 {
    const frame_phase = phase % timing.cycles_per_frame;
    const enabled: u14 = @truncate(self.dispstat >> 3 & 7);
    var requests: u14 = 0;
    if (frame_phase == timing.vblank_start + 1) requests |= 1;
    if (frame_phase % timing.cycles_per_line == timing.hblank_start + 1) requests |= 2;
    if (frame_phase == @as(u64, self.dispstat >> 8) * timing.cycles_per_line + 2) requests |= 4;
    return requests & enabled;
}

pub fn cyclesUntilVcountMatchChange(self: *const Bus) u64 {
    // The normal display deadline already stops at each line boundary.
    // Only split the following interval if the comparison actually changes.
    if (self.display_phase % timing.cycles_per_line == 0 and
        (self.dispstat & vcount_match_status != 0) != (self.vcount == self.dispstat >> 8))
    {
        return 1;
    }
    return std.math.maxInt(u64);
}

fn advanceTimers(self: *Bus, cycles: u64) void {
    if (cycles == 0) return;
    const phase = self.display_phase + self.timer_elapsed;
    if (self.dma_halt_overlap and self.power_mode == .halt) {
        self.advanceHaltedDma(cycles, phase);
        return;
    }
    const active = if (self.dma_active and self.power_mode != .halt and self.instruction_bus_origin != null)
        @min(cycles, self.dma_cpu_idle_until -| (self.instruction_bus_origin.? + self.timer_elapsed))
    else
        cycles;
    self.advanceTimerInterval(active, phase, true);
    self.advanceTimerInterval(cycles - active, phase + active, false);
}

fn advanceHaltedDma(self: *Bus, cycles: u64, phase: u64) void {
    var remaining = cycles;
    while (remaining != 0) {
        const at = phase + cycles - remaining;
        // The halted CPU's wake synchronizer and restart clock still run
        // while DMA owns the bus. After restart, fetch waits for DMA and
        // the normal CPU IRQ propagation pauses with it.
        if (self.haltWakeLine()) {
            self.advanceTimerInterval(1, at, true);
            self.power_mode = .running;
            self.advanceTimerInterval(remaining - 1, at + 1, false);
            return;
        }
        const batch = if (self.hasEnabledInterrupt() or self.irqPropagationPending() or
            self.pending_timer_write != null or self.irqControlPending()) 1 else @min(remaining, self.timers.cyclesUntilOverflow(), self.serial.cyclesUntilCompletion(), self.cyclesUntilDisplayIrq(at));
        self.advanceTimerInterval(batch, at, true);
        remaining -= batch;
    }
}

fn advanceTimerInterval(self: *Bus, cycles: u64, phase: u64, cpu_clock: bool) void {
    if (cycles == 0) return;
    // Most instructions end before any peripheral event needs dispatch.
    if (cycles < self.cyclesUntilDisplayIrq(phase) and self.pending_timer_write == null and
        !self.irqPropagationPending() and
        self.serial.remaining == 0 and cycles < self.timers.cyclesUntilOverflow() and
        (self.audio.capture == null or cycles < @as(u64, Audio.sample_period) - self.audio.sample_phase))
    {
        self.vblank_irq_delay = @intCast(self.vblank_irq_delay -| cycles);
        if (cpu_clock) self.advanceIrqControl(cycles);
        self.timers.advanceBeforeOverflow(cycles);
        if (self.audio.master_enabled) self.audio.psg.advance(cycles);
        self.audio.sample_phase +%= @truncate(cycles);
        return;
    }
    self.advanceTimerEvents(cycles, phase, cpu_clock);
}

fn advanceTimerEvents(self: *Bus, cycles: u64, phase: u64, cpu_clock: bool) void {
    var remaining = cycles;
    if (remaining != 0) {
        if (self.pending_timer_write) |write| {
            self.advanceTimersAndSerial(1, phase, cpu_clock);
            switch (write.size) {
                1 => self.timers.write(u8, write.address, @truncate(write.value)),
                2 => self.timers.write(u16, write.address, @truncate(write.value)),
                4 => self.timers.write(u32, write.address, write.value),
                else => unreachable,
            }
            self.pending_timer_write = null;
            remaining -= 1;
        }
    }
    self.advanceTimersAndSerial(remaining, phase + cycles - remaining, cpu_clock);
}

fn advanceTimersAndSerial(self: *Bus, cycles: u64, phase: u64, cpu_clock: bool) void {
    var remaining = cycles;
    while (remaining != 0) {
        const propagating = self.dma_irq_pending != 0 or self.peripheral_irq_pending != 0 or
            (cpu_clock and self.peripheral_irq_new | self.peripheral_irq_sync != 0);
        const next_display_irq = self.cyclesUntilDisplayIrq(phase + cycles - remaining);
        var batch: u64 = if (propagating) 1 else @min(remaining, self.timers.cyclesUntilOverflow(), self.serial.cyclesUntilCompletion(), next_display_irq);
        if (self.audio.capture != null) batch = @min(batch, @as(u64, Audio.sample_period) - self.audio.sample_phase);
        const fresh = self.peripheral_irq_pending & ~@as(u14, @truncate(self.irq_flags));
        if (cpu_clock) {
            self.peripheral_irq_sync = self.peripheral_irq_new;
            self.peripheral_irq_new = fresh;
        } else {
            self.peripheral_irq_new |= fresh;
        }
        self.requestInterrupt(self.peripheral_irq_pending);
        self.peripheral_irq_pending = self.timers.advance(batch) | self.serial.advance(batch) |
            (@as(u14, self.dma_irq_pending) << 8);
        self.dma_irq_pending = 0;
        self.vblank_irq_delay = @intCast(self.vblank_irq_delay -| batch);
        if (cpu_clock) self.advanceIrqControl(batch);
        if (batch == next_display_irq) {
            const requests = self.displayIrqRequestsAt(phase + cycles - remaining + batch);
            if (requests & 1 != 0 and self.irq_flags & 1 == 0) self.vblank_irq_delay = 6;
            self.peripheral_irq_pending |= requests;
        }
        if (self.audio.master_enabled) self.audio.psg.advance(batch);
        if (self.timers.overflowed != 0) {
            const requests = self.audio.clockFifos(self.timers.overflowed);
            if (requests != 0) self.queueSoundDma(requests, remaining - batch);
        }
        self.audio.sample_phase +%= @truncate(batch);
        if (self.audio.sample_phase == 0) {
            if (self.audio.capture) |capture| capture.sample(&self.audio);
        }
        remaining -= batch;
    }
}

noinline fn advanceCartridge(self: *Bus, cycles: u64) void {
    if (self.rtc) |*rtc| {
        if (rtc.advance(cycles)) self.requestInterrupt(1 << 13);
    }
    if (self.e_reader) |*scanner| if (scanner.advance(cycles)) {
        self.requestInterrupt(1 << 13);
    };
    self.save.advance(cycles);
}

fn advancePeripherals(self: *Bus, cycles: u64) void {
    // Most device intervals have neither a clock nor a pending cartridge operation.
    if (self.rtc != null or self.e_reader != null or self.save.eeprom.busy_cycles != 0 or self.save.flash.pending_erase != null)
        self.advanceCartridge(cycles);
    self.advanceTimers(cycles - self.timer_elapsed);
    self.timer_elapsed = 0;
}

fn fifoRequest(channel: DMA.Channel, index: usize) u2 {
    if (index != 1 and index != 2) return 0;
    if (channel.control & DMA.enable == 0 or channel.trigger() != .special) return 0;
    // FIFO A requests DMA1 and FIFO B requests DMA2. The DMA destination
    // register still determines where the four words are written.
    return @as(u2, 1) << @intCast(index - 1);
}

// Clock the sample immediately. The request must propagate before DMA can
// take the bus. Anchor the deadline to overflow, even inside a long access.
fn queueSoundDma(self: *Bus, requests: u2, remaining: u64) void {
    const latency = 3;
    const ready = (self.bus_cycles + self.cpu_internal_cycles + latency) -| remaining;
    const fresh = requests & ~self.sound_dma_requests;
    for (self.dma.channels[1..3], 1..3) |*channel, index| {
        const request = fifoRequest(channel.*, index) & fresh;
        if (request == 0) continue;
        self.sound_dma_requests |= request;
        channel.ready_at = ready;
        self.scheduleDma(ready);
    }
    // Long device-only intervals can span several refills. Preserve that
    // shortcut for ordinary audio, but leave HALT, completion IRQs and video
    // memory transfers to the timed arbiter, including other pending DMA
    // channels which could share or preempt this sound grant.
    if (remaining < latency or self.instruction_bus_origin != null or self.dma_active or self.dma_grant != null or self.power_mode != .running) return;
    for (self.dma.channels, 0..) |channel, index| {
        if (channel.control & DMA.enable == 0) continue;
        const display = self.display_dma_requests & (@as(u4, 1) << @intCast(index)) != 0;
        // General-purpose grants require the resumable timed arbiter.
        if (channel.trigger() == .immediate or display) return;
        if (self.sound_dma_requests & fifoRequest(channel, index) != 0) {
            const source = channel.next_source >> 24;
            const destination = channel.next_destination >> 24;
            if (channel.control & (1 << 14) != 0 or (source >= 5 and source <= 7) or (destination >= 5 and destination <= 7)) return;
        }
    }
    self.arbitrateDma();
}

// A multi-word CPU transfer exposes a new arbitration point after each
// access. Only materialize timers if the transfer crossed an overflow.
fn syncDmaBoundary(self: *Bus) void {
    if (!self.audio.master_enabled) return;
    const origin = self.instruction_bus_origin orelse return;
    const elapsed = self.bus_cycles - origin;
    // A batched timer read may already have sampled part of the deferred
    // interval. Flush that interval before charging this instruction.
    const pending = self.deferred_cycles + elapsed - self.timer_elapsed;
    if (pending < self.timers.cyclesUntilOverflow()) return;
    self.flushDeferred();
    self.advanceTimers(elapsed - self.timer_elapsed);
    self.timer_elapsed = elapsed;
    self.batch_deadline = 0;
}

// Internal CPU execution can continue while DMA owns the memory bus.
// Keep the timed instruction cursor moving until the last internal clock;
// overlapping clocks are charged only to the DMA transfer.
pub fn finishCpuInternalCycles(self: *Bus, cycles: u64) u64 {
    if (cycles == 0) return 0;
    self.syncDisplayDmaBoundary(false);
    self.syncDmaBoundary();
    if (!self.internalDmaPossible(cycles)) {
        self.cpu_internal_cycles += cycles;
        self.cartridge_prefetch.advance(cycles);
        self.next_fetch_nonsequential = true;
        return cycles;
    }

    var remaining = cycles;
    var idle: u64 = 0;
    while (remaining != 0) {
        self.syncDisplayDmaBoundary(false);
        self.syncDmaBoundary();
        const before = self.bus_cycles;
        if (self.immediate_dma_at) |ready| {
            if (ready <= before + self.cpu_internal_cycles) {
                self.dma_cpu_idle_until = before + remaining;
                self.arbitrateDma();
                self.dma_cpu_idle_until = 0;
            }
        }
        const overlap = @min(remaining, self.bus_cycles - before);
        remaining -= overlap;
        if (overlap != 0) continue;

        // Advance the same cursor used by display and timer synchronization.
        self.bus_cycles += 1;
        self.cartridge_prefetch.advance(1);
        idle += 1;
        remaining -= 1;
    }
    self.bus_cycles -= idle;
    self.cpu_internal_cycles += idle;
    if (idle != 0) self.next_fetch_nonsequential = true;
    return idle;
}

fn internalDmaPossible(self: *const Bus, cycles: u64) bool {
    if (self.immediate_dma_at) |ready| {
        if (ready < self.bus_cycles + self.cpu_internal_cycles + cycles) return true;
    }
    if (self.display_edge_at -| self.bus_cycles < cycles and self.hasDisplayDmaEnabled()) return true;
    if (self.audio.master_enabled) {
        if (self.instruction_bus_origin) |origin| {
            const pending = self.deferred_cycles + self.bus_cycles - origin - self.timer_elapsed;
            if (pending + cycles > self.timers.cyclesUntilOverflow()) return true;
        }
    }
    return false;
}

// Between display edges, only the comparison flag can change.
pub fn advanceWithinDisplayInterval(self: *Bus, cycles: u64) void {
    self.advancePeripherals(cycles);
    const at_line_start = self.display_phase % timing.cycles_per_line == 0;
    self.sprite_timing.retire(cycles);
    self.display_phase += cycles;
    if (at_line_start and cycles != 0) {
        self.dispstat &= ~vcount_match_status;
        if (self.vcount == self.dispstat >> 8) self.dispstat |= vcount_match_status;
    }
}

pub fn advanceDevices(self: *Bus, old_phase: u64, cycles: u64) void {
    if (self.display_phase != old_phase) self.sprite_timing = .{};
    self.display_phase = old_phase;
    self.advancePeripherals(cycles);
    self.sprite_timing.retire(cycles);
    const phase = (old_phase + cycles) % timing.cycles_per_frame;
    self.display_phase = phase;
    const status = self.displayStatusAt(phase);
    self.dispstat = @truncate(status);
    self.vcount = @truncate(status >> 16);
    const processed = self.display_dma_elapsed;
    self.display_dma_elapsed = 0;
    self.queueDisplayEdges((old_phase + processed) % timing.cycles_per_frame, cycles - processed);
}

fn queueDisplayEdges(self: *Bus, old_phase: u64, cycles: u64) void {
    // Detect crossed DMA boundaries even if the batch ends after the flag fell.
    const until_vblank = timing.cyclesUntil(old_phase, timing.vblank_start, timing.cycles_per_frame);
    if (cycles >= until_vblank) {
        self.display_registers.affine_bias = @splat(@splat(0));
        self.queueDisplayDma(.vblank, cycles - until_vblank, 2);
    }
    const old_line_phase = old_phase % timing.cycles_per_line;
    const until_hblank = timing.cyclesUntil(old_line_phase, timing.hblank_start, timing.cycles_per_line);
    if (cycles >= until_hblank) {
        const edge = (old_phase + until_hblank) % timing.cycles_per_frame;
        if (edge < timing.vblank_start) self.queueDisplayDma(.hblank, cycles - until_hblank, 2);
    }
    if (self.videoDmaEnabled()) self.advanceVideoDma(old_phase, cycles);
}

// DISPSTAT and VCOUNT share a word and must describe the same bus beat.
pub fn canReadStableDisplay(address: u32, cycles_left: u64) bool {
    // A Thumb status load takes at most 9 Game Pak clocks, one prefetch stop
    // clock, one I/O clock and one internal clock.
    return (address == dispstat_address or address == vcount_address) and cycles_left > 12;
}

/// Called inside a CPU run only when the entire load precedes the
/// next event. DISPSTAT and VCOUNT are constant throughout that interval.
pub fn readStableDisplay(self: *Bus, comptime T: type, address: u32) T {
    std.debug.assert(address == dispstat_address or address == vcount_address);
    self.chargeDataAccess(T, address);
    const phase = self.display_phase + @intFromBool(self.display_phase % timing.cycles_per_line == 0);
    return wordLane(T, self.displayStatusAt(phase), address);
}

/// Sample a previously verified polling operand without charging a second bus access.
pub inline fn peekPollOperand(self: *Bus, address: u32) u32 {
    if (address == vcount_address or address == dispstat_address) {
        const phase = self.display_phase + @intFromBool(self.display_phase % timing.cycles_per_line == 0);
        return wordLane(u16, self.displayStatusAt(phase), address);
    }
    std.debug.assert(address & 3 == 0);
    return std.mem.readInt(u32, self.workRamBytes(u32, address).?, .little);
}

fn displayStatusAt(self: *const Bus, phase: u64) u32 {
    const line = phase / timing.cycles_per_line;
    var status = self.dispstat & ~display_status_mask;
    if (phase >= timing.vblank_start and phase < timing.vblank_end) status |= vblank_status;
    if (phase % timing.cycles_per_line >= timing.hblank_start) status |= hblank_status;
    const compare_line = if (phase % timing.cycles_per_line == 0)
        (line + timing.lines_per_frame - 1) % timing.lines_per_frame
    else
        line;
    if (compare_line == status >> 8) status |= vcount_match_status;
    return (@as(u32, @intCast(line)) << 16) | status;
}

fn writeDisplayStatus(self: *Bus, value: u16) void {
    const previously_matching = self.dispstat & vcount_match_status != 0;
    self.dispstat = (self.dispstat & (vblank_status | hblank_status)) |
        (value & display_write_mask);
    if (self.vcount == self.dispstat >> 8) {
        self.dispstat |= vcount_match_status;
        if (!previously_matching and self.dispstat & (1 << 5) != 0) self.requestInterrupt(4);
    }
}

pub fn waitingInStop(self: *const Bus) bool {
    // The system clock is stopped. Only keypad, Game Pak and external serial IRQs can wake it.
    const wake_sources = keypad_irq | (1 << 13) | (1 << 7);
    return self.power_mode == .stop and self.irq_enable & self.irq_flags & wake_sources == 0;
}

pub fn hasEnabledInterrupt(self: *const Bus) bool {
    return self.irq_enable & self.irq_flags != 0;
}

pub fn haltWakeLine(self: *const Bus) bool {
    // A new timer IF bit reaches HALT wake one clock before it reaches the CPU IRQ line.
    const synchronizing = self.peripheral_irq_new | @as(u14, @intFromBool(self.vblank_irq_delay != 0));
    return self.irq_enable & self.irq_flags & ~@as(u16, synchronizing) != 0;
}

pub fn irqControlPending(self: *const Bus) bool {
    return self.irq_assert_delay != 0 or self.irq_release_mask != 0;
}

pub fn irqPropagationPending(self: *const Bus) bool {
    return self.dma_irq_pending != 0 or self.peripheral_irq_pending | self.peripheral_irq_new | self.peripheral_irq_sync != 0;
}

inline fn advanceIrqControl(self: *Bus, cycles: u64) void {
    if (self.irq_assert_delay != 0) self.irq_assert_delay = @intCast(self.irq_assert_delay -| cycles);
    if (self.irq_release_mask != 0) {
        self.irq_release_mask = if (cycles >= 3) 0 else self.irq_release_mask >> @as(u2, @intCast(cycles));
    }
}

fn activeIrqSources(self: *const Bus) u16 {
    return if (self.ime_enabled) self.irq_enable & self.irq_flags else 0;
}

// A register write can remove the source while the IRQ is still propagating.
// Preserve the old signal through the three clocks before its deassertion
// reaches the CPU, including a request that has just latched into IF.
fn preserveIrqRelease(self: *Bus, removed: u16) void {
    if (removed == 0) return;
    for (0..3) |offset| {
        if (offset < self.irq_assert_delay) continue;
        var synchronizing: u16 = if (offset == 0)
            self.peripheral_irq_new | self.peripheral_irq_sync
        else if (offset == 1)
            self.peripheral_irq_new
        else
            0;
        if (offset < self.vblank_irq_delay) synchronizing |= 1;
        if (removed & ~synchronizing != 0) self.irq_release_mask |= @as(u3, 1) << @as(u2, @intCast(offset));
    }
}

pub fn irqLine(self: *const Bus) bool {
    if (self.irq_release_mask & 1 != 0) return true;
    if (self.irq_assert_delay != 0) return false;
    const synchronizing = self.peripheral_irq_new | self.peripheral_irq_sync | @as(u14, @intFromBool(self.vblank_irq_delay != 0));
    return self.ime_enabled and self.irq_enable & self.irq_flags & ~@as(u16, synchronizing) != 0;
}

pub fn arbitrateDma(self: *Bus) void {
    if (self.dma_active) return;
    if (self.dma_grant != null) {
        // Untimed host reads and cheat edits may inspect a partial transfer.
        // Only the timed machine scheduler can advance its live grant.
        if (self.instruction_bus_origin == null) return;
        self.continueDmaGrant();
        if (self.dma_grant != null) return;
        _ = self.refreshDmaDeadline();
    }
    self.syncDisplayDmaBoundary(false);
    self.syncDmaBoundary();
    // Requests that mature on the release clock can immediately take the bus
    // again. Bound the sequence so pathological repeated requests still yield
    // to the instruction scheduler.
    for (0..self.dma.channels.len) |_| {
        const ready = self.immediate_dma_at orelse return;
        const now = self.bus_cycles + self.cpu_internal_cycles;
        if (now < ready) return;
        self.immediate_dma_at = null;
        var granted: u2 = 0;
        if (self.sound_dma_requests != 0) {
            var pending: u2 = 0;
            for (self.dma.channels[1..3], 1..3) |channel, index| {
                const request = self.sound_dma_requests & fifoRequest(channel, index);
                if (request == 0 or channel.ready_at <= now) continue;
                pending |= request;
                self.scheduleDma(channel.ready_at);
            }
            // FIFO writes advance timers during a CPU instruction. A request
            // raised by those writes belongs to the next arbitration boundary.
            granted = self.sound_dma_requests & ~pending;
            self.sound_dma_requests = pending;
        }
        self.runDmaRequests(null, granted);
        if (self.dma_grant != null) return;
        const release_request = self.refreshDmaDeadline();
        if (self.bus_cycles + self.cpu_internal_cycles == now or !release_request) return;
    }
}

/// A conservative bound for the grants that could interrupt a CPU access
/// before the requested frame boundary, including a register-list access.
pub fn dmaMayCrossFrame(self: *const Bus, remaining: u64) bool {
    if (self.dma_grant != null) return true;
    var cycles: u64 = 0;
    for (self.dma.channels, 0..) |channel, index| {
        if (channel.control & DMA.enable == 0) continue;
        const count: u64 = if (fifoRequest(channel, index) != 0) 4 else if (channel.latched_count != 0) channel.latched_count else if (index == 3) 0x10000 else 0x4000;
        // Allow both slow Game Pak word accesses, prefetch and grant overhead.
        cycles += 64 * count + 128;
        if (cycles >= remaining) return true;
    }
    return false;
}

// Rebuild the aggregate deadline after a grant. A request on the current
// clock can start a new takeover even if another channel is already waiting.
fn refreshDmaDeadline(self: *Bus) bool {
    self.immediate_dma_at = null;
    const now = self.bus_cycles + self.cpu_internal_cycles;
    var release_request = false;
    var valid_sound: u2 = 0;
    for (self.dma.channels, 0..) |channel, index| {
        if (channel.control & DMA.enable == 0) continue;
        const display = self.display_dma_requests & (@as(u4, 1) << @intCast(index)) != 0;
        const fifo = fifoRequest(channel, index);
        valid_sound |= fifo;
        if (channel.trigger() == .immediate or display or self.sound_dma_requests & fifo != 0) {
            self.scheduleDma(channel.ready_at);
            release_request = release_request or channel.ready_at == now;
        }
    }
    self.sound_dma_requests &= valid_sound;
    return release_request;
}

fn scheduleDma(self: *Bus, ready: u64) void {
    self.immediate_dma_at = @min(self.immediate_dma_at orelse ready, ready);
}

pub fn videoDmaEnabled(self: *const Bus) bool {
    const channel = self.dma.channels[3];
    return channel.control & DMA.enable != 0 and channel.trigger() == .special and
        channel.control & (1 << 11) == 0;
}

pub fn displayDmaChannel(self: *const Bus, index: usize) bool {
    const channel = self.dma.channels[index];
    if (channel.control & DMA.enable == 0) return false;
    return switch (channel.trigger()) {
        .vblank, .hblank => true,
        .special => index == 3 and self.videoDmaEnabled() and self.video_dma_armed,
        .immediate => false,
    };
}

fn queueDisplayDma(self: *Bus, trigger: DMA.Trigger, remaining: u64, latency: u64) void {
    const ready = (self.bus_cycles + self.cpu_internal_cycles + latency) -| remaining;
    for (&self.dma.channels, 0..) |*channel, index| {
        const bit = @as(u4, 1) << @intCast(index);
        if (self.display_dma_requests & bit != 0 or channel.trigger() != trigger or
            !self.displayDmaChannel(index)) continue;
        channel.ready_at = ready;
        self.display_dma_requests |= bit;
        self.scheduleDma(ready);
    }
}

fn advanceVideoDma(self: *Bus, old_phase: u64, cycles: u64) void {
    // Capture is armed during the preceding VBlank, then runs on lines 2–161.
    // Video capture has an additional three-clock request delay.
    var until_line = timing.cycles_per_line - old_phase % timing.cycles_per_line;
    while (until_line <= cycles and self.videoDmaEnabled()) : (until_line += timing.cycles_per_line) {
        const line = ((old_phase + until_line) % timing.cycles_per_frame) / timing.cycles_per_line;
        if (line == 162 and self.video_dma_armed) {
            self.dma.channels[3].control &= ~DMA.enable;
            self.video_dma_armed = false;
            self.display_dma_requests &= 0b0111;
        } else if (line == 163) {
            // Latch the next capture after the previous capture's stop line.
            self.video_dma_armed = true;
        } else if (line >= 2 and line < 162 and self.video_dma_armed) {
            self.queueDisplayDma(.special, cycles - until_line, 5);
        }
    }
}

pub fn runDma(self: *Bus, trigger: DMA.Trigger) void {
    self.runDmaRequests(trigger, self.sound_dma_requests);
}

pub fn hasDisplayDmaEnabled(self: *const Bus) bool {
    for (self.dma.channels) |channel| {
        if (channel.control & DMA.enable != 0 and channel.trigger() != .immediate and
            (channel.trigger() != .special or self.videoDmaEnabled())) return true;
    }
    return false;
}

// Both CPU transfers and DMA grants use the same display event cursor. The
// renderer consumes each crossed edge before its pending DMA can take the bus.
fn syncDisplayDmaBoundary(self: *Bus, force: bool) void {
    if (self.bus_cycles < self.display_edge_at) return;
    if (!force and !self.hasDisplayDmaEnabled()) return;
    const origin = self.instruction_bus_origin orelse return;
    const render = self.dma_display_sync orelse return;
    const elapsed = self.bus_cycles - origin;
    self.flushDeferred();
    self.batch_deadline = 0;
    render(self, elapsed);
    const previous = self.display_dma_elapsed;
    self.queueDisplayEdges((self.display_phase + previous) % timing.cycles_per_frame, elapsed - previous);
    self.display_dma_elapsed = elapsed;
    const phase = (self.display_phase + elapsed) % timing.cycles_per_line;
    const until = @min(timing.cycles_per_line - phase, timing.cyclesUntil(phase, timing.hblank_start, timing.cycles_per_line));
    self.display_edge_at = self.bus_cycles + until;
}

fn syncDmaGrant(self: *Bus) void {
    self.syncDisplayDmaBoundary(self.dma_stop_at != std.math.maxInt(u64));
    self.syncDmaBoundary();
}

// Bulk accesses are safe when the display cannot request DMA anywhere in the span.
inline fn canSpanBeforeDisplay(self: *const Bus, cycles: u64) bool {
    return cycles < self.display_edge_at -| self.bus_cycles or !self.hasDisplayDmaEnabled();
}

fn requestedDmaChannel(self: *Bus, index: usize, forced_trigger: ?DMA.Trigger, requests: u2) ?DMA.Channel {
    var channel = self.dma.channels[index];
    const trigger = channel.trigger();
    const bit = @as(u4, 1) << @intCast(index);
    if (channel.control & DMA.enable == 0) return null;
    if (forced_trigger) |forced| {
        if (trigger != forced) return null;
    } else if (trigger != .immediate and self.display_dma_requests & bit == 0 and
        requests & fifoRequest(channel, index) == 0) return null;
    const display = self.display_dma_requests & bit != 0;
    if (trigger == .special) {
        if (index == 3) {
            if (forced_trigger != null or !display or !self.videoDmaEnabled()) return null;
        } else {
            if (index != 1 and index != 2) return null;
            if (requests & fifoRequest(channel, index) == 0) return null;
            // Sound DMA forces four words to a fixed destination.
            channel.latched_count = 4;
            channel.control = (channel.control & ~@as(u16, 0x60)) | 0x440;
        }
    }
    if ((trigger == .immediate or display) and channel.ready_at > self.bus_cycles + self.cpu_internal_cycles) {
        self.scheduleDma(channel.ready_at);
        return null;
    }
    return channel;
}

fn syncDmaClock(self: *Bus) void {
    const origin = self.instruction_bus_origin orelse return;
    self.flushDeferred();
    const elapsed = self.bus_cycles - origin;
    self.advanceTimers(elapsed - self.timer_elapsed);
    self.timer_elapsed = elapsed;
    self.batch_deadline = 0;
}

pub const DmaProgress = struct {
    channel: DMA.Channel,
    source: u32,
    destination: u32,
    remaining: u32,
    gamepak_next: ?u32 = null,
    phase: enum { start, transfer, finish } = .start,
    started: bool = false,

    fn init(index: usize, channel: DMA.Channel) DmaProgress {
        const word = channel.control & (1 << 10) != 0;
        const mask: u32 = if (word) 3 else 1;
        return .{
            .channel = channel,
            .source = channel.next_source & ~mask,
            .destination = channel.next_destination & ~mask,
            .remaining = if (channel.latched_count != 0) channel.latched_count else if (index == 3) 0x10000 else 0x4000,
        };
    }
};

pub const DmaGrant = struct {
    forced_trigger: ?DMA.Trigger,
    requests: u2,
    next_index: u8 = 0,
    owns_bus: bool = false,
    began_halted: bool,
    executing_bios: bool,
    progress: [4]?DmaProgress = @splat(null),
};

pub fn validDmaGrant(self: *const Bus) bool {
    const grant = self.dma_grant orelse return true;
    if (self.dma_active or !grant.owns_bus or grant.next_index >= grant.progress.len or
        grant.progress[grant.next_index] == null or grant.forced_trigger != null) return false;
    for (grant.progress, 0..) |maybe, index| {
        const progress = maybe orelse continue;
        if (index > grant.next_index) return false;
        const initial = DmaProgress.init(index, progress.channel);
        if (progress.remaining > initial.remaining or
            ((progress.phase == .finish) != (progress.remaining == 0))) return false;
        const alignment: u32 = if (progress.channel.control & (1 << 10) != 0) 3 else 1;
        if (progress.source & alignment != 0 or progress.destination & alignment != 0) return false;
    }
    return true;
}

fn runDmaRequests(self: *Bus, forced_trigger: ?DMA.Trigger, requests: u2) void {
    std.debug.assert(self.dma_grant == null);
    self.dma_grant = .{
        .forced_trigger = forced_trigger,
        .requests = requests,
        .began_halted = self.power_mode == .halt and self.instruction_bus_origin != null,
        .executing_bios = self.executing_bios,
    };
    self.continueDmaGrant();
}

// Keep the grant and its preempted channels live across a frontend frame.
// The bus phase is committed by the machine before the next segment begins.
fn continueDmaGrant(self: *Bus) void {
    self.syncDmaClock();
    const grant = &self.dma_grant.?;
    const previous_bios = self.executing_bios;
    self.executing_bios = grant.executing_bios;
    self.dma_active = true;
    self.dma_halt_overlap = grant.began_halted;
    defer {
        self.dma_halt_overlap = false;
        self.dma_active = false;
        self.executing_bios = previous_bios;
    }
    const origin = self.instruction_bus_origin orelse self.bus_cycles;
    while (grant.next_index < self.dma.channels.len) : (grant.next_index += 1) {
        const index = grant.next_index;
        if (grant.progress[index] == null) {
            const channel = self.requestedDmaChannel(index, grant.forced_trigger, grant.requests) orelse continue;
            if (!grant.owns_bus) {
                self.bus_cycles += 1;
                self.cartridge_prefetch.advance(1);
                grant.owns_bus = true;
            }
            self.startDmaChannel(index, channel);
        }
        if (!self.continueDmaChannel(index, origin)) {
            self.syncDmaGrant();
            self.syncDmaClock();
            _ = self.refreshDmaDeadline();
            return;
        }
    }
    if (grant.owns_bus) {
        if (grant.began_halted) self.syncDmaClock();
        if (!grant.began_halted or self.power_mode != .running) {
            self.bus_cycles += 1;
            self.cartridge_prefetch.advance(1);
        }
        self.syncDmaGrant();
        self.syncDmaClock();
    }
    self.dma_grant = null;
}

fn startDmaChannel(self: *Bus, index: usize, channel: DMA.Channel) void {
    self.display_dma_requests &= ~(@as(u4, 1) << @intCast(index));
    if (channel.trigger() == .immediate or channel.control & (1 << 9) == 0) {
        self.dma.channels[index].control &= ~DMA.enable;
        if (index == 3) self.video_dma_armed = false;
    }
    self.dma_grant.?.progress[index] = DmaProgress.init(index, channel);
}

fn continueDmaChannel(self: *Bus, index: usize, origin: u64) bool {
    const progress = &self.dma_grant.?.progress[index].?;
    if (progress.phase != .finish) {
        const complete = if (progress.channel.control & (1 << 10) == 0)
            self.transferDmaProgress(u16, index, progress, true, origin)
        else
            self.transferDmaProgress(u32, index, progress, true, origin);
        if (!complete) return false;
        progress.phase = .finish;
        if (progress.channel.control & (1 << 14) != 0) {
            if (self.instruction_bus_origin != null) {
                self.syncDmaClock();
                self.dma_irq_pending |= @as(u4, 1) << @intCast(index);
            } else {
                self.requestInterrupt(@as(u14, 1) << @intCast(8 + index));
            }
        }
    }
    if (self.preemptDma(index, origin) == .paused) return false;
    self.dma_grant.?.progress[index] = null;
    return true;
}

const DmaPreemption = enum { none, interrupted, paused };

// Nested grants strictly decrease the channel index, bounding depth at four.
// Resume an interrupted higher-priority channel before granting a new request.
fn preemptDma(self: *Bus, active: usize, origin: u64) DmaPreemption {
    self.syncDmaGrant();
    var interrupted = false;
    for (0..active) |index| {
        if (self.dma_grant) |*grant| {
            if (grant.progress[index] != null) {
                interrupted = true;
                if (!self.continueDmaChannel(index, origin)) return .paused;
                continue;
            }
        }
        const ready = self.immediate_dma_at orelse continue;
        if (ready > self.bus_cycles + self.cpu_internal_cycles) continue;
        const channel = self.dma.channels[index];
        const sound = if (channel.ready_at <= self.bus_cycles + self.cpu_internal_cycles) self.sound_dma_requests & fifoRequest(channel, index) else 0;
        const pending = self.requestedDmaChannel(index, null, sound) orelse continue;
        self.sound_dma_requests &= ~sound;
        self.startDmaChannel(index, pending);
        interrupted = true;
        if (!self.continueDmaChannel(index, origin)) return .paused;
    }
    if (interrupted) _ = self.refreshDmaDeadline();
    return if (interrupted) .interrupted else .none;
}

fn transferDma(self: *Bus, comptime T: type, index: usize, channel: DMA.Channel, comptime copy_spans: bool, origin: u64) void {
    var progress = DmaProgress.init(index, channel);
    const complete = self.transferDmaProgress(T, index, &progress, copy_spans, origin);
    std.debug.assert(complete);
}

fn transferDmaProgress(self: *Bus, comptime T: type, index: usize, progress: *DmaProgress, comptime copy_spans: bool, origin: u64) bool {
    const channel = progress.channel;
    const count: u32 = if (channel.latched_count != 0) channel.latched_count else if (index == 3) 0x10000 else 0x4000;
    const source_mode: u2 = @truncate(channel.control >> 7);
    const source_step = switch (source_mode) {
        0 => @sizeOf(T),
        1 => -%@as(u32, @sizeOf(T)),
        // DMA3 mode 3 repeats IWRAM on hardware.
        2, 3 => 0,
    };
    const destination_step = switch ((channel.control >> 5) & 3) {
        1 => -%@as(u32, @sizeOf(T)),
        2 => 0,
        else => @sizeOf(T),
    };
    const eeprom_input = T == u16 and index == 3 and self.hasEepromAt(channel.next_destination);
    const eeprom_output = T == u16 and index == 3 and self.hasEepromAt(channel.next_source);
    if (progress.phase == .start) {
        if (self.preemptDma(index, origin) == .paused) return false;
        if (copy_spans and count >= 8 and destination_step == @sizeOf(T)) {
            if (self.copyDmaSpan(T, progress.source, progress.destination, count, source_step)) |latch| {
                const bytes = count * @sizeOf(T);
                self.dma.channels[index].data_latch = latch;
                self.finishDma(index, channel, (progress.source + bytes) & DMA.sourceMask(index), (progress.destination + bytes) & DMA.destinationMask(index));
                progress.remaining = 0;
                return true;
            }
        }
        if (eeprom_input) self.save.beginEepromCommand();
        progress.phase = .transfer;
    }
    while (progress.remaining != 0) {
        if (self.bus_cycles >= @max(self.dma_stop_at, self.dma_cpu_idle_until)) return false;
        // The resumed ROM access begins a new bus sequence after a channel switch.
        if (progress.started) {
            switch (self.preemptDma(index, origin)) {
                .none => {},
                .interrupted => progress.gamepak_next = null,
                .paused => {
                    progress.gamepak_next = null;
                    return false;
                },
            }
            if (self.bus_cycles >= @max(self.dma_stop_at, self.dma_cpu_idle_until)) return false;
        }
        self.dma_sequential = progress.started;
        const source = progress.source;
        const destination = progress.destination;
        const read_address = self.dmaGamePakAddress(T, source, &progress.gamepak_next);
        const value: T = if (source < ewram_base) blk: {
            self.chargeDataAccess(T, source);
            break :blk wordLane(T, self.dma.channels[index].data_latch, destination);
        } else if (eeprom_output) blk: {
            self.chargeDataAccess(T, read_address);
            break :blk self.save.readEepromBit();
        } else self.readData(T, read_address);
        if (source >= ewram_base) {
            self.dma.channels[index].data_latch = if (T == u16) @as(u32, value) * 0x10001 else value;
        }
        self.cpu_data_latch = null;
        self.dma_bus_word = if (T == u16) @as(u32, value) * 0x10001 else value;
        if (self.bus_cycles >= self.display_edge_at) self.syncDmaGrant();
        self.dma_sequential = progress.started or romWindow(source) != null;
        const write_address = self.dmaGamePakAddress(T, destination, &progress.gamepak_next);
        if (eeprom_input) {
            self.chargeDataAccess(T, write_address);
            self.save.shiftEepromCommand(value);
        } else if (destination >> 24 == vram_base >> 24) {
            // The active DMA already owns the bus. VRAM has no MMIO side effects.
            self.next_fetch_nonsequential = true;
            self.chargeInternalAccess(T, destination);
            self.writeVram(T, destination, value);
        } else {
            self.writeData(T, write_address, value);
        }
        progress.source = (source +% source_step) & DMA.sourceMask(index);
        progress.destination = (destination +% destination_step) & DMA.destinationMask(index);
        progress.remaining -= 1;
        progress.started = true;
    }
    // Device retirement includes the transfer, but programming begins only
    // when DMA3 clocks the final command bit into the EEPROM.
    if (eeprom_input) self.save.finishEepromCommand(count, self.bus_cycles - origin);
    self.finishDma(index, channel, progress.source, progress.destination);
    return true;
}

// Game Pak reads and writes share the cartridge's sequential address latch.
// A DMA access at the end of a requested 128 KiB page ends the burst, even
// when the programmed address is decrementing or fixed.
fn dmaGamePakAddress(self: *Bus, comptime T: type, address: u32, next: *?u32) u32 {
    if (romWindow(address) == null) {
        if (SaveMemory.containsParallel(address)) next.* = null;
        return address;
    }
    self.dma_sequential = next.* != null;
    const effective = if (next.*) |latched|
        (address & ~@as(u32, 0x01ff_ffff)) | latched
    else
        address;
    next.* = if (address & 0x1_ffff == 0x2_0000 - @sizeOf(T)) null else (effective + @sizeOf(T)) & 0x01ff_ffff;
    return effective;
}

fn finishDma(self: *Bus, index: usize, channel: DMA.Channel, source: u32, destination: u32) void {
    self.cpu_data_latch = null;
    self.dma.channels[index].latched_count = self.dma.channels[index].count;
    self.dma.channels[index].next_source = source;
    self.dma.channels[index].next_destination =
        if ((channel.control >> 5) & 3 == 3) channel.destination else destination;
}

/// Copy a contiguous DMA span between storage banks with no peripheral accesses.
noinline fn copyDmaSpan(self: *Bus, comptime T: type, source: u32, destination: u32, count: u32, source_step: u32) ?u32 {
    const size = count * @sizeOf(T);
    const source_region: u8 = @truncate(source >> 24);
    const destination_region: u8 = @truncate(destination >> 24);
    const rom = source_region >= 8 and source_region < 13;
    const sprite_sensitive = destination_region == 7 and self.spriteTimingEnabled();
    const phase = self.videoBusPhase() % timing.cycles_per_frame;
    // VBlank OAM uploads can still use a contiguous copy if the transfer
    // finishes before evaluation for line zero begins.
    const sprite_span_limit: u64 = if (sprite_sensitive)
        if (phase >= timing.vblank_start and phase < timing.vblank_end) timing.vblank_end - phase else 0
    else
        std.math.maxInt(u64);
    if (sprite_span_limit == 0) return null;
    if (source_step != @sizeOf(T)) return null;
    if (!rom and (destination_region != 7 or
        (source_region != 2 and source_region != 3))) return null;

    const target: []u8 = switch (destination_region) {
        2 => &self.ewram,
        3 => &self.iwram,
        7 => &self.oam,
        else => return null,
    };
    if (size > target.len or (destination & 0x00ff_ffff) + size > 0x0100_0000) return null;
    const write_cycles = @as(u64, count) * timing.ramAccessCycles(T, destination_region);
    const input: []const u8 = if (rom) blk: {
        const offset = source & 0x01ff_ffff;
        if (source + size > 0x0d00_0000 or offset + size > @min(self.rom.len, 0x0200_0000) or
            self.matrix != null or self.hasCartridgeGpio()) return null;
        const window = romWindow(source).?;
        // The first read and every crossed 128 KiB page start a new sequence.
        const first = 1 + ((source & 0x1_ffff) + size - 1) / 0x2_0000;
        const read_cycles = @as(u64, first) * timing.gamePakAccessCycles(T, .nonsequential, self.waitcnt, window) +
            @as(u64, count - first) * timing.gamePakAccessCycles(T, .sequential, self.waitcnt, window);
        var prefetch = self.cartridge_prefetch;
        const cycles = prefetch.stop() + read_cycles + write_cycles;
        if (cycles >= sprite_span_limit or !self.canCopyDmaCycles(cycles)) return null;
        self.cartridge_prefetch = prefetch;
        self.bus_cycles += cycles;
        if (destination_region == 3) self.iwram_data_cycles += write_cycles;
        break :blk self.rom[offset..][0..size];
    } else blk: {
        const span = self.ramTransferSpan(T, source, count) orelse return null;
        const read_cycles = @as(u64, count) * timing.ramAccessCycles(T, source_region);
        if (read_cycles + write_cycles >= sprite_span_limit or !self.canCopyDmaCycles(read_cycles + write_cycles)) return null;
        self.bus_cycles += read_cycles + write_cycles;
        self.cartridge_prefetch.advance(read_cycles + write_cycles);
        if (source_region == 3) self.iwram_data_cycles += read_cycles;
        break :blk span;
    };
    const offset = destination % target.len;
    const first = @min(size, target.len - offset);
    @memcpy(target[offset..][0..first], input[0..first]);
    @memcpy(target[0 .. size - first], input[first..]);
    if (destination_region == 7 and self.oam_latch == .clean) self.oam_latch = .dirty;
    self.next_fetch_nonsequential = true;
    self.next_rom_data_address = null;
    self.dma_sequential = true;
    const value = std.mem.readInt(T, input[size - @sizeOf(T) ..][0..@sizeOf(T)], .little);
    // Both lanes have been driven by a contiguous span of at least eight beats.
    if (source_region == 3) self.noteIwramSpan(T, source, input);
    if (destination_region == 3) self.noteIwramSpan(T, destination, input);
    const latch = if (T == u16) @as(u32, value) * 0x10001 else value;
    self.dma_bus_word = latch;
    return latch;
}

fn canCopyDmaCycles(self: *const Bus, cycles: u64) bool {
    if (cycles >= self.dma_stop_at -| self.bus_cycles) return false;
    if (!self.canSpanBeforeDisplay(cycles)) return false;
    if (self.immediate_dma_at) |ready| {
        if (self.bus_cycles + self.cpu_internal_cycles + cycles >= ready) return false;
    }
    if (self.audio.master_enabled) {
        if (self.instruction_bus_origin) |origin| {
            const pending = self.deferred_cycles + self.bus_cycles - origin - self.timer_elapsed;
            if (pending + cycles >= self.timers.cyclesUntilOverflow()) return false;
        }
    }
    return true;
}

pub fn prefetchEnabled(self: *const Bus) bool {
    return self.waitcnt & waitcnt_prefetch_enable != 0;
}

/// A channel that can reach the I/O region may sample the CPU data bus.
/// Such DMA is uncommon; execute its surrounding CPU instructions with actual
/// bus beats so an event between the fetch and data access sees the right word.
pub fn observesCpuDataBus(self: *const Bus) bool {
    for (self.dma.channels, 0..) |channel, index| {
        if (channel.control & DMA.enable == 0) continue;
        const source = channel.next_source;
        // Even DMA3 cannot cross more than 256 KiB in one transfer.
        if (source < 0x03FC_0000 or source >= 0x0504_0000) continue;
        if (source >= 0x0400_0000 and source < 0x0500_0000) return true;
        const step: u32 = if (channel.control & (1 << 10) == 0) 2 else 4;
        const count: u32 = if (channel.latched_count != 0) channel.latched_count else if (index == 3) 0x10000 else 0x4000;
        const distance = (count - 1) * step;
        switch (@as(u2, @truncate(channel.control >> 7))) {
            0 => if (source < 0x0400_0000 and source + distance >= 0x0400_0000) return true,
            1 => if (source >= 0x0500_0000 and source -| distance < 0x0500_0000) return true,
            else => {},
        }
    }
    return false;
}

pub inline fn noteIwramAccess(self: *Bus, comptime T: type, address: u32, value: T) void {
    self.iwram_bus_word = mergeBusLane(T, self.iwram_bus_word, address, value);
}

/// Publish the final lanes driven by a contiguous increasing RAM transfer.
pub fn noteIwramSpan(self: *Bus, comptime T: type, address: u32, bytes: []const u8) void {
    const start = bytes.len -| 4;
    var offset = start;
    while (offset < bytes.len) : (offset += @sizeOf(T)) {
        const value = std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
        self.noteIwramAccess(T, address +% @as(u32, @intCast(offset)), value);
    }
}

inline fn mergeBusLane(comptime T: type, word: u32, address: u32, value: T) u32 {
    if (T == u32) return value;
    const shift: u5 = @intCast((address & 3) * 8);
    const mask = @as(u32, std.math.maxInt(T)) << shift;
    return (word & ~mask) | (@as(u32, value) << shift);
}

inline fn openBusWord(self: *const Bus) u32 {
    if (self.dma_active) return self.cpu_data_latch orelse self.dma_bus_word orelse self.prefetch_word;
    return self.dma_bus_word orelse self.prefetch_word;
}

inline fn drivenRead(self: *Bus, comptime T: type, address: u32, value: T) T {
    if (address >> 24 == 3) self.noteIwramAccess(T, address, value);
    if (!self.dma_active and self.observesCpuDataBus()) {
        self.cpu_data_latch = switch (address >> 24) {
            0 => self.bios_fetch_word,
            3 => self.iwram_bus_word,
            7 => std.mem.readInt(u32, self.oam[(address & 0x3FC)..][0..4], .little),
            else => @as(u32, value) * (std.math.maxInt(u32) / std.math.maxInt(T)),
        };
    }
    return value;
}

inline fn noteCpuWrite(self: *Bus, comptime T: type, address: u32, value: T) void {
    if (self.dma_active) return;
    self.cpu_data_latch = if (self.observesCpuDataBus())
        mergeBusLane(T, self.cpu_data_latch orelse self.dma_bus_word orelse self.prefetch_word, address, value)
    else
        null;
}

inline fn noteCpuFetch(self: *Bus, word: u32) void {
    self.cpu_data_latch = if (self.observesCpuDataBus()) word else null;
}

pub const CodeRegion = enum(u8) { bios = 0, ewram = 2, iwram = 3, vram = 6, rom = 8 };

pub fn codeRegion(self: *const Bus, pc: u32) ?CodeRegion {
    return switch (pc >> 24) {
        0 => if (pc < bios_size_bytes) .bios else null,
        2 => .ewram,
        3 => .iwram,
        6 => .vram,
        8...13 => if (self.matrix == null) .rom else null,
        else => null,
    };
}

/// Backing bytes selected for a CPU batch. Instruction reads stay live across
/// guest writes. The CPU owns its two prefetched opcodes and the event budget.
pub fn CodeMapping(comptime memory: CodeRegion) type {
    return struct {
        pub const region = memory;
        bytes: []const u8,

        pub inline fn offset(address: u32) u32 {
            return switch (region) {
                .bios => address,
                .ewram => address % ewram_size_bytes,
                .iwram => address % iwram_size_bytes,
                .vram => address & 0x1ffff,
                .rom => address & 0x01ff_ffff,
            };
        }

        pub inline fn contains(self: @This(), address: u32) bool {
            return switch (region) {
                .bios => address < self.bytes.len,
                .rom => romWindow(address) != null and offset(address) < self.bytes.len,
                .vram => address >> 24 == @intFromEnum(region) and offset(address) < vram_size_bytes,
                .iwram, .ewram => address >> 24 == @intFromEnum(region),
            };
        }

        pub inline fn read(self: @This(), comptime T: type, address: u32) T {
            return std.mem.readInt(T, self.bytes[offset(address)..][0..@sizeOf(T)], .little);
        }

        pub fn fetchCycles(comptime T: type) u8 {
            // Cartridge wait states and the prefetch FIFO are charged by the ROM runner.
            return switch (region) {
                .bios => 1,
                .iwram, .ewram, .vram => timing.ramAccessCycles(T, @intFromEnum(region)),
                .rom => @compileError("Game Pak fetch timing depends on the bus state"),
            };
        }
    };
}

pub inline fn codeMapping(self: *const Bus, comptime region: CodeRegion) CodeMapping(region) {
    return .{
        .bytes = switch (region) {
            .bios => self.bios orelse &.{},
            .ewram => &self.ewram,
            .iwram => &self.iwram,
            // Let the timed bus resolve the mode-dependent alias above the physical VRAM.
            .vram => &self.vram,
            .rom => if (self.matrix == null) self.rom[0..@min(self.rom.len, 0x0200_0000)] else &.{},
        },
    };
}

const FetchSpan = struct { bytes: []const u8 = &.{}, cycles_per_fetch: u8 = 1 };

/// A span of sequential instruction fetches with a constant cycle cost. A change
/// of Game Pak wait state, a FIFO transition or unbacked ROM ends the span.
pub fn romFetchSpan(self: *const Bus, code: CodeMapping(.rom), comptime T: type, first: u32) FetchSpan {
    const window = romWindow(first) orelse return .{};
    const offset = @TypeOf(code).offset(first);
    const within_page = first & 0x1_FFFF;
    if (offset >= code.bytes.len or within_page == 0) return .{};
    if (self.prefetchEnabled()) {
        if (!self.cartridge_prefetch.continues(first, .sequential) or self.cartridge_prefetch.progress != 0 or self.cartridge_prefetch.paused) return .{};
    } else if (self.next_fetch_nonsequential) return .{};
    const size = @min(0x20000 - within_page, code.bytes.len - offset);
    return .{ .bytes = code.bytes[offset..][0..size], .cycles_per_fetch = timing.gamePakAccessCycles(T, .sequential, self.waitcnt, window) };
}

pub fn finishRomFetchSpan(self: *Bus, comptime T: type, cycles: u64, next: u32, word: u32) void {
    self.bus_cycles += cycles;
    self.prefetch_word = if (T == u32) word else word * 0x0001_0001;
    self.next_fetch_nonsequential = false;
    self.next_rom_data_address = null;
    self.dma_bus_word = null;
    self.cpu_data_latch = null;
    self.rom_fetch_cycles += cycles;
    if (self.prefetchEnabled()) self.cartridge_prefetch.next_address = next;
}

pub fn finishRamCodeRun(self: *Bus, cycles: u64, internal: u64, word: u32) void {
    self.bus_cycles += cycles;
    self.cpu_internal_cycles += internal;
    self.prefetch_word = word;
    self.next_fetch_nonsequential = true;
    self.next_rom_data_address = null;
    self.dma_bus_word = null;
    self.cpu_data_latch = null;
    self.cartridge_prefetch = .{};
}

pub inline fn fetch32(self: *Bus, address: u32, access: timing.Access) u32 {
    // Cartridge ARM streams keep fetching through loads, pixel stores and branches.
    if (access == .sequential and address >> 25 == rom_base >> 25 and
        self.immediate_dma_at == null and self.bus_cycles < self.display_edge_at and self.matrix == null)
    {
        const offset = address - rom_base;
        if (offset + 4 <= self.rom.len) {
            const cycles = self.romFetchCycles(u32, address, access, 0);
            const value = std.mem.readInt(u32, self.rom[offset..][0..4], .little);
            return self.finishRomFetch(u32, value, cycles);
        }
    }
    if (iwramOffset(address)) |offset| {
        if (self.immediate_dma_at == null and self.bus_cycles < self.display_edge_at) {
            self.next_rom_data_address = null;
            self.cartridge_prefetch = .{};
            return self.fetchIwram(u32, offset);
        }
    }
    return self.fetch(u32, address, access);
}

/// Refill two consecutive ARM words. A cartridge refill starts a new sequence.
pub fn fetchArmPair(self: *Bus, address: u32) [2]u32 {
    // Two word fetches can take up to 36 clocks, plus a prefetch stop clock.
    if (romWindow(address)) |window| {
        const offset = address & 0x01FF_FFFF;
        if (self.matrix == null and self.immediate_dma_at == null and
            self.canSpanBeforeDisplay(37) and address & 0x1_FFFF != 0x1_FFFC and offset + 8 <= self.rom.len)
        {
            const words = std.mem.readInt(u64, self.rom[offset..][0..8], .little);
            const first = timing.gamePakAccessCycles(u32, .nonsequential, self.waitcnt, window);
            const sequential = timing.gamePakAccessCycles(u32, .sequential, self.waitcnt, window);
            const cycles = if (self.prefetchEnabled()) self.cartridge_prefetch.refill(u32, address, first, sequential) else first + sequential;
            const next = self.finishRomFetch(u32, @truncate(words >> 32), cycles);
            return .{ @truncate(words), next };
        }
    } else if (address <= bios_size_bytes - 8 and address & 3 == 0 and
        self.immediate_dma_at == null and self.canSpanBeforeDisplay(2))
    {
        const bios = self.bios orelse @panic("BIOS access without a BIOS image");
        const words = std.mem.readInt(u64, bios[address..][0..8], .little);
        self.next_rom_data_address = null;
        self.cartridge_prefetch = .{};
        self.next_fetch_nonsequential = false;
        self.bus_cycles += 2;
        self.bios_fetch_word = @truncate(words >> 32);
        self.prefetch_word = self.bios_fetch_word;
        self.noteCpuFetch(self.prefetch_word);
        return .{ @truncate(words), self.bios_fetch_word };
    }
    return .{ self.fetch32(address, .nonsequential), self.fetch32(address +% 4, .sequential) };
}

/// A Thumb branch refills two consecutive halfwords. Both bus beats are charged,
/// but only the second value remains on the open bus once the refill completes.
pub fn fetchThumbPair(self: *Bus, address: u32) [2]u32 {
    // Two halfword fetches can take up to 18 clocks, plus a prefetch stop clock.
    if (romWindow(address)) |window| {
        const offset = address & 0x01FF_FFFF;
        if (self.matrix == null and self.immediate_dma_at == null and
            self.canSpanBeforeDisplay(19) and address & 0x1_FFFF != 0x1_FFFE and
            offset + 4 <= self.rom.len)
        {
            const word = std.mem.readInt(u32, self.rom[offset..][0..4], .little);
            const first = timing.gamePakAccessCycles(u16, .nonsequential, self.waitcnt, window);
            const sequential = timing.gamePakAccessCycles(u16, .sequential, self.waitcnt, window);
            const cycles = if (self.prefetchEnabled()) self.cartridge_prefetch.refill(u16, address, first, sequential) else first + sequential;
            const next = self.finishRomFetch(u16, @truncate(word >> 16), cycles);
            return .{ @as(u16, @truncate(word)), next };
        }
    }
    return .{ self.fetch16(address, .nonsequential), self.fetch16(address +% 2, .sequential) };
}

pub inline fn fetch16(self: *Bus, address: u32, access: timing.Access) u16 {
    // A continuing prefetch identifies the ROM window and already has its wait state.
    if (self.matrix == null and self.immediate_dma_at == null and
        self.bus_cycles < self.display_edge_at and self.cartridge_prefetch.continues(address, access))
    {
        const offset = address & 0x01FF_FFFF;
        if (offset + 2 <= self.rom.len) {
            const value = std.mem.readInt(u16, self.rom[offset..][0..2], .little);
            const window: u2 = @truncate(address >> 25);
            const first = timing.gamePakAccessCycles(u16, .nonsequential, self.waitcnt, window);
            const cycles = self.cartridge_prefetch.consume(u16, address, first);
            return self.finishRomFetch(u16, value, cycles);
        }
    }
    return self.fetch(u16, address, access);
}

fn fetch(self: *Bus, comptime T: type, address: u32, access: timing.Access) T {
    self.arbitrateDma();
    if (romWindow(address)) |window| {
        const value = self.readRom(T, address);
        const cycles = self.romFetchCycles(T, address, access, window);
        return self.finishRomFetch(T, value, cycles);
    }

    self.next_rom_data_address = null;
    self.cartridge_prefetch = .{};
    if (iwramOffset(address)) |offset| return self.fetchIwram(T, offset);
    if (ewramOffset(address)) |offset| {
        const value = std.mem.readInt(T, self.ewram[offset..][0..@sizeOf(T)], .little);
        return self.finishHalfwordBusFetch(T, address, value);
    }
    if (address >> 24 == vram_base >> 24) {
        const value = self.readVram(T, address);
        return self.finishHalfwordBusFetch(T, address, value);
    }
    if (address < bios_size_bytes) {
        self.next_fetch_nonsequential = false;
        self.bus_cycles += 1;
        self.bios_fetch_word = self.readBios(u32, address & ~@as(u32, 3));
        self.prefetch_word = self.bios_fetch_word;
        self.noteCpuFetch(self.prefetch_word);
        return wordLane(T, self.bios_fetch_word, address);
    }
    // A guest branch can land outside the usual code regions. Use the
    // addressed device's read timing and open-bus behavior for these fetches.
    const value = self.readData(T, address);
    self.prefetch_word = if (T == u32) value else @as(u32, value) * 0x0001_0001;
    return value;
}

inline fn finishHalfwordBusFetch(self: *Bus, comptime T: type, address: u32, value: T) T {
    self.next_fetch_nonsequential = true;
    self.bus_cycles += self.memoryAccessCycles(T, address);
    self.prefetch_word = if (T == u32) value else @as(u32, value) * 0x0001_0001;
    self.noteCpuFetch(self.prefetch_word);
    return value;
}

pub inline fn iwramWord(self: *const Bus, address: u32) u32 {
    return std.mem.readInt(u32, self.iwram[address % iwram_size_bytes ..][0..4], .little);
}

inline fn fetchIwram(self: *Bus, comptime T: type, offset: u32) T {
    self.next_fetch_nonsequential = true;
    self.bus_cycles += 1;
    const value = std.mem.readInt(T, self.iwram[offset..][0..@sizeOf(T)], .little);
    self.noteIwramAccess(T, offset, value);
    if (T == u32) {
        self.prefetch_word = value;
    } else {
        const shift: u5 = @intCast((offset & 2) * 8);
        const mask = @as(u32, 0xFFFF) << shift;
        self.prefetch_word = (self.prefetch_word & ~mask) | (@as(u32, value) << shift);
    }
    self.noteCpuFetch(self.iwram_bus_word);
    return value;
}

fn romFetchCycles(self: *Bus, comptime T: type, address: u32, access: timing.Access, window: u2) u8 {
    // The cartridge starts a fresh sequence at each 128 KiB boundary.
    const effective_access = if (self.next_fetch_nonsequential or address & 0x1_FFFF == 0)
        .nonsequential
    else
        access;
    var cycles = timing.gamePakAccessCycles(T, effective_access, self.waitcnt, window);
    if (self.prefetchEnabled()) {
        const sequential = timing.gamePakAccessCycles(u16, .sequential, self.waitcnt, window);
        const first = timing.gamePakAccessCycles(T, .nonsequential, self.waitcnt, window);
        cycles = self.cartridge_prefetch.fetch(T, address, access, cycles, sequential, first, self.next_fetch_nonsequential);
    }
    return cycles;
}

test "a nonsequential ARM fetch restarts an initial halfword after a short data load" {
    for ([_]bool{ false, true }) |established| {
        var bus: Bus = .{ .rom = &([_]u8{0} ** 64), .waitcnt = 0x4014 };
        _ = bus.fetchArmPair(rom_base);
        if (established) {
            // Advance and use the first prefetch clock before the measured load.
            bus.writeData(u16, Timers.base, 0);
            _ = bus.fetch32(rom_base + 8, .sequential);
        }
        _ = bus.readData(u32, Timers.base);
        _ = bus.finishCpuInternalCycles(1);
        try std.testing.expectEqual(@as(u8, 2), bus.cartridge_prefetch.progress);
        try std.testing.expectEqual(established, bus.cartridge_prefetch.started);
        const address = bus.cartridge_prefetch.next_address.?;
        const before = bus.bus_cycles;
        _ = bus.fetch32(address, .sequential);
        try std.testing.expectEqual(@as(u64, if (established) 2 else 6), bus.bus_cycles - before);
    }
}

fn finishRomFetch(self: *Bus, comptime T: type, value: T, cycles: u8) T {
    self.next_rom_data_address = null;
    self.next_fetch_nonsequential = false;
    self.rom_fetch_cycles += cycles;
    self.bus_cycles += cycles;
    self.prefetch_word = if (T == u32) value else @as(u32, value) * 0x0001_0001;
    self.noteCpuFetch(self.prefetch_word);
    return value;
}

// Work RAM needs DMA arbitration and access timing, but has no MMIO side effects.
fn workRamAccess(self: *Bus, comptime T: type, address: u32) ?*[@sizeOf(T)]u8 {
    const bytes = self.workRamBytes(T, address) orelse return null;
    self.next_fetch_nonsequential = true;
    self.chargeInternalAccess(T, address);
    return bytes;
}

pub inline fn workRamBytes(self: *Bus, comptime T: type, address: u32) ?*[@sizeOf(T)]u8 {
    return switch (address >> 24) {
        0x02 => self.ewram[address % ewram_size_bytes ..][0..@sizeOf(T)],
        0x03 => self.iwram[address % iwram_size_bytes ..][0..@sizeOf(T)],
        else => null,
    };
}

pub inline fn videoRamBytes(self: *Bus, comptime T: type, aligned: u32) ?*[@sizeOf(T)]u8 {
    const offset = self.vramOffset(aligned) orelse return null;
    return self.vram[offset..][0..@sizeOf(T)];
}

inline fn readVram(self: *Bus, comptime T: type, address: u32) T {
    const bytes = self.videoRamBytes(T, address) orelse return 0;
    return std.mem.readInt(T, bytes, .little);
}

/// Contiguous aligned words for a CPU block transfer within a single mapped RAM bank.
pub fn ramWordSpan(self: *Bus, address: u32, count: u32) ?[]u8 {
    return self.ramTransferSpan(u32, address, count);
}

/// Return a contiguous span only when all transfers fit in the same physical mapping.
pub fn ramTransferSpan(self: *Bus, comptime T: type, address: u32, count: u32) ?[]u8 {
    const aligned = address & ~@as(u32, @sizeOf(T) - 1);
    if (self.videoTimingMayStall(aligned)) return null;
    const tail = switch (aligned >> 24) {
        0x02 => self.ewram[aligned % ewram_size_bytes ..],
        0x03 => self.iwram[aligned % iwram_size_bytes ..],
        0x06 => self.vram[self.vramOffset(aligned) orelse return null ..],
        else => return null,
    };
    if (count > tail.len / @sizeOf(T)) return null;
    return tail[0 .. @as(usize, count) * @sizeOf(T)];
}

/// Charge a stack transfer and expose its words only within one physical IWRAM bank.
pub fn iwramRegisterBytes(self: *Bus, address: u32, count: u32) ?[]u8 {
    if (address >> 24 != 3 or self.immediate_dma_at != null or self.dma_active or self.observesCpuDataBus()) return null;
    const offset = (address & ~@as(u32, 3)) % self.iwram.len;
    if (offset + count * 4 > self.iwram.len) return null;
    const cycles = count * timing.ramAccessCycles(u32, 3);
    if (!self.canSpanBeforeDisplay(cycles)) return null;
    self.next_fetch_nonsequential = true;
    self.next_rom_data_address = null;
    self.bus_cycles += cycles;
    self.iwram_data_cycles += cycles;
    self.cartridge_prefetch.advance(cycles);
    return self.iwram[offset..][0 .. count * 4];
}

/// Expose consecutive words within one physical RAM, palette, VRAM or OAM mapping.
pub fn mappedWordSpan(self: *Bus, aligned: u32, count: u32) ?[]u8 {
    const region = aligned >> 24;
    if (region != 5 and region != 7) return self.ramWordSpan(aligned, count);
    if (self.videoTimingMayStall(aligned)) return null;
    const memory = if (region == 5) &self.palette else &self.oam;
    const offset = aligned % memory.len;
    if (count > (memory.len - offset) / 4) return null;
    return memory[offset..][0 .. count * 4];
}

/// Apply the palette and OAM invalidations for a completed contiguous store.
pub fn noteWordWrites(self: *Bus, aligned: u32) void {
    switch (aligned >> 24) {
        5 => if (aligned % self.palette.len < 512) {
            self.bg_palette_dirty = true;
        },
        7 => if (self.oam_latch == .clean) {
            self.oam_latch = .dirty;
        },
        else => {},
    }
}

// A contiguous LDM/STM can share address decoding across its data beats. Keep
// per-beat arbitration when DMA could become ready inside this instruction.
pub fn transferRegisterWords(self: *Bus, address: u32, words: []u32, load: bool) bool {
    if (@import("builtin").target.cpu.arch.endian() != .little or
        self.immediate_dma_at != null or self.dma_active) return false;
    const count: u32 = @intCast(words.len);
    const aligned = address & ~@as(u32, 3);
    const region: u8 = @truncate(address >> 24);
    const size = count * 4;
    if (romWindow(aligned)) |window| {
        const offset = aligned & 0x01FF_FFFF;
        if (!load or region >= 0x0D or self.matrix != null or offset + size > self.rom.len or
            (aligned & 0x1_FFFF) + size > 0x2_0000) return false;
        if (self.hasCartridgeGpio() and offset < 0xca and offset + size > 0xc4) return false;
        const max_cycles = @as(u64, timing.gamePakAccessCycles(u32, .nonsequential, self.waitcnt, window)) +
            (count - 1) * timing.gamePakAccessCycles(u32, .sequential, self.waitcnt, window) + 1;
        if (!self.canSpanBeforeDisplay(max_cycles)) return false;
        // The first word can finish a prefetch or continue an existing ROM sequence.
        self.chargeDataAccess(u32, aligned);
        self.bus_cycles += (count - 1) * timing.gamePakAccessCycles(u32, .sequential, self.waitcnt, window);
        self.next_rom_data_address = aligned + size;
        @memcpy(std.mem.sliceAsBytes(words), self.rom[offset..][0..size]);
        _ = self.drivenRead(u32, aligned + size - 4, words[words.len - 1]);
        return true;
    }
    const bytes = self.mappedWordSpan(aligned, count) orelse return false;
    const cycles = count * timing.ramAccessCycles(u32, region);
    if (!self.canSpanBeforeDisplay(cycles)) return false;
    if (load) {
        @memcpy(std.mem.sliceAsBytes(words), bytes);
    } else if (region == 6) {
        self.copyMappedVram(u32, aligned, bytes, std.mem.sliceAsBytes(words));
    } else {
        @memcpy(bytes, std.mem.sliceAsBytes(words));
        self.noteWordWrites(aligned);
    }
    self.next_fetch_nonsequential = true;
    self.next_rom_data_address = null;
    self.bus_cycles += cycles;
    self.cartridge_prefetch.advance(cycles);
    if (region == 3) self.iwram_data_cycles += cycles;
    const last = aligned + size - 4;
    const value = words[words.len - 1];
    if (load) {
        _ = self.drivenRead(u32, last, value);
    } else {
        if (region == 3) self.noteIwramAccess(u32, last, value);
        self.noteCpuWrite(u32, last, value);
    }
    return true;
}

// A parallel save read has no side effects. An outstanding flash erase can
// change its result as devices advance, so that read needs the timed bus.
pub fn stableSaveByte(self: *const Bus, address: u32) ?u8 {
    if (!SaveMemory.containsParallel(address) or self.save.flash.pending_erase != null) return null;
    if (self.e_reader != null and self.save.flash.bank == 1 and address & 0xffff >= 0xff80) return null;
    if (self.tilt) |tilt| if (tilt.read(address)) |byte| return byte;
    return self.save.readParallel(address);
}

pub inline fn readEndsBatch(self: *const Bus, address: u32) bool {
    return self.observed_read == address & ~@as(u32, 3);
}

/// These registers change on a write or frontend input. Reading them has no
/// guest-visible side effect. Call only after committing to the access.
pub inline fn readPassiveIo(self: *Bus, comptime T: type, aligned: u32) ?T {
    const word: u32 = switch (aligned & ~@as(u32, 3)) {
        keyinput_address => blk: {
            if (aligned < keycnt_address) self.input_polled = true;
            break :blk @as(u10, ~self.pressed_buttons) | (@as(u32, self.keypad_control) << 16);
        },
        dispcnt_address => @as(u32, self.dispcnt) | (@as(u32, self.greenswap) << 16),
        else => return null,
    };
    return wordLane(T, word, aligned);
}

pub fn readData(self: *Bus, comptime T: type, address: u32) T {
    // The CPU uses the original address to rotate or sign-extend the aligned value.
    const aligned_address = alignDataAddress(T, address);
    self.arbitrateDma();
    if (self.workRamAccess(T, aligned_address)) |bytes| return self.drivenRead(T, aligned_address, std.mem.readInt(T, bytes, .little));
    if (isIrqOrWaitcnt(aligned_address)) {
        self.chargeControlAccess(T, aligned_address);
        const word: u32 = switch (aligned_address & ~@as(u32, 3)) {
            ie_address => @as(u32, self.irq_flags) << 16 | self.irq_enable,
            waitcnt_address => self.waitcnt,
            ime_address => @intFromBool(self.ime_enabled),
            else => unreachable,
        };
        return self.drivenRead(T, aligned_address, wordLane(T, word, aligned_address));
    }
    self.chargeDataAccess(T, aligned_address);
    if (self.readPassiveIo(T, aligned_address)) |value| {
        if (self.readEndsBatch(aligned_address)) self.syncPeripheralAccess(aligned_address, false);
        return self.drivenRead(T, aligned_address, value);
    }
    self.syncPeripheralAccess(aligned_address, T == u16);
    if (self.debug_port.read(T, aligned_address)) |value| return self.drivenRead(T, aligned_address, value);
    // The no$gba identification probe sees open bus on a GBA without that extension.
    if (aligned_address >= 0x04FF_FA00 and aligned_address < 0x04FF_FA08) {
        return wordLane(T, self.openBusWord(), aligned_address);
    }
    if (SaveMemory.containsParallel(address)) {
        const repeats = std.math.maxInt(T) / 0xFF;
        if (self.e_reader) |*scanner| if (self.save.flash.bank == 1 and address & 0xffff >= 0xff80) return self.drivenRead(T, aligned_address, @as(T, scanner.read(address)) * repeats);
        if (self.tilt) |tilt| if (tilt.read(address)) |byte| return self.drivenRead(T, aligned_address, @as(T, byte) * repeats);
        return self.drivenRead(T, aligned_address, @as(T, self.save.readParallel(address)) * repeats);
    }
    if (self.e_reader) |*scanner| {
        if (aligned_address >= 0xdf80000 and aligned_address < 0xdfe0000) {
            const low = scanner.port(aligned_address);
            if (T == u8) return self.drivenRead(T, aligned_address, @truncate(low >> @intCast((address & 1) * 8)));
            if (T == u16) return self.drivenRead(T, aligned_address, low);
            return self.drivenRead(T, aligned_address, @as(T, scanner.port(aligned_address + 2)) << 16 | low);
        }
    }
    if (T == u16 and self.hasEepromAt(address)) return self.drivenRead(T, aligned_address, self.save.eepromReady());
    if (aligned_address < bios_size_bytes) {
        if (self.executing_bios) {
            if (!self.dma_active and self.observesCpuDataBus()) self.cpu_data_latch = self.readBios(u32, aligned_address & ~@as(u32, 3));
            return self.readBios(T, aligned_address);
        }
        return self.drivenRead(T, aligned_address, wordLane(T, self.bios_fetch_word, aligned_address));
    }
    if (aligned_address < ewram_base or aligned_address >= unused_high_base) {
        return wordLane(T, self.openBusWord(), aligned_address);
    }
    if (aligned_address == postflg_address) return self.drivenRead(T, aligned_address, @intFromBool(self.post_boot));
    switch (aligned_address) {
        0x0400_0058...0x0400_005F, 0x0400_008C...0x0400_008F, 0x0400_00A0...0x0400_00AF, DMA.end...0x0400_00FF, 0x0400_1000...0x0400_1FFF => return wordLane(T, self.openBusWord(), aligned_address),
        0x0400_0302...0x0400_0303 => return self.drivenRead(T, aligned_address, 0),
        else => {},
    }
    if (Audio.contains(aligned_address)) return self.drivenRead(T, aligned_address, self.audio.read(T, aligned_address));
    if (Timers.contains(aligned_address)) return self.drivenRead(T, aligned_address, self.timers.read(T, aligned_address));
    if (DMA.contains(aligned_address)) {
        if ((aligned_address - DMA.base) % 12 < 8) {
            return wordLane(T, self.openBusWord(), aligned_address);
        }
        return self.drivenRead(T, aligned_address, self.dma.read(T, aligned_address));
    }
    if (Serial.contains(aligned_address)) return self.drivenRead(T, aligned_address, self.serial.read(T, aligned_address));
    if (paletteOffset(aligned_address)) |offset| {
        return self.drivenRead(T, aligned_address, std.mem.readInt(T, self.palette[offset..][0..@sizeOf(T)], .little));
    }
    if (aligned_address >> 24 == vram_base >> 24) return self.drivenRead(T, aligned_address, self.readVram(T, aligned_address));
    if (oamOffset(aligned_address)) |offset| {
        return self.drivenRead(T, aligned_address, std.mem.readInt(T, self.oam[offset..][0..@sizeOf(T)], .little));
    }
    if (aligned_address & ~@as(u32, 3) == dispstat_address) {
        const word = if (self.instruction_bus_origin) |origin|
            self.displayStatusAt((self.display_phase + (self.bus_cycles - origin)) % timing.cycles_per_frame)
        else
            @as(u32, self.dispstat) | (@as(u32, self.vcount) << 16);
        return self.drivenRead(T, aligned_address, wordLane(T, word, aligned_address));
    }
    if (DisplayRegisters.contains(aligned_address)) {
        const word_address = aligned_address & ~@as(u32, 3);
        const low = self.display_registers.readable(word_address);
        const high = self.display_registers.readable(word_address + 2);
        if (low == null and high == null) return wordLane(T, self.openBusWord(), aligned_address);
        const word = @as(u32, low orelse 0) | (@as(u32, high orelse 0) << 16);
        return self.drivenRead(T, aligned_address, wordLane(T, word, aligned_address));
    }
    // Unused I/O addresses do not drive the data bus.
    if (romWindow(aligned_address) == null) return wordLane(T, self.openBusWord(), aligned_address);
    if (self.gpioRegister(aligned_address)) {
        const readable = if (self.solar) |s| s.readable else if (self.rumble) |r| r.readable else if (self.gyro) |g| g.readable else self.rtc.?.readable;
        if (readable) {
            const offset = aligned_address & 0x01ff_fffe;
            const low = self.gpioValue(offset);
            if (T == u8) return self.drivenRead(T, aligned_address, @truncate(low >> @intCast((address & 1) * 8)));
            if (T == u16) return self.drivenRead(T, aligned_address, low);
            const high = if (offset == 0xc8) self.readRom(u16, aligned_address + 2) else self.gpioValue(offset + 2);
            return self.drivenRead(T, aligned_address, @as(T, high) << 16 | low);
        }
    }
    return self.drivenRead(T, aligned_address, self.readRom(T, aligned_address));
}

/// A disabled channel latches its source and destination only on the enable write.
pub inline fn writeDisabledDmaAddress(self: *Bus, comptime T: type, address: u32, value: T) bool {
    if (!DMA.contains(address)) return false;
    const offset = address - DMA.base;
    if (offset % 12 >= 8 or self.dma.channels[offset / 12].control & DMA.enable != 0) return false;
    self.dma.write(T, address, value);
    return true;
}

pub fn writeData(self: *Bus, comptime T: type, address: u32, value: T) void {
    const aligned_address = alignDataAddress(T, address);
    self.arbitrateDma();
    defer self.noteCpuWrite(T, aligned_address, value);
    if (self.workRamAccess(T, aligned_address)) |bytes| {
        if (aligned_address >> 24 == 3) self.noteIwramAccess(T, aligned_address, value);
        return std.mem.writeInt(T, bytes, value, .little);
    }
    if (isIrqOrWaitcnt(aligned_address)) {
        self.chargeControlAccess(T, aligned_address);
        self.writeControlRegister(T, aligned_address, value);
        return;
    }
    self.chargeDataAccess(T, aligned_address);
    if (self.writeDisabledDmaAddress(T, aligned_address, value)) return;
    self.syncPeripheralAccess(aligned_address, false);
    if (self.debug_port.write(T, aligned_address, value)) return;
    if (SaveMemory.containsParallel(address)) {
        const shift: std.math.Log2Int(T) = @intCast((address - aligned_address) * 8);
        const byte: u8 = @truncate(value >> shift);
        if (self.e_reader) |*scanner| if (self.save.flash.bank == 1 and address & 0xffff >= 0xff80) return scanner.write(address, byte);
        if (self.tilt) |*tilt| if (tilt.write(address, byte)) return;
        self.save.writeParallel(address, byte);
        return;
    }
    if (self.hasEepromAt(address)) return; // Commands arrive as a DMA3 bitstream.
    if (romWindow(aligned_address) != null) {
        if (self.e_reader) |*scanner| {
            if (address >= 0xdf80000 and address < 0xdfa0000) scanner.aux = @truncate(value);
            if (address >= 0xdfa0000 and address < 0xdfc0000) scanner.reset = @truncate((@as(u32, value) & 0x10a) | 4);
        }
        if (T != u8 and self.gpioRegister(aligned_address)) {
            self.flushDeferred();
            self.batch_deadline = 0;
            const offset = aligned_address & 0x01ff_ffff;
            self.writeGpio(offset, @truncate(value));
            if (T == u32) self.writeGpio(offset + 2, @truncate(value >> 16));
            return;
        }
        if (self.matrix) |*matrix| matrix.write(T, aligned_address & 0x01FF_FFFF, value);
        return;
    }
    if (aligned_address < ewram_base or aligned_address >= unused_high_base) return;
    self.writeAligned(T, aligned_address, value);
}

fn gpioValue(self: *const Bus, offset: u32) u16 {
    const gyro_value = if (self.gyro) |g| g.reg(offset) else 0;
    const rtc_value = if (self.rtc) |*rtc| rtc.reg(offset) else 0;
    if (self.solar) |*solar| return solar.reg(offset, rtc_value) | gyro_value;
    const motor_value = if (self.rumble) |r| r.reg(offset) else 0;
    return gyro_value | motor_value | rtc_value;
}

fn writeGpio(self: *Bus, offset: u32, value: u16) void {
    if (self.gyro) |*g| g.write(offset, value);
    if (self.rumble) |*r| r.write(offset, value);
    if (self.solar) |*solar| solar.write(offset, value);
    if (self.rtc) |*rtc| {
        if (rtc.write(offset, value)) self.requestInterrupt(1 << 13);
    }
}

/// GPIO peripherals can supply data in place of the cartridge ROM bytes.
pub inline fn hasCartridgeGpio(self: *const Bus) bool {
    return self.rtc != null or self.solar != null or self.gyro != null or self.rumble != null;
}

pub inline fn rtcMinuteIrqEnabled(self: *const Bus) bool {
    return if (self.rtc) |*rtc| rtc.minuteIrqEnabled() else false;
}

pub inline fn gpioRegister(self: *const Bus, address: u32) bool {
    return (address & 0x01ff_ffff) -% 0xc4 < 6 and self.hasCartridgeGpio();
}

fn hasEepromAt(self: *const Bus, address: u32) bool {
    return self.save.containsEeprom(self.rom.len, address);
}

/// Read live interrupt registers while their device state is stable.
pub fn readQuietIrqHalfword(self: *const Bus, address: u32) ?u16 {
    if (self.irq_access_deadline == 0 or self.immediate_dma_at != null or
        self.observed_read != null) return null;
    return switch (address) {
        ie_address => self.irq_enable,
        if_address => self.irq_flags,
        ime_address => @intFromBool(self.ime_enabled),
        else => null,
    };
}

/// Store a halfword within a known device interval if the next instruction can still run.
pub fn writeQuietIrqHalfword(self: *Bus, address: u32, value: u16) bool {
    if (self.irq_access_deadline == 0 or self.immediate_dma_at != null or self.irqControlPending()) return false;
    const aligned = address & ~@as(u32, 1);
    const pending = self.irq_enable & self.irq_flags;
    if (self.ime_enabled and pending != 0) return false;
    switch (aligned) {
        ie_address => if (self.ime_enabled and value & self.irq_flags & irq_source_mask != 0) return false,
        if_address => {},
        ime_address => if (value & 1 != 0 and pending != 0) return false,
        else => return false,
    }
    self.writeControlRegister(u16, aligned, value);
    return true;
}

fn writeControlRegister(self: *Bus, comptime T: type, aligned_address: u32, value: T) void {
    const shift: u5 = @intCast((aligned_address & 3) * 8);
    const bits = @as(u32, value) << shift;
    const mask = @as(u32, std.math.maxInt(T)) << shift;
    switch (aligned_address & ~@as(u32, 3)) {
        ie_address => {
            const enable: u16 = if (aligned_address < if_address)
                @truncate((self.irq_enable & ~mask | bits) & irq_source_mask)
            else
                self.irq_enable;
            self.writeIrqRegisters(aligned_address, enable, @truncate(bits >> 16), self.ime_enabled);
        },
        waitcnt_address => if (aligned_address < waitcnt_address + 2) {
            self.waitcnt = @truncate((self.waitcnt & ~mask | bits) & waitcnt_write_mask);
            self.cartridge_prefetch = .{};
            self.next_fetch_nonsequential = true;
        },
        ime_address => if (aligned_address == ime_address) {
            self.writeIrqRegisters(aligned_address, self.irq_enable, 0, bits & 1 != 0);
        },
        else => unreachable,
    }
    if (self.irq_access_deadline != 0 and self.batch_deadline != 0 and self.irqLine()) {
        // Sample the newly visible IRQ before dispatching another instruction.
        self.batch_deadline = 0;
    }
}

fn writeIrqRegisters(self: *Bus, address: u32, enable: u16, acknowledged: u14, ime: bool) void {
    const timed = self.instruction_bus_origin != null;
    const requested = if (ime) enable & self.irq_flags & ~@as(u16, acknowledged) else 0;
    // A stable-interval write can skip device synchronization unless it changes
    // the IRQ line. Anchor propagation to the actual data beat in that case.
    if (timed and self.activeIrqSources() != requested) self.syncPeripheralAccess(address, false);
    const before = self.activeIrqSources();
    self.irq_enable = enable;
    self.ime_enabled = ime;
    // IF acknowledges only the written bits. A request raised on this bus
    // clock has not latched yet, and the acknowledgement wins.
    self.irq_flags &= ~@as(u16, acknowledged);
    if (timed) self.peripheral_irq_pending &= ~acknowledged;

    const after = self.activeIrqSources();
    if (timed and before != after) {
        self.preserveIrqRelease(before & ~after);
        if (after == 0) {
            self.irq_assert_delay = 0;
        } else if (before == 0) {
            self.irq_assert_delay = 2;
        }
        self.batch_deadline = 0;
    } else if (!timed and !ime) {
        self.irq_assert_delay = 0;
    }
}

fn writeAligned(self: *Bus, comptime T: type, aligned_address: u32, value: T) void {
    if (aligned_address >= 0x0400_1000 and aligned_address < 0x0400_2000 or aligned_address >= 0x0400_0302 and aligned_address < 0x0400_0304) return;
    if (aligned_address == postflg_address) {
        if (!self.executing_bios) return;
        // POSTFLG is sticky. A wide write also supplies the HALTCNT byte.
        self.post_boot = self.post_boot or value & 1 != 0;
        if (T != u8) self.writeAligned(u8, haltcnt_address, @truncate(value >> 8));
        return;
    }
    if (T == u8 and aligned_address == haltcnt_address) {
        if (!self.executing_bios) return;
        self.power_mode = if (value & haltcnt_stop != 0) .stop else .halt;
        if (self.power_mode == .halt) {
            // HALT takes one idle clock to enter, even with an enabled IF bit.
            self.bus_cycles += 1;
            self.cartridge_prefetch.advance(1);
        }
        return;
    }
    if (T == u8 and aligned_address >= dispcnt_address and
        aligned_address < 0x0400_0058)
    {
        const halfword_address = aligned_address & ~@as(u32, 1);
        const previous: u16 = switch (halfword_address) {
            dispcnt_address => self.dispcnt,
            dispcnt_address + 2 => self.greenswap,
            dispstat_address => self.dispstat,
            vcount_address => 0,
            else => self.display_registers.stored(halfword_address),
        };
        const shift: u4 = @intCast((aligned_address & 1) * 8);
        const merged = (previous & ~(@as(u16, 0xFF) << shift)) | (@as(u16, value) << shift);
        self.writeAligned(u16, halfword_address, merged);
        return;
    }
    if (T == u32 and aligned_address >= dispcnt_address and
        aligned_address < 0x0400_0058)
    {
        self.writeAligned(u16, aligned_address, @truncate(value));
        self.writeAligned(u16, aligned_address + 2, @truncate(value >> 16));
        return;
    }
    if (paletteOffset(aligned_address)) |offset| {
        self.storePalette(T, offset, value);
        return;
    }
    if (T == u16) {
        if (aligned_address == vcount_address) return; // VCOUNT is read-only.
        if (DisplayRegisters.contains(aligned_address)) {
            if (aligned_address >= 0x0400_0020 and aligned_address < 0x0400_0040) {
                // Once a row has been drawn, HBlank writes feed the following row.
                const phase = (self.display_phase + self.display_dma_elapsed) % timing.cycles_per_frame;
                const next_line = phase / timing.cycles_per_line +
                    @intFromBool(phase % timing.cycles_per_line >= timing.hblank_start);
                const line: i32 = if (next_line < video.height) @intCast(next_line) else 0;
                self.display_registers.writeAtLine(aligned_address, value, line);
            } else self.display_registers.write(aligned_address, value);
            return;
        }
    }
    if (Audio.contains(aligned_address)) {
        self.audio.write(T, aligned_address, value);
        return;
    }
    if (Timers.contains(aligned_address)) {
        if (self.instruction_bus_origin != null) {
            self.pending_timer_write = .{ .address = aligned_address, .value = value, .size = @sizeOf(T) };
        } else self.timers.write(T, aligned_address, value);
        return;
    }
    if (DMA.contains(aligned_address)) {
        // Latch any crossed display request using the control bits before this write.
        self.syncDisplayDmaBoundary(true);
        const index = (aligned_address - DMA.base) / 12;
        const previous = self.dma.channels[index];
        const enabled = previous.control & DMA.enable != 0;
        self.dma.write(T, aligned_address, value);
        const channel = self.dma.channels[index];
        if (index == 3 and (!enabled or !self.videoDmaEnabled())) self.video_dma_armed = false;
        if (!self.displayDmaChannel(index) or channel.trigger() != previous.trigger())
            self.display_dma_requests &= ~(@as(u4, 1) << @intCast(index));
        if (!enabled and channel.control & DMA.enable != 0 and channel.trigger() == .immediate) {
            // DMA may take ownership at a bus boundary two clocks after enable.
            const ready = self.bus_cycles + self.cpu_internal_cycles + 2;
            self.dma.channels[index].ready_at = ready;
            self.scheduleDma(ready);
        }
        return;
    }
    // The BIOS clears the unused word between serial registers and KEYINPUT.
    if (aligned_address >= 0x0400_012C and aligned_address < keyinput_address) return;
    // The BIOS also clears the unused I/O after JOYSTAT.
    if (aligned_address >= 0x0400_015C and aligned_address < ie_address) return;
    // The reset loop also clears the unused gap between RCNT and JOYCNT.
    if (aligned_address >= 0x0400_0138 and aligned_address < 0x0400_0140) return;
    if (aligned_address >= keyinput_address and aligned_address < keyinput_address + 4) {
        // KEYINPUT is read-only, including the lower half of a word write.
        if (T == u32) {
            self.writeKeypadControl(@truncate(value >> 16));
        } else if (aligned_address >= keycnt_address) {
            if (T == u16) {
                self.writeKeypadControl(value);
            } else {
                const shift: u4 = @intCast((aligned_address - keycnt_address) * 8);
                const keep = self.keypad_control & ~(@as(u16, 0xFF) << shift);
                self.writeKeypadControl(keep | (@as(u16, value) << shift));
            }
        }
        return;
    }
    if (Serial.contains(aligned_address)) {
        self.serial.write(T, aligned_address, value);
        return;
    }
    if (T == u16) {
        if (aligned_address == dispcnt_address) {
            self.recordBackgroundWrite(value);
            if ((self.dispcnt ^ value) & 0x1020 != 0) self.noteSpriteMutation();
            self.dispcnt = value;
            return;
        }
        if (aligned_address == dispcnt_address + 2) {
            self.greenswap = value & 1;
            return;
        }
        if (aligned_address == dispstat_address) {
            self.writeDisplayStatus(value);
            return;
        }
    }
    if (aligned_address >> 24 == vram_base >> 24) {
        self.writeVram(T, aligned_address, value);
        return;
    }
    if (self.tryWriteOam(T, aligned_address, value)) return;
    // Nothing latched this I/O write. writeData already charged the bus.
    std.debug.assert(aligned_address >> 24 == dispcnt_address >> 24);
}

inline fn writeVram(self: *Bus, comptime T: type, address: u32, value: T) void {
    const offset = self.vramOffset(address) orelse return;
    if (T == u8) {
        // Byte writes duplicate in background VRAM and are ignored in sprite VRAM.
        const sprite_start: u32 = if (self.bitmapMode()) 0x14000 else 0x10000;
        if (offset >= sprite_start) return;
        const bytes = self.vram[offset & ~@as(u32, 1) ..][0..2];
        self.storeMappedVram(u16, address, bytes, @as(u16, value) * 0x0101);
    } else {
        const bytes = self.vram[offset..][0..@sizeOf(T)];
        self.storeMappedVram(T, address, bytes, value);
    }
}

/// Store to a resolved VRAM destination. Callers account for the bus access.
pub inline fn storePalette(self: *Bus, comptime T: type, offset: u32, value: T) void {
    if (offset < 512) self.bg_palette_dirty = true;
    if (T == u8) {
        // Palette RAM drives both byte lanes on a byte store.
        const halfword_offset = offset & ~@as(u32, 1);
        self.palette[halfword_offset..][0..2].* = @splat(value);
    } else {
        std.mem.writeInt(T, self.palette[offset..][0..@sizeOf(T)], value, .little);
    }
}

pub inline fn storeMappedVram(self: *Bus, comptime T: type, address: u32, bytes: *[@sizeOf(T)]u8, value: T) void {
    if (std.mem.readInt(T, bytes, .little) == value) return;
    std.mem.writeInt(T, bytes, value, .little);
    // The upper mirror maps to OBJ.
    if (address & 0x1FFFF < 0x10000) {
        self.bg_vram_revision +%= 1;
    } else {
        self.obj_vram_revision +%= 1;
    }
}

/// A span can cross the BG/OBJ boundary. Invalidate the bank of each changed value.
pub fn copyMappedVram(self: *Bus, comptime T: type, address: u32, target: []u8, source: []const u8) void {
    std.debug.assert(target.len == source.len);
    const size = @sizeOf(T);
    for (0..@divExact(source.len, size)) |index| {
        const offset = index * size;
        const value = std.mem.readInt(T, source[offset..][0..size], .little);
        self.storeMappedVram(T, address + @as(u32, @intCast(offset)), target[offset..][0..size], value);
    }
}

fn chargeDataAccess(self: *Bus, comptime T: type, address: u32) void {
    self.next_fetch_nonsequential = true;
    if (SaveMemory.containsParallel(address)) {
        self.bus_cycles += self.cartridge_prefetch.stop();
        self.next_rom_data_address = null;
        self.bus_cycles += timing.saveAccessCycles(self.waitcnt);
        return;
    }
    if (romWindow(address)) |window| {
        self.bus_cycles += self.cartridge_prefetch.stop();
        const sequential = if (self.dma_active) self.dma_sequential else self.next_rom_data_address == address and address & 0x1_FFFF != 0;
        const access: timing.Access = if (sequential) .sequential else .nonsequential;
        self.bus_cycles += timing.gamePakAccessCycles(T, access, self.waitcnt, window);
        self.next_rom_data_address = (address & ~@as(u32, 1)) + @max(2, @sizeOf(T));
    } else {
        self.chargeInternalAccess(T, address);
    }
}

fn chargeInternalAccess(self: *Bus, comptime T: type, address: u32) void {
    const region: u8 = @truncate(address >> 24);
    self.next_rom_data_address = null;
    const cycles = self.memoryAccessCycles(T, address);
    self.bus_cycles += cycles;
    self.cartridge_prefetch.advance(cycles);
    if (region == iwram_base >> 24) self.iwram_data_cycles += cycles;
}

fn videoBusAhead(self: *const Bus) u64 {
    const elapsed = if (self.instruction_bus_origin) |origin| self.bus_cycles - origin else 0;
    return self.deferred_cycles + elapsed;
}

fn videoBusPhase(self: *const Bus) u64 {
    return self.display_phase + self.videoBusAhead();
}

fn spriteTimingEnabled(self: *const Bus) bool {
    return self.dispcnt & 0x1000 != 0 or self.sprite_timing.history;
}

fn noteSpriteMutation(self: *Bus) void {
    _ = self.sprite_timing.advance(self.display_phase, self.videoBusAhead(), self.dispcnt, &self.oam);
    if (self.sprite_timing.next_slot != 0) self.sprite_timing.history = true;
}

fn spriteMemoryCycles(self: *Bus, base: u8, region: u8) u64 {
    if (!self.spriteTimingEnabled()) return base;
    const ahead = self.videoBusAhead();
    var cycles: u64 = 0;
    for (0..base) |_| {
        cycles += 1;
        while (true) {
            const access = self.sprite_timing.advance(self.display_phase, ahead + cycles, self.dispcnt, &self.oam);
            if (!(if (region == 7) access.oam else access.vram)) break;
            cycles += 1;
        }
    }
    return cycles;
}

fn backgroundVram(self: *const Bus, address: u32) bool {
    const offset = self.vramOffset(address) orelse return false;
    return offset < (if (self.bitmapMode()) @as(u32, 0x14000) else 0x10000);
}

fn backgroundFetchEnables(self: *const Bus) u4 {
    return self.bg_enable_ready & @as(u4, @truncate(self.dispcnt >> 8));
}

/// Fixed-cost CPU spans cannot account for a PPU wait within a transfer.
/// Retain the fast path during forced blank and VBlank; the final VBlank line
/// is included in the conservative gate so a span cannot wrap into drawing.
pub fn videoTimingMayStall(self: *const Bus, address: u32) bool {
    const region = address >> 24;
    if (region < 5 or region > 7) return false;
    const frame = self.videoBusPhase() % timing.cycles_per_frame;
    // The last VBlank line prepares line zero. Guard whole-bank VRAM spans
    // as well as individual addresses, since a span can reach the OBJ bank.
    if (frame >= timing.vblank_start and frame < timing.vblank_end) return false;
    if ((region == 7 or region == 6) and self.spriteTimingEnabled()) return true;
    if (region == 7 or self.dispcnt & 0x80 != 0) return false;
    // The optimized instruction interval ends at the next display edge.
    // Fine-scrolled text fetches can extend into early HBlank, but not past
    // clock 1035 (BG3's final eight-bit tile fetch).
    if (self.instruction_bus_origin == null and self.batch_deadline != 0 and frame % timing.cycles_per_line >= 1036) return false;
    const mode: u3 = @truncate(self.dispcnt);
    const enabled = self.backgroundFetchEnables();
    if (region == 5) return mode <= 2 or mode == 4 or (mode == 3 or mode == 5) and enabled & 4 == 0;
    if (!self.backgroundVram(address)) return false;
    const possible = self.bg_enable_previous | enabled;
    return switch (mode) {
        0 => possible != 0,
        1 => possible & 7 != 0,
        2 => possible & 12 != 0,
        3...5 => possible & 4 != 0,
        else => false,
    };
}

fn memoryAccessCycles(self: *Bus, comptime T: type, address: u32) u64 {
    const region: u8 = @truncate(address >> 24);
    const base = timing.ramAccessCycles(T, region);
    if (region == 7) return self.spriteMemoryCycles(base, region);
    if (region == 6 and !self.backgroundVram(address)) {
        if (self.vramOffset(address) == null) return base;
        return self.spriteMemoryCycles(base, region);
    }
    if ((region != 5 and region != 6) or self.dispcnt & 0x80 != 0) return base;
    const enabled = self.backgroundFetchEnables();
    const phase = self.videoBusPhase();
    var cycles: u64 = 0;
    // The VCOUNT calibration anchors samples to the clock at which the
    // halfword would complete, including the first base access clock.
    for (0..base) |_| {
        cycles += 1;
        while (if (region == 6) contention.backgroundBusy(self.dispcnt, enabled, &self.display_registers, phase + cycles) else contention.indexedPaletteBusy(self.dispcnt, enabled, phase + cycles)) {
            cycles += 1;
        }
    }
    return cycles;
}

test "hardware background VRAM and primary palette contention CRCs" {
    const cases = [_]struct { control: u16, bgcnt: u16 = 0, address: u32 = vram_base, vblank: bool = false, crc: u32 }{
        .{ .control = 0x0403, .address = iwram_base, .crc = 0x71BCA8C6 },
        .{ .control = 0x0483, .crc = 0x71BCA8C6 },
        .{ .control = 0x0403, .vblank = true, .crc = 0x71BCA8C6 },
        .{ .control = 0x0100, .crc = 0x82B15C5E },
        .{ .control = 0x0100, .bgcnt = 0x80, .crc = 0xE00BD46B },
        .{ .control = 0x0402, .crc = 0x08B30969 },
        .{ .control = 0x0403, .crc = 0xDADCA2BE },
        .{ .control = 0x0403, .address = vram_base + 0x10000, .crc = 0xDADCA2BE },
        .{ .control = 0x0403, .address = vram_base + 0x14000, .crc = 0x71BCA8C6 },
        .{ .control = 0x0404, .crc = 0xDADCA2BE },
        .{ .control = 0x0405, .crc = 0xDADCA2BE },
        .{ .control = 0x0100, .address = palette_base, .crc = 0x1025E8F1 },
    };
    for (cases) |case| {
        var bus: Bus = .{ .rom = &.{}, .dispcnt = case.control, .bg_enable_ready = @truncate(case.control >> 8) };
        bus.display_registers.write(0x0400_0008, case.bgcnt);
        var waits: [timing.cycles_per_line]u8 = undefined;
        const line_start: u64 = if (case.vblank) timing.vblank_start else 32 * timing.cycles_per_line;
        for (&waits, 0..) |*wait, phase| {
            // A halfword completes one clock after its start in the absence
            // of contention. The probe's phase is the calibrated completion.
            bus.display_phase = line_start + phase - 1;
            const before = bus.bus_cycles;
            bus.instruction_bus_origin = before;
            _ = bus.readData(u16, case.address);
            bus.instruction_bus_origin = null;
            wait.* = @intCast(bus.bus_cycles - before - 1);
        }
        try std.testing.expectEqual(case.crc, std.hash.Crc32.hash(&waits));
    }
}

test "hardware sprite VRAM and OAM contention CRCs" {
    for ([_]u32{ vram_base + 0x10000, oam_base }, [_]u32{ 0x2459B90B, 0xF06A28DD }) |address, crc| {
        var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x1000 };
        for (0..128) |index| {
            const offset = index * 8;
            std.mem.writeInt(u16, bus.oam[offset..][0..2], if (index < 3) 32 else 0x0200, .little);
            if (index < 3) std.mem.writeInt(u16, bus.oam[offset + 2 ..][0..2], 0xc000 | @as(u16, @intCast(index * 64)), .little);
        }
        var waits: [timing.cycles_per_line]u8 = undefined;
        for (&waits, 0..) |*wait, phase| {
            bus.display_phase = 32 * timing.cycles_per_line + phase - 1;
            bus.sprite_timing = .{};
            const before = bus.bus_cycles;
            bus.instruction_bus_origin = before;
            _ = bus.readData(u16, address);
            bus.instruction_bus_origin = null;
            wait.* = @intCast(bus.bus_cycles - before - 1);
        }
        try std.testing.expectEqual(crc, std.hash.Crc32.hash(&waits));
    }
}

test "video word accesses and DMA writes arbitrate each halfword" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0403, .bg_enable_ready = 4, .display_phase = 33 };
    bus.instruction_bus_origin = bus.bus_cycles;
    bus.writeData(u32, vram_base, 0x1122_3344);
    try std.testing.expectEqual(@as(u64, 3), bus.bus_cycles);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), bus.readVram(u32, vram_base));
    bus.instruction_bus_origin = bus.bus_cycles;
    bus.display_phase = 33;
    const before = bus.bus_cycles;
    _ = bus.readData(u32, vram_base + 0x10000);
    try std.testing.expectEqual(@as(u64, 3), bus.bus_cycles - before);

    bus = .{ .rom = &.{}, .dispcnt = 0x0c02, .bg_enable_ready = 12, .display_phase = 31 };
    bus.instruction_bus_origin = 0;
    // Simultaneous affine backgrounds occupy all four VRAM slots until one
    // layer's pipeline ends. Waits cannot be represented by an 8-bit cost.
    _ = bus.readData(u32, vram_base);
    try std.testing.expectEqual(@as(u64, 976), bus.bus_cycles);

    bus = .{ .rom = &.{}, .dispcnt = 0x0403, .bg_enable_ready = 4 };
    bus.writeData(u32, iwram_base, 0x5566_7788);
    bus.writeData(u32, DMA.base, iwram_base);
    bus.writeData(u32, DMA.base + 4, vram_base);
    bus.writeData(u32, DMA.base + 8, 0x8400_0001);
    bus.cpu_internal_cycles += 2;
    bus.display_phase = 32;
    const start = bus.bus_cycles;
    bus.instruction_bus_origin = start;
    bus.arbitrateDma();
    try std.testing.expectEqual(@as(u64, 6), bus.bus_cycles - start);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), bus.readVram(u32, vram_base));
}
test "sprite OAM DMA arbitrates the attribute evaluation beat" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x1000 };
    bus.writeData(u32, iwram_base, 0x0200_0200);
    bus.writeData(u32, DMA.base, iwram_base);
    bus.writeData(u32, DMA.base + 4, oam_base + 8);
    bus.writeData(u32, DMA.base + 8, 0x8400_0001);
    bus.cpu_internal_cycles += 2;
    bus.display_phase = 38;
    const start = bus.bus_cycles;
    bus.instruction_bus_origin = start;
    bus.arbitrateDma();
    try std.testing.expectEqual(@as(u64, 5), bus.bus_cycles - start);
    try std.testing.expectEqual(@as(u32, 0x0200_0200), std.mem.readInt(u32, bus.oam[8..12], .little));
    try std.testing.expect(bus.sprite_timing.history);
}

fn alignDataAddress(comptime T: type, address: u32) u32 {
    comptime std.debug.assert(T == u8 or T == u16 or T == u32);
    return address & ~@as(u32, @sizeOf(T) - 1);
}

fn ewramOffset(address: u32) ?u32 {
    if (address >> 24 != ewram_base >> 24) return null;
    return address % ewram_size_bytes;
}

fn iwramOffset(address: u32) ?u32 {
    if (address >> 24 != iwram_base >> 24) return null;
    return address % iwram_size_bytes;
}

fn paletteOffset(address: u32) ?u32 {
    if (address >> 24 != palette_base >> 24) return null;
    return address % palette_size_bytes;
}

pub inline fn tryWriteOam(self: *Bus, comptime T: type, address: u32, value: T) bool {
    const offset = oamOffset(alignDataAddress(T, address)) orelse return false;
    // Byte stores are ignored throughout the OAM mirrors.
    if (T != u8) {
        if (self.spriteTimingEnabled()) self.noteSpriteMutation();
        std.mem.writeInt(T, self.oam[offset..][0..@sizeOf(T)], value, .little);
        if (self.oam_latch == .clean) self.oam_latch = .dirty;
    }
    return true;
}

fn oamOffset(address: u32) ?u32 {
    if (address >> 24 != oam_base >> 24) return null;
    return address % oam_size_bytes;
}

fn bitmapMode(self: *const Bus) bool {
    return self.dispcnt & 7 >= 3;
}

fn vramOffset(self: *const Bus, address: u32) ?u32 {
    std.debug.assert(address >> 24 == vram_base >> 24);
    const offset = address & 0x1FFFF;
    if (offset < vram_size_bytes) return offset;
    // The final 32 KiB aliases the preceding bank, except in bitmap modes
    // where the first 16 KiB of that alias reads zero and discards writes.
    if (self.bitmapMode() and offset < 0x1C000) return null;
    return offset - 0x8000;
}

fn readBios(self: *const Bus, comptime T: type, address: u32) T {
    const bios = self.bios orelse @panic("BIOS access without a BIOS image");
    return std.mem.readInt(T, bios[address..][0..@sizeOf(T)], .little);
}

fn wordLane(comptime T: type, word: u32, address: u32) T {
    const shift: u5 = @intCast((address & 3) * 8);
    return @truncate(word >> shift);
}

inline fn readRom(self: *const Bus, comptime T: type, address: u32) T {
    std.debug.assert(romWindow(address) != null);
    const offset = address & 0x01FF_FFFF;
    if (self.matrix) |*matrix| {
        if (offset < MatrixMemory.visible_size) return matrix.read(T, self.rom, offset);
        return readUnbackedRom(T, &.{}, offset);
    }
    if (offset + @sizeOf(T) <= self.rom.len) {
        return std.mem.readInt(T, self.rom[offset..][0..@sizeOf(T)], .little);
    }

    return readUnbackedRom(T, self.rom, offset);
}

noinline fn readUnbackedRom(comptime T: type, rom: []const u8, offset: u32) T {
    // 1 MiB Game Paks expose four copies inside each wait-state window.
    const mirror_size = 0x10_0000;
    const mirrored = rom.len == mirror_size;
    // Model a partial cartridge image as a zero-filled 32 MiB flash cart.
    // The file length still determines EEPROM decoding and direct-read bounds.
    const padded = rom.len != 0 and rom.len < 0x0200_0000 and !std.math.isPowerOfTwo(rom.len);
    var result: T = 0;
    for (0..@sizeOf(T)) |index| {
        const byte_offset = offset + @as(u32, @intCast(index));
        const source_offset = if (mirrored and byte_offset < 4 * mirror_size)
            byte_offset & (mirror_size - 1)
        else
            byte_offset;
        const byte = if (source_offset < rom.len)
            rom[source_offset]
        else if (padded)
            0
        else
            unbackedRomByte(rom_base + byte_offset);
        result |= @as(T, byte) << @intCast(index * 8);
    }
    return result;
}

fn romWindow(address: u32) ?u2 {
    if (address < rom_base or address >= 0x0E00_0000) return null;
    return @intCast((address - rom_base) >> 25);
}

fn unbackedRomByte(address: u32) u8 {
    const halfword_address: u16 = @truncate(address >> 1);
    const shift: u4 = @intCast((address & 1) * 8);
    return @truncate(halfword_address >> shift);
}

test "Thumb BIOS fetches latch whole words for protected reads at every width" {
    const bios = comptime blk: {
        var bytes: [bios_size_bytes]u8 = @splat(0);
        bytes[0..4].* = .{ 0x11, 0x22, 0x33, 0x44 };
        bytes[4..8].* = .{ 0x55, 0x66, 0x77, 0x88 };
        break :blk bytes;
    };
    var bus: Bus = .{ .rom = &.{ 1, 2, 3, 4 }, .bios = &bios };
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, 0));
    try std.testing.expectEqual(@as(u16, 0x2211), bus.fetch16(0, .nonsequential));
    try std.testing.expectEqual(@as(u8, 0x22), bus.readData(u8, 5));
    try std.testing.expectEqual(@as(u16, 0x4433), bus.fetch16(2, .sequential));
    try std.testing.expectEqual(@as(u16, 0x6655), bus.fetch16(4, .sequential));
    try std.testing.expectEqual(@as(u32, 0x0403_0201), bus.fetch32(rom_base, .nonsequential));
    try std.testing.expectEqual(@as(u32, 0x8877_6655), bus.readData(u32, 0));
    try std.testing.expectEqual(@as(u16, 0x8877), bus.readData(u16, 2));
    try std.testing.expectEqual(@as(u8, 0x66), bus.readData(u8, bios_size_bytes - 3));
}

test "unbacked Game Pak data follows the halfword address on each byte lane" {
    var bus: Bus = .{ .rom = &.{ 0x11, 0x22, 0x33, 0x44 } };
    try std.testing.expectEqual(@as(u32, 0x0283_0282), bus.readData(u32, rom_base + 0x504));
    try std.testing.expectEqual(@as(u8, 0x82), bus.readData(u8, rom_base + 0x504));
    try std.testing.expectEqual(@as(u8, 0x02), bus.readData(u8, rom_base + 0x505));
    try std.testing.expectEqual(@as(u16, 0x0283), bus.fetch16(rom_base + 0x506, .sequential));
}

test "partial Game Pak images have a zero-filled tail in every wait-state window" {
    var bus: Bus = .{ .rom = &.{ 1, 2, 3, 4, 5 } };
    for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }) |window| {
        try std.testing.expectEqual(@as(u32, 5), bus.readData(u32, window + 4));
        try std.testing.expectEqual(@as(u8, 0), bus.readData(u8, window + 5));
        try std.testing.expectEqual([2]u32{ 5, 0 }, bus.fetchThumbPair(window + 4));
        try std.testing.expectEqual([2]u32{ 5, 0 }, bus.fetchArmPair(window + 4));
        try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, window + 0x01FF_FFFE));
    }
}

test "1 MiB Game Pak mirrors stop after four copies in each wait-state window" {
    const image_size = 0x10_0000;
    const rom = try std.testing.allocator.alloc(u8, image_size);
    defer std.testing.allocator.free(rom);
    rom[0x200..][0..4].* = .{ 0x12, 0x34, 0x56, 0x78 };

    var bus: Bus = .{ .rom = rom };
    for ([_]u32{ 0x0800_0000, 0x0A00_0000, 0x0C00_0000 }) |window| {
        for (0..4) |copy| {
            const address = window + @as(u32, @intCast(copy)) * image_size + 0x200;
            try std.testing.expectEqual(@as(u8, 0x34), bus.readData(u8, address + 1));
            try std.testing.expectEqual(@as(u16, 0x7856), bus.readData(u16, address + 2));
            try std.testing.expectEqual(@as(u32, 0x7856_3412), bus.readData(u32, address));
            try std.testing.expectEqual(@as(u32, 0x7856_3412), bus.fetch32(address, .nonsequential));
        }
        const unbacked = window + 4 * image_size + 0x200;
        try std.testing.expectEqual(@as(u32, 0x0101_0100), bus.readData(u32, unbacked));
        try std.testing.expectEqual(@as(u16, 0x0101), bus.fetch16(unbacked + 2, .sequential));
    }
}

test "plain ROM stores consume bus cycles and preserve the image" {
    var bus: Bus = .{ .rom = &.{ 0x11, 0x22, 0x33, 0x44 } };
    bus.writeData(u16, rom_base, 0xABCD);
    try std.testing.expectEqual(@as(u64, 5), bus.bus_cycles);
    try std.testing.expectEqual(@as(u16, 0x2211), bus.readData(u16, rom_base));
    bus.writeData(u16, 0, 0xABCD);
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, 0));
}

test "stores above the memory map consume bus cycles and leave open bus unchanged" {
    var bus: Bus = .{ .rom = &.{}, .prefetch_word = 0xAABB_CCDD };
    bus.writeData(u8, unused_high_base, 0x12);
    bus.writeData(u16, 0xFC0A_EE18, 0x3456);
    bus.writeData(u32, 0xFFFF_FFFF, 0x789A_BCDE);
    try std.testing.expectEqual(@as(u64, 3), bus.bus_cycles);
    try std.testing.expect(bus.next_fetch_nonsequential);
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), bus.readData(u32, 0xFC0A_EE18));
}

test "unused I/O stores consume cycles without driving open bus" {
    var bus: Bus = .{ .rom = &.{}, .prefetch_word = 0xAABB_CCDD };
    const address = 0x04B0_1C1C;
    bus.writeData(u8, address, 0xAB);
    bus.writeData(u16, address, 0x1234);
    bus.writeData(u32, address, 0x12345678);
    try std.testing.expectEqual(@as(u64, 3), bus.bus_cycles);
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), bus.readData(u32, address));
}

test "pipeline refills outside code regions use bus reads" {
    var bus: Bus = .{ .rom = &.{}, .prefetch_word = 0xAABB_CCDD };
    try std.testing.expectEqual([2]u32{ 0xAABB_CCDD, 0xAABB_CCDD }, bus.fetchArmPair(0xFFFF_FFF8));
    try std.testing.expectEqual(@as(u64, 2), bus.bus_cycles);
    bus.writeData(u32, palette_base, 0x1122_3344);
    try std.testing.expectEqual([2]u32{ 0x3344, 0x1122 }, bus.fetchThumbPair(palette_base));
    try std.testing.expectEqual(@as(u32, 0x1122_1122), bus.prefetch_word);
}

test "unused I/O reads return open bus lanes and charge for each access" {
    var bus: Bus = .{ .rom = &.{}, .prefetch_word = 0xAABB_CCDD };
    // The high address hits the same unmapped I/O path as a Thumb word load.
    const address = 0x0429_0430;
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), bus.readData(u32, address));
    try std.testing.expectEqual(@as(u16, 0xAABB), bus.readData(u16, address + 2));
    try std.testing.expectEqual(@as(u8, 0xCC), bus.readData(u8, address + 1));
    bus.dma_bus_word = 0x1234_5678;
    try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, address));
    try std.testing.expectEqual(@as(u64, 4), bus.bus_cycles);
    try std.testing.expect(bus.next_fetch_nonsequential);
}

test "WAITCNT masks reserved bits and exposes the prefetch enable bit" {
    var bus: Bus = .{ .rom = &.{} };
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, waitcnt_address));
    try std.testing.expect(!bus.prefetchEnabled());
    bus.writeData(u16, waitcnt_address, 0xFFFF);
    try std.testing.expectEqual(@as(u16, 0x5FFF), bus.readData(u16, waitcnt_address));
    try std.testing.expect(bus.prefetchEnabled());
}

test "IRQ requests latch while masked and IF acknowledges only written ones" {
    var bus: Bus = .{ .rom = &.{} };
    bus.requestInterrupt(0b11);
    try std.testing.expectEqual(@as(u16, 3), bus.readData(u16, if_address));
    try std.testing.expect(!bus.irqLine());

    bus.writeData(u16, ime_address, 1);
    try std.testing.expect(!bus.irqLine());
    bus.writeData(u16, ie_address, 1);
    try std.testing.expect(bus.irqLine());
    bus.writeData(u16, if_address, 0);
    try std.testing.expect(bus.irqLine());
    bus.writeData(u32, ie_address, 0x0001_C001);
    try std.testing.expectEqual(@as(u32, 0x0002_0001), bus.readData(u32, ie_address));
    try std.testing.expect(!bus.irqLine());
}

test "IRQ control byte lanes preserve adjacent state and charge the data beat" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, waitcnt_address, waitcnt_prefetch_enable);
    bus.writeData(u16, ie_address, 0x0123);
    bus.requestInterrupt(0x3456);
    bus.cartridge_prefetch = .{ .halfword_cycles = 3, .next_address = rom_base + 8 };
    bus.next_rom_data_address = rom_base + 4;
    bus.next_fetch_nonsequential = false;
    const before = bus.bus_cycles;
    bus.writeData(u8, ie_address + 1, 0xFF);
    bus.writeData(u8, if_address + 1, 0x14);
    try std.testing.expectEqual(@as(u32, 0x2056_3F23), bus.readData(u32, ie_address + 2));
    try std.testing.expectEqual(before + 3, bus.bus_cycles);
    try std.testing.expectEqual(@as(u8, 3), bus.cartridge_prefetch.progress);
    try std.testing.expect(bus.next_fetch_nonsequential);
    try std.testing.expectEqual(null, bus.next_rom_data_address);
    // A write to the unused high halfword beside WAITCNT leaves the FIFO running.
    bus.writeData(u16, waitcnt_address + 2, 0xFFFF);
    try std.testing.expectEqual(@as(u8, 4), bus.cartridge_prefetch.progress);
    try std.testing.expectEqual(waitcnt_prefetch_enable, bus.waitcnt);
}

test "IME shares bit zero across access widths and ignores other bits" {
    var bus: Bus = .{ .rom = &.{} };
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, ime_address));

    bus.writeData(u32, ime_address, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u16, 1), bus.readData(u16, ime_address));
    try std.testing.expectEqual(@as(u32, 1), bus.readData(u32, ime_address));

    bus.writeData(u16, ime_address, 0xFFFE);
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, ime_address));

    bus.writeData(u8, ime_address, 1);
    try std.testing.expectEqual(@as(u16, 1), bus.readData(u16, ime_address));
}

test "Thumb fetch reads two bytes at a halfword offset" {
    var bus: Bus = .{ .rom = &.{ 0x00, 0x20, 0x2A, 0x21 } };
    try std.testing.expectEqual(@as(u16, 0x212A), bus.fetch16(rom_base + 2, .sequential));
    try std.testing.expectEqual(@as(u64, 3), bus.rom_fetch_cycles);
    _ = bus.fetch16(rom_base, .sequential);
    try std.testing.expectEqual(@as(u64, 8), bus.rom_fetch_cycles);
}

test "branch refill reuses the active Game Pak prefetch head for both opcodes" {
    const rom = [_]u8{ 0x11, 0x22, 0x33, 0x44 } ** 4;
    const address = rom_base + 4;
    inline for (.{ u16, u32 }) |T| {
        for ([_]u8{ 0, 1, 8 }) |progress| {
            var bus: Bus = .{
                .rom = &rom,
                .waitcnt = 0x4014,
                .cartridge_prefetch = .{ .next_address = address, .halfword_cycles = 2, .progress = progress },
            };
            var reference = bus;
            const expected = if (T == u16)
                [2]u32{ reference.fetch16(address, .nonsequential), reference.fetch16(address + 2, .sequential) }
            else
                [2]u32{ reference.fetch32(address, .nonsequential), reference.fetch32(address + 4, .sequential) };
            const actual = if (T == u16) bus.fetchThumbPair(address) else bus.fetchArmPair(address);
            try std.testing.expectEqual(expected, actual);
            try std.testing.expectEqualDeep(reference, bus);
            const clocks: u64 = switch (progress) {
                0 => if (T == u16) 6 else 10,
                1 => if (T == u16) 3 else 7,
                8 => 2,
                else => unreachable,
            };
            try std.testing.expectEqual(clocks, bus.bus_cycles);
        }
    }
}

test "Thumb branch refill matches two bus beats across Game Pak boundaries" {
    var rom = [_]u8{0} ** 0x20005;
    rom[2..6].* = .{ 0x01, 0x23, 0x45, 0x67 };
    rom[0x1fffe..][0..6].* = .{ 0x89, 0xAB, 0xCD, 0xEF, 0x12, 0x34 };

    for ([_]u16{ 0, 0x4317 }) |waitcnt| {
        for ([_]u32{ 0x0800_0002, 0x0A01_FFFE, 0x0C02_0000, 0x0802_0002 }) |pc| {
            var bus: Bus = .{ .rom = &rom, .waitcnt = waitcnt };
            _ = bus.fetch16(pc, .nonsequential);
            // Branch away while the old FIFO is just about to complete a beat.
            if (bus.prefetchEnabled()) {
                bus.cartridge_prefetch.advance(bus.cartridge_prefetch.halfword_cycles - 1);
            }
            try expectThumbRefill(&bus, pc);
        }
    }

    // Immediate DMA becomes eligible between the two halves of a refill.
    var bus: Bus = .{ .rom = &rom };
    bus.writeData(u16, iwram_base, 0x1234);
    bus.writeData(u32, DMA.base, iwram_base);
    bus.writeData(u32, DMA.base + 4, ewram_base);
    bus.writeData(u32, DMA.base + 8, 0x8000_0001);
    try expectThumbRefill(&bus, rom_base + 2);
    try std.testing.expectEqual(@as(u16, 0x1234), bus.readData(u16, ewram_base));
}

fn expectThumbRefill(bus: *Bus, pc: u32) !void {
    var reference = bus.*;
    const first = reference.fetch16(pc, .nonsequential);
    const second = reference.fetch16(pc + 2, .sequential);
    try std.testing.expectEqual([2]u32{ first, second }, bus.fetchThumbPair(pc));
    try std.testing.expectEqualDeep(reference, bus.*);
}

test "sequential Thumb fetch charges buffered hits across the end of a ROM image" {
    var bus: Bus = .{ .rom = &.{ 0, 0, 0x34, 0x12, 0xAB } };
    bus.writeData(u16, waitcnt_address, waitcnt_prefetch_enable);
    _ = bus.fetch16(rom_base, .nonsequential);
    bus.cartridge_prefetch.advance(6);
    const before = bus.bus_cycles;
    try std.testing.expectEqual(@as(u16, 0x1234), bus.fetch16(rom_base + 2, .sequential));
    try std.testing.expectEqual(@as(u32, 0x1234_1234), bus.prefetch_word);
    try std.testing.expectEqual(@as(u16, 0x00AB), bus.fetch16(rom_base + 4, .sequential));
    try std.testing.expectEqual(before + 2, bus.bus_cycles);
}

test "ROM data reads align to their transfer width without rotating" {
    var bus: Bus = .{ .rom = &.{ 0x11, 0x22, 0x33, 0x44 } };
    const address = rom_base + 3;
    try std.testing.expectEqual(@as(u8, 0x44), bus.readData(u8, address));
    try std.testing.expectEqual(@as(u16, 0x4433), bus.readData(u16, address));
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.readData(u32, address));
}

test "writes to the unused timer to serial gap leave bus state unchanged" {
    // Exercise every transfer width used by BIOS register clearing loops.
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, ie_address, 3);
    for (0x0400_0110..0x0400_0120) |address| {
        bus.writeData(u8, @intCast(address), 0xFF);
        bus.writeData(u16, @intCast(address), 0xFFFF);
        bus.writeData(u32, @intCast(address), 0xFFFF_FFFF);
    }
    try std.testing.expectEqual(@as(u16, 3), bus.irq_enable);
    try std.testing.expectEqual(@as(u64, 0), bus.iwram_data_cycles);
    try std.testing.expect(bus.next_fetch_nonsequential);
}

test "bus routes serial registers across access widths" {
    // Verify dispatch and CPU alignment without involving a ROM or BIOS.
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, Serial.base + 8, 0x1000);
    bus.writeData(u32, Serial.base, 0x1234_5678);
    bus.writeData(u8, Serial.base + 1, 0xAB);
    try std.testing.expectEqual(@as(u16, 0xAB78), bus.readData(u16, Serial.base));
    try std.testing.expectEqual(@as(u32, 0x1234_AB78), bus.readData(u32, Serial.base));
}

test "display control word writes include the green swap register" {
    // BIOS block stores use words across adjacent 16-bit display registers.
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, dispcnt_address, 0xFFFF_0403);
    try std.testing.expectEqual(@as(u16, 0x0403), bus.readData(u16, dispcnt_address));
    try std.testing.expectEqual(@as(u32, 0x0001_0403), bus.readData(u32, dispcnt_address));
    bus.writeData(u16, dispcnt_address + 2, 2);
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, dispcnt_address + 2));
}

test "BIOS display reset word stores and byte updates preserve status" {
    // Exercise the complete display reset span, including read-only and unused addresses.
    var bus: Bus = .{ .rom = &.{} };
    bus.advanceDevices(0, timing.vblank_start);
    for (0..0x60 / 4) |index| {
        bus.writeData(u32, dispcnt_address + @as(u32, @intCast(index * 4)), 0);
    }
    try std.testing.expectEqual(@as(u16, 1), bus.dispstat);
    bus.writeData(u8, dispcnt_address + 1, 4);
    bus.writeData(u8, dispcnt_address, 3);
    try std.testing.expectEqual(@as(u16, 0x0403), bus.dispcnt);
    bus.writeData(u8, 0x0400_0011, 0xFF);
    try std.testing.expectEqual(@as(u16, 0x0100), bus.display_registers.values[4]);
}

test "system control byte lanes preserve masks and acknowledge only written IF bits" {
    var bus: Bus = .{ .rom = &.{} };
    bus.requestInterrupt(0x3FFF);
    bus.writeData(u8, if_address + 1, 1);
    try std.testing.expectEqual(@as(u16, 0x3EFF), bus.readData(u16, if_address));
    bus.writeData(u8, ie_address + 1, 0xFF);
    bus.writeData(u8, ie_address, 0x55);
    try std.testing.expectEqual(@as(u16, 0x3F55), bus.readData(u16, ie_address));
    bus.writeData(u32, waitcnt_address, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x5FFF), bus.readData(u32, waitcnt_address));
    bus.writeData(u8, waitcnt_address, 0);
    try std.testing.expectEqual(@as(u16, 0x5F00), bus.readData(u16, waitcnt_address));
    bus.writeData(u32, ime_address, 1);
    bus.writeData(u8, ime_address + 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), bus.readData(u32, ime_address));
}

test "BIOS DMA reset stores reach every channel and the unused trailing gap" {
    // Word stores must route to channels without accidentally touching timers.
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, DMA.base, 0x0300_1234);
    bus.writeData(u16, DMA.base + 10, 0x4000);
    try std.testing.expectEqual(@as(u16, 0x4000), bus.readData(u16, DMA.base + 10));
    for (0..(0x100 - 0xB0) / 4) |index| {
        bus.writeData(u32, DMA.base + @as(u32, @intCast(index * 4)), 0);
    }
    for (bus.dma.channels) |channel| {
        try std.testing.expectEqualDeep(DMA.Channel{}, channel);
    }
}

test "immediate DMA waits for two clocks and lets an in-flight CPU read finish" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, iwram_base, 0x1234);
    bus.writeData(u32, DMA.base, iwram_base);
    bus.writeData(u32, DMA.base + 4, ewram_base);
    bus.writeData(u32, DMA.base + 8, 0x8000_0001);

    // The one-clock IWRAM read leaves one startup clock outstanding. The
    // following three-clock EWRAM read owns the bus until it completes.
    _ = bus.readData(u16, iwram_base);
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, ewram_base));
    try std.testing.expectEqual(@as(u16, 0x1234), bus.readData(u16, ewram_base));
}

test "immediate DMA overlaps CPU internal clocks after its request becomes ready" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, iwram_base, 0x1234);
    bus.writeData(u32, DMA.base, iwram_base);
    bus.writeData(u32, DMA.base + 4, ewram_base);
    bus.writeData(u32, DMA.base + 8, 0x8000_0001);

    _ = bus.readData(u16, iwram_base);
    const before = bus.bus_cycles;
    try std.testing.expectEqual(@as(u64, 1), bus.finishCpuInternalCycles(4));
    try std.testing.expectEqual(@as(u64, 6), bus.bus_cycles - before);
    try std.testing.expectEqual(@as(u64, 1), bus.cpu_internal_cycles);
    try std.testing.expectEqual(@as(u16, 0x1234), bus.readData(u16, ewram_base));
    try std.testing.expectEqual(@as(u64, 1), bus.finishCpuInternalCycles(1));
}

test "DMA shares the Game Pak burst between writes and reads" {
    // The community burst-into-tears ROM crosses from OAM to ROM while
    // the destination crosses in the opposite direction. Test both widths.
    const rom = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc };
    inline for (.{ u16, u32 }) |T| {
        var bus: Bus = .{ .rom = &rom };
        const channel = DMA.end - 12;
        bus.writeData(u32, channel, rom_base - @sizeOf(T));
        bus.writeData(u32, channel + 4, rom_base);
        const control: u32 = if (T == u16) 0x8020_0003 else 0x8420_0003;
        bus.writeData(u32, channel + 8, control);
        bus.cpu_internal_cycles += 2;
        const before = bus.bus_cycles;
        bus.arbitrateDma();
        try std.testing.expectEqual(@as(u64, if (T == u16) 16 else 25), bus.bus_cycles - before);
        try std.testing.expectEqual(std.mem.readInt(T, rom[@sizeOf(T)..][0..@sizeOf(T)], .little), bus.readData(T, rom_base - @sizeOf(T)));
        try std.testing.expectEqual(std.mem.readInt(T, rom[2 * @sizeOf(T) ..][0..@sizeOf(T)], .little), bus.readData(T, rom_base - 2 * @sizeOf(T)));
        try std.testing.expectEqual(rom_base + 2 * @sizeOf(T), bus.dma.channels[3].next_source);
    }
}

test "decrementing DMA follows the requested region and page during a Game Pak burst" {
    // The 128kb-boundary hardware probe distinguishes a decrement across
    // the ROM/OAM boundary from a decrement into the preceding ROM page.
    const rom = [_]u8{0} ** 32;
    for ([_]struct { source: u32, cycles: u64 }{
        .{ .source = rom_base + 8, .cycles = 27 },
        .{ .source = rom_base + 0x20000, .cycles = 34 },
        .{ .source = rom_base + 0x20008, .cycles = 32 },
    }) |case| {
        var bus: Bus = .{ .rom = &rom };
        bus.writeData(u32, rom_base - 4, 0x1234_5678);
        const channel = DMA.end - 12;
        bus.writeData(u32, channel, case.source);
        bus.writeData(u32, channel + 4, iwram_base);
        bus.writeData(u32, channel + 8, 0x8480_0004);
        bus.cpu_internal_cycles += 2;
        const before = bus.bus_cycles;
        bus.arbitrateDma();
        try std.testing.expectEqual(case.cycles, bus.bus_cycles - before);
        try std.testing.expectEqual(case.source - 16, bus.dma.channels[3].next_source);
        if (case.source == rom_base + 8) {
            try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, iwram_base + 12));
        }
    }
}

test "fixed ROM DMA at the last word of a page restarts each beat" {
    // DMA_ROM_Fixed measures the repeated nonsequential wait at this address.
    var bus: Bus = .{ .rom = &.{} };
    const channel = DMA.base + 12;
    bus.writeData(u32, channel, rom_base + 0x1fffc);
    bus.writeData(u32, channel + 4, iwram_base);
    bus.writeData(u32, channel + 8, 0x8540_0004);
    bus.cpu_internal_cycles += 2;
    const before = bus.bus_cycles;
    bus.arbitrateDma();
    // Four nonsequential word reads, four IWRAM writes, entry and exit.
    try std.testing.expectEqual(@as(u64, 38), bus.bus_cycles - before);
    try std.testing.expectEqual(rom_base + 0x1fffc, bus.dma.channels[1].next_source);
}

test "contiguous DMA copies match individual bus beats and open bus" {
    const rom = comptime blk: {
        var bytes: [0x20040]u8 = @splat(0);
        for (0x1ffb0..bytes.len) |index| bytes[index] = @truncate(index * 7);
        break :blk bytes;
    };
    inline for ([_]type{ u16, u32 }) |T| {
        for ([_]struct { source: u32, destination: u32, control: u16 }{
            .{ .source = rom_base + 0x1fff0, .destination = iwram_base + 0x8200, .control = 0x80 },
            .{ .source = rom_base + 0x1fff0, .destination = iwram_base + 0x7ff0, .control = 0 },
            .{ .source = rom_base + 0x1ffb0, .destination = ewram_base + 0x40200, .control = 0 },
            .{ .source = iwram_base + 8, .destination = oam_base + 0x408, .control = 0x60 },
            .{ .source = ewram_base + 8, .destination = oam_base + 0x420, .control = 0 },
            .{ .source = iwram_base + 8, .destination = oam_base + 0x3f8, .control = 0 },
        }) |case| {
            const index = 3;
            var bus: Bus = .{
                .rom = &rom,
                .waitcnt = 0x4574,
                .cartridge_prefetch = .{ .next_address = rom_base + 6, .halfword_cycles = 2, .progress = 2 },
                .oam_latch = .clean,
            };
            @memcpy(bus.iwram[8..72], rom[0x1ffb0..][0..64]);
            @memcpy(bus.ewram[8..72], rom[0x1ffc0..][0..64]);
            const channel: DMA.Channel = .{
                .source = case.source,
                .destination = case.destination,
                .next_source = case.source,
                .next_destination = case.destination,
                .count = 16,
                .latched_count = 16,
                .control = DMA.enable | case.control | (if (T == u32) @as(u16, 0x400) else 0),
            };
            bus.dma.channels[index] = channel;
            var reference = bus;
            reference.dma.channels[index].control &= ~DMA.enable;
            reference.dma_active = true;
            reference.bus_cycles += 1;
            reference.cartridge_prefetch.advance(1);
            reference.transferDma(T, index, channel, false, reference.bus_cycles);
            reference.bus_cycles += 1;
            reference.cartridge_prefetch.advance(1);
            reference.dma_active = false;

            bus.runDma(.immediate);
            try std.testing.expectEqualDeep(reference, bus);
        }
    }
}

// Unit tests drive display edges directly, then grant the request at its deadline.
fn serviceDisplayDma(bus: *Bus) void {
    const ready = bus.immediate_dma_at.?;
    const remaining = ready -| (bus.bus_cycles + bus.cpu_internal_cycles);
    bus.cpu_internal_cycles += remaining;
    bus.advanceWithinDisplayInterval(remaining);
    bus.arbitrateDma();
}

test "HBlank DMA repeats with a running source and a reloaded destination" {
    var bus: Bus = .{ .rom = &.{} };
    const channel = DMA.end - 12;
    bus.writeData(u32, iwram_base, 0x5678_1234);
    bus.writeData(u32, channel, iwram_base);
    bus.writeData(u32, channel + 4, palette_base);
    // DMA3 transfers one halfword on each visible HBlank, reloading the destination.
    bus.writeData(u32, channel + 8, 0xE260_0001);

    bus.advanceDevices(0, timing.hblank_start - 1);
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, palette_base));
    bus.advanceDevices(timing.hblank_start - 1, 1);
    try std.testing.expectEqual(@as(u4, 8), bus.display_dma_requests);
    try std.testing.expectEqual(bus.bus_cycles + bus.cpu_internal_cycles + 2, bus.immediate_dma_at.?);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, bus.palette[0..2], .little));
    serviceDisplayDma(&bus);
    try std.testing.expectEqual(@as(u16, 0x1234), bus.readData(u16, palette_base));
    try std.testing.expectEqual(@as(u16, 1 << 11), bus.irq_flags);
    bus.advanceDevices(bus.display_phase, timing.hblank_start + timing.cycles_per_line - bus.display_phase);
    serviceDisplayDma(&bus);
    try std.testing.expectEqual(@as(u16, 0x5678), bus.readData(u16, palette_base));
    try std.testing.expect(bus.readData(u16, channel + 10) & DMA.enable != 0);

    bus.advanceDevices(timing.vblank_start, timing.hblank_start);
    try std.testing.expectEqual(@as(u16, 0x5678), bus.readData(u16, palette_base));
}

test "video DMA3 transfers programmed halfwords on lines 2 through 161" {
    var bus: Bus = .{ .rom = &.{} };
    const channel = DMA.end - 12;
    bus.writeData(u32, iwram_base, 0x5678_1234);
    bus.writeData(u32, channel, iwram_base);
    bus.writeData(u32, channel + 4, palette_base);
    // Repeat one halfword, reload the destination, request DMA3 IRQ.
    bus.writeData(u32, channel + 8, 0xF260_0001);

    const first = 2 * timing.cycles_per_line;
    // An enable during the active window waits until the following frame.
    bus.advanceDevices(0, first);
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, palette_base));
    const arm = 163 * timing.cycles_per_line;
    bus.advanceDevices(first, arm - first);
    try std.testing.expect(bus.video_dma_armed);
    bus.advanceDevices(arm, timing.cycles_per_frame - arm + first - 1);
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, palette_base));
    bus.advanceDevices(first - 1, 1);
    try std.testing.expectEqual(@as(u4, 8), bus.display_dma_requests);
    try std.testing.expectEqual(bus.bus_cycles + bus.cpu_internal_cycles + 5, bus.immediate_dma_at.?);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, bus.palette[0..2], .little));
    bus.runDma(.special);
    try std.testing.expectEqual(iwram_base, bus.dma.channels[3].next_source);
    serviceDisplayDma(&bus);
    try std.testing.expectEqual(@as(u16, 0x1234), bus.readData(u16, palette_base));
    try std.testing.expectEqual(@as(u16, 1 << 11), bus.irq_flags);
    bus.runDma(.special); // A sound request must not run video DMA.
    try std.testing.expectEqual(iwram_base + 2, bus.dma.channels[3].next_source);
    bus.advanceDevices(bus.display_phase, 3 * timing.cycles_per_line - bus.display_phase);
    serviceDisplayDma(&bus);
    try std.testing.expectEqual(@as(u16, 0x5678), bus.readData(u16, palette_base));
    try std.testing.expect(bus.videoDmaEnabled());
    const last = 161 * timing.cycles_per_line;
    for (4..162) |line| {
        bus.advanceDevices(bus.display_phase, line * timing.cycles_per_line - bus.display_phase);
        serviceDisplayDma(&bus);
    }
    try std.testing.expectEqual(iwram_base + 320, bus.dma.channels[3].next_source);
    try std.testing.expect(bus.videoDmaEnabled());
    bus.advanceDevices(bus.display_phase, last + timing.cycles_per_line - bus.display_phase);
    try std.testing.expect(!bus.videoDmaEnabled());
    try std.testing.expect(!bus.video_dma_armed);
    try std.testing.expectEqual(iwram_base + 320, bus.dma.channels[3].next_source);
}

test "video DMA3 without repeat uses its programmed word count once" {
    var bus: Bus = .{ .rom = &.{} };
    const channel = DMA.end - 12;
    bus.writeData(u32, iwram_base, 0x1234_5678);
    bus.writeData(u32, iwram_base + 4, 0x9ABC_DEF0);
    bus.writeData(u32, channel, iwram_base);
    bus.writeData(u32, channel + 4, ewram_base);
    bus.writeData(u32, channel + 8, 0xB400_0002);
    const arm = 163 * timing.cycles_per_line;
    bus.advanceDevices(0, arm);
    bus.advanceDevices(arm, timing.cycles_per_frame - arm + 2 * timing.cycles_per_line);
    serviceDisplayDma(&bus);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), bus.readData(u32, ewram_base));
    try std.testing.expectEqual(@as(u32, 0x9ABC_DEF0), bus.readData(u32, ewram_base + 4));
    try std.testing.expect(!bus.videoDmaEnabled());
    bus.advanceDevices(2 * timing.cycles_per_line, timing.cycles_per_line);
    try std.testing.expectEqual(ewram_base + 8, bus.dma.channels[3].next_destination);
}

test "VBlank DMA3 with reserved source mode repeats IWRAM and bursts through ROM" {
    inline for (.{ u16, u32 }) |T| {
        const rom = [_]u8{ 0x34, 0x12, 0x78, 0x56, 0xcd, 0xab, 0x01, 0xef };
        for ([_]u32{ rom_base, iwram_base }) |source| {
            var bus: Bus = .{ .rom = &rom };
            const channel = DMA.end - 12;
            const destination = ewram_base;
            const first = std.mem.readInt(T, rom[0..@sizeOf(T)], .little);
            const second = std.mem.readInt(T, rom[@sizeOf(T)..][0..@sizeOf(T)], .little);
            if (source == iwram_base) {
                bus.writeData(T, source, first);
                bus.writeData(T, source + @sizeOf(T), second);
            }
            bus.writeData(u32, channel, source);
            bus.writeData(u32, channel + 4, destination);
            const control: u16 = if (T == u16) 0xD1E0 else 0xD5E0;
            bus.writeData(u32, channel + 8, @as(u32, control) << 16 | 2);

            bus.advanceDevices(0, timing.vblank_start - 1);
            try std.testing.expectEqual(@as(T, 0), bus.readData(T, destination));
            bus.advanceDevices(timing.vblank_start - 1, 1);
            serviceDisplayDma(&bus);
            try std.testing.expectEqual(first, bus.readData(T, destination));
            try std.testing.expectEqual(if (source == rom_base) second else first, bus.readData(T, destination + @sizeOf(T)));
            try std.testing.expectEqual(source, bus.dma.channels[3].next_source);
            try std.testing.expectEqual(destination, bus.dma.channels[3].next_destination);
            try std.testing.expectEqual(control & ~DMA.enable, bus.readData(u16, channel + 10));
            try std.testing.expectEqual(@as(u16, 1 << 11), bus.irq_flags);
        }
    }
}

test "DMA3 beats into a bitmap VRAM hole still consume cycles and update the latch" {
    inline for (.{ u16, u32 }) |T| {
        var bus: Bus = .{ .rom = &.{} };
        const channel = DMA.end - 12;
        const destination = vram_base + 0x18000 - @sizeOf(T);
        bus.writeData(u16, dispcnt_address, 3);
        bus.writeData(u16, vram_base + 0x10000, 0xABCD);
        bus.writeData(T, iwram_base, 0x1234);
        bus.writeData(T, iwram_base + @sizeOf(T), 0x5678);
        bus.writeData(u32, channel, iwram_base);
        bus.writeData(u32, channel + 4, destination);
        bus.writeData(u32, channel + 8, if (T == u16) 0x8000_0002 else 0x8400_0002);
        _ = bus.readData(u16, ewram_base); // Let the startup delay expire.

        const before = bus.bus_cycles;
        bus.arbitrateDma();
        try std.testing.expectEqual(@as(u64, if (T == u16) 6 else 8), bus.bus_cycles - before);
        try std.testing.expectEqual(@as(?u32, if (T == u16) 0x5678_5678 else 0x5678), bus.dma_bus_word);
        try std.testing.expectEqual(@as(T, 0x1234), bus.readData(T, destination));
        try std.testing.expectEqual(@as(T, 0), bus.readData(T, vram_base + 0x18000));
        try std.testing.expectEqual(@as(T, 0xABCD), bus.readData(T, vram_base + 0x10000));
    }
}

test "DMA3 writes and reads both EEPROM capacities over the Game Pak bus" {
    const TestDma = struct {
        fn transfer(bus: *Bus, source: u32, destination: u32, count: u32) void {
            const channel = DMA.end - 12;
            bus.writeData(u32, channel, source);
            bus.writeData(u32, channel + 4, destination);
            bus.writeData(u32, channel + 8, 0x8000_0000 | count);
            _ = bus.readData(u32, ewram_base); // DMA becomes ready during this CPU access.
            bus.arbitrateDma();
        }

        fn encode(bus: *Bus, value: u128, count: u32) void {
            for (0..count) |index| {
                const bit = value >> @intCast(count - 1 - index);
                bus.writeData(u16, ewram_base + 2 * @as(u32, @intCast(index)), @truncate(bit & 1));
            }
        }
    };
    const port: u32 = 0x0D00_0000;
    const payload: u64 = 0x0102_0304_0506_0708;
    for ([_]u32{ 6, 14 }) |address_bits| {
        var bus: Bus = .{ .rom = &.{ 1, 2, 3 }, .save = .{ .kind = .eeprom } };
        const block: u128 = if (address_bits == 6) 63 else 1023;
        const command = (@as(u128, 2) << @intCast(address_bits)) | block;
        const write_count = 67 + address_bits;
        TestDma.encode(&bus, (command << 65) | (@as(u128, payload) << 1), write_count);
        bus.instruction_bus_origin = bus.bus_cycles;
        TestDma.transfer(&bus, ewram_base, port, write_count);
        // The bus release cycle follows the final command bit.
        const transfer = bus.bus_cycles - bus.instruction_bus_origin.? - 1;
        bus.instruction_bus_origin = null;
        bus.advanceDevices(0, transfer + 108_368 - 1);
        try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, port));
        bus.advanceDevices(bus.display_phase, 1);
        try std.testing.expectEqual(@as(u16, 1), bus.readData(u16, port));
        try std.testing.expectEqual(if (address_bits == 6) @as(usize, 512) else 8192, bus.save.bytes().len);

        const read_count = 3 + address_bits;
        for ([_]u128{ 0, 1 }) |trailing_bit| {
            const read_command = (@as(u128, 3) << @intCast(address_bits)) | block;
            TestDma.encode(&bus, (read_command << 1) | trailing_bit, read_count);
            TestDma.transfer(&bus, ewram_base, port, read_count);
            TestDma.transfer(&bus, port, iwram_base, 68);
            var received: u64 = 0;
            for (4..68) |index| {
                const bit = bus.readData(u16, iwram_base + 2 * @as(u32, @intCast(index)));
                received = (received << 1) | bit;
            }
            try std.testing.expectEqual(payload, received);
        }
    }
}

test "keypad polling tracks the input lanes once per sample" {
    var bus: Bus = .{ .rom = &.{} };
    for ([_]u32{ keyinput_address, keyinput_address + 1 }) |address| {
        bus.setPressedButtons(1);
        bus.writeData(u32, keyinput_address, 0x40010000);
        _ = bus.readData(u16, keycnt_address);
        _ = bus.readData(u8, keycnt_address + 1);
        try std.testing.expect(!bus.input_polled);
        _ = bus.readData(u8, address);
        try std.testing.expect(bus.input_polled);
    }
    bus.setPressedButtons(0);
    _ = bus.readData(u32, keycnt_address); // Word access aligns down to KEYINPUT.
    try std.testing.expect(bus.input_polled);
}

test "keypad word accesses pair active-low input with masked control" {
    var bus: Bus = .{ .rom = &.{} };
    try std.testing.expectEqual(@as(u32, 0x0000_03FF), bus.readData(u32, keyinput_address));
    bus.setPressedButtons(0x201);
    bus.writeData(u32, keyinput_address, 0xFFFF_0000);
    try std.testing.expectEqual(@as(u32, 0xC3FF_01FE), bus.readData(u32, keyinput_address));
    bus.writeData(u8, keycnt_address, 0x01);
    bus.writeData(u8, keyinput_address + 1, 0xFF);
    try std.testing.expectEqual(@as(u8, 1), bus.readData(u8, keyinput_address + 1));
    try std.testing.expectEqual(@as(u16, 0xC301), bus.readData(u16, keycnt_address));
}

test "keypad any and all matches latch IF independently of CPU delivery" {
    var bus: Bus = .{ .rom = &.{} };
    bus.setPressedButtons(1);
    bus.writeData(u16, keycnt_address, 0x4003);
    try std.testing.expectEqual(keypad_irq, bus.irq_flags);
    try std.testing.expect(!bus.irqLine());
    bus.writeData(u16, if_address, keypad_irq);
    bus.writeData(u16, keycnt_address, 0xC003);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.setPressedButtons(7);
    try std.testing.expectEqual(keypad_irq, bus.irq_flags);
    bus.writeData(u16, if_address, keypad_irq);
    bus.setPressedButtons(7);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.setPressedButtons(0);
    bus.setPressedButtons(3);
    try std.testing.expectEqual(keypad_irq, bus.irq_flags);
}

test "palette RAM mirrors share storage and byte writes update only the addressed color" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, palette_base + 0x1FC, 0x7C00_1234);
    bus.writeData(u8, palette_base + 0x5FD, 0x5A);
    try std.testing.expectEqual(@as(u32, 0x7C00_5A5A), bus.readData(u32, palette_base + 0x1FC));
    try std.testing.expectEqual(@as(u8, 0x7C), bus.readData(u8, palette_base + 0x5FF));
    bus.writeData(u16, 0x05FF_FFFE, 0xFEDC);
    try std.testing.expectEqual(@as(u16, 0xFEDC), bus.readData(u16, palette_base + 0x3FE));
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, palette_base));
}

test "palette block stores recheck the background half across mirrors" {
    // This exercises the contiguous-store invalidation shortcut, which is
    // available while the PPU is forced blank.
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x80 };
    bus.bg_palette_dirty = false;
    var words = [_]u32{ 0x7C00, 0x03E0 };
    try std.testing.expect(bus.transferRegisterWords(palette_base + 0x600, &words, false));
    try std.testing.expect(!bus.bg_palette_dirty);
    try std.testing.expect(bus.transferRegisterWords(palette_base + 0x5FC, &words, true));
    try std.testing.expect(!bus.bg_palette_dirty);
    try std.testing.expect(bus.transferRegisterWords(palette_base + 0x5FC, &words, false));
    try std.testing.expect(bus.bg_palette_dirty);
}

test "VRAM widths and mirrors share storage with a hole in bitmap modes" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, vram_base + 0x30000, 0x4433_2211);
    try std.testing.expectEqual(@as(u8, 0x33), bus.readData(u8, vram_base + 0x18002));
    try std.testing.expectEqual(@as(u16, 0x2211), bus.readData(u16, vram_base + 0x10000));
    bus.writeData(u16, dispcnt_address, 3);
    bus.writeData(u32, vram_base + 0x18000, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, vram_base + 0x18000));
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.readData(u32, vram_base + 0x10000));
    bus.writeData(u32, vram_base + 0x1FFFC, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), bus.readData(u32, vram_base + 0x17FFC));
}

test "VRAM byte stores honor the background and sprite boundary" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u8, vram_base + 0xFFFF, 0x12);
    bus.writeData(u8, vram_base + 0x10000, 0x34);
    try std.testing.expectEqual(@as(u16, 0x1212), bus.readData(u16, vram_base + 0xFFFE));
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, vram_base + 0x10000));
    bus.writeData(u16, dispcnt_address, 3);
    bus.writeData(u8, vram_base + 0x13FFF, 0x56);
    bus.writeData(u8, vram_base + 0x1C000, 0x78);
    try std.testing.expectEqual(@as(u16, 0x5656), bus.readData(u16, vram_base + 0x13FFE));
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, vram_base + 0x14000));
}

test "identical VRAM stores preserve revisions while charging the bus" {
    var bus: Bus = .{ .rom = &.{} };
    const background = vram_base + 0xFFFC;
    const object = vram_base + 0x10000;
    bus.writeData(u32, background, 0x1212_1212);
    bus.writeData(u32, object, 0x3456_789A);

    const before = bus.bus_cycles;
    bus.writeData(u8, background + 1, 0x12);
    bus.writeData(u16, background + 2, 0x1212);
    bus.writeData(u32, object + 0x8000, 0x3456_789A);
    try std.testing.expectEqual(@as(u64, 4), bus.bus_cycles - before);
    try std.testing.expectEqual(@as(u64, 1), bus.bg_vram_revision);
    try std.testing.expectEqual(@as(u64, 1), bus.obj_vram_revision);

    var words = [_]u32{ 0x1212_1212, 0xFEDC_BA98 };
    try std.testing.expect(bus.transferRegisterWords(background, &words, false));
    try std.testing.expectEqual(@as(u64, 1), bus.bg_vram_revision);
    try std.testing.expectEqual(@as(u64, 2), bus.obj_vram_revision);
    try std.testing.expectEqual(@as(u32, 0xFEDC_BA98), bus.readData(u32, object));
}

test "OAM mirrors preserve both sprite attributes and affine coefficients" {
    var bus: Bus = .{ .rom = &.{} };
    // The last two halfwords hold a sprite attribute and an affine coefficient.
    bus.writeData(u32, oam_base + 0x7FC, 0xFEDC_1234);
    try std.testing.expectEqual(@as(u16, 0x1234), bus.readData(u16, oam_base + 0x3FC));
    try std.testing.expectEqual(@as(u8, 0xFE), bus.readData(u8, 0x07FF_FFFF));
    bus.writeData(u8, oam_base + 0x3FD, 0);
    bus.writeData(u8, 0x07FF_FFFE, 0);
    try std.testing.expectEqual(@as(u32, 0xFEDC_1234), bus.readData(u32, oam_base + 0x3FC));
    bus.writeData(u16, 0x07FF_FFFE, 0x0100);
    try std.testing.expectEqual(@as(u32, 0x0100_1234), bus.readData(u32, oam_base + 0x7FC));
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, oam_base));
}

test "EWRAM data and instruction accesses share mirrored storage" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, ewram_base + 0x40001, 0x4433_2211);
    bus.writeData(u8, ewram_base + 1, 0xAA);
    bus.writeData(u16, 0x02FC_0003, 0x6655);
    try std.testing.expectEqual(@as(u32, 0x6655_AA11), bus.readData(u32, ewram_base));
    try std.testing.expectEqual(@as(u8, 0x55), bus.readData(u8, ewram_base + 0x80002));
    try std.testing.expectEqual(@as(u16, 0x6655), bus.fetch16(ewram_base + 0xC0002, .sequential));
    try std.testing.expectEqual(@as(u32, 0x6655_AA11), bus.fetch32(ewram_base, .nonsequential));
    bus.writeData(u16, 0x02FF_FFFE, 0xCDEF);
    try std.testing.expectEqual(@as(u16, 0xCDEF), bus.readData(u16, ewram_base + 0x3FFFE));
    try std.testing.expectEqual(@as(u32, 0), bus.readData(u32, iwram_base));
}

test "ARM and Thumb fetch through VRAM mirrors using the halfword bus" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, vram_base + 0x10000, 0x4433_2211);
    const before = bus.bus_cycles;

    const mirror = vram_base + 0x18000;
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.fetch32(mirror, .nonsequential));
    try std.testing.expectEqual(@as(u16, 0x4433), bus.fetch16(mirror + 2, .sequential));
    try std.testing.expectEqual(@as(u64, 3), bus.bus_cycles - before);
    try std.testing.expectEqual(@as(u32, 0x4433_4433), bus.prefetch_word);
    try std.testing.expect(bus.next_fetch_nonsequential);

    bus.writeData(u16, dispcnt_address, 3);
    try std.testing.expectEqual(@as(u32, 0), bus.fetch32(mirror, .nonsequential));
}

test "the mirrored IRQ handler address shares the top word of IWRAM" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, 0x03FF_FFFC, 0x0800_0100);
    try std.testing.expectEqual(@as(u32, 0x0800_0100), bus.readData(u32, 0x0300_7FFC));
}

test "IWRAM loaded as data can execute through its mirrors" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, iwram_base + 4, 0xE1A0_0000);
    try std.testing.expectEqual(@as(u32, 0xE1A0_0000), bus.fetch32(0x03FF_8004, .nonsequential));
    try std.testing.expectEqual(@as(u16, 0xE1A0), bus.fetch16(iwram_base + 6, .sequential));
    try std.testing.expectEqual(@as(u64, 0), bus.rom_fetch_cycles);
}

test "timed display reads sample both HBlank edges on the data beat" {
    var bus: Bus = .{ .rom = &.{} };
    bus.advanceDevices(0, timing.hblank_start - 2);
    bus.instruction_bus_origin = bus.bus_cycles;
    try std.testing.expectEqual(@as(u16, vcount_match_status), bus.readData(u16, dispstat_address));
    try std.testing.expectEqual(@as(u16, vcount_match_status | hblank_status), bus.readData(u16, dispstat_address));

    bus.instruction_bus_origin = null;
    bus.advanceDevices(timing.hblank_start - 2, timing.cycles_per_line - timing.hblank_start + 1);
    bus.instruction_bus_origin = bus.bus_cycles;
    // The comparison flag still belongs to the preceding line on the VCOUNT edge.
    try std.testing.expectEqual((@as(u32, 1) << 16) | vcount_match_status, bus.readData(u32, dispstat_address));
    try std.testing.expectEqual(@as(u32, 1 << 16), bus.readData(u32, dispstat_address));
}

test "DMA release detects a new request alongside an older pending FIFO" {
    var bus: Bus = .{ .rom = &.{}, .bus_cycles = 10 };
    bus.dma.channels[0] = .{ .control = 0x9000, .ready_at = 10 };
    bus.dma.channels[1] = .{
        .control = 0xb600,
        .next_destination = Audio.base + 0x40,
        .ready_at = 9,
    };
    bus.display_dma_requests = 1;
    bus.sound_dma_requests = 3;
    try std.testing.expect(bus.refreshDmaDeadline());
    try std.testing.expectEqual(@as(?u64, 9), bus.immediate_dma_at);
    try std.testing.expectEqual(@as(u2, 1), bus.sound_dma_requests);
}

test "FIFO DMA preserves a second timer request during a bus grant" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, 0x04000084, 0x80);
    bus.writeData(u16, 0x04000082, 0xda00);
    for (1..3) |i| {
        const index: u32 = @intCast(i);
        const base = DMA.base + index * 12;
        bus.writeData(u32, base, ewram_base);
        bus.writeData(u32, base + 4, Audio.base + 0x40 + (index - 1) * 4);
        bus.writeData(u32, base + 8, 0xb6400004);
    }
    // Timer 1 clocks FIFO B once during FIFO A's first transfer.
    bus.timers.write(u32, Timers.base + 4, 0x0080fff8);
    bus.timers.write(u16, Timers.base + 4, 0);
    bus.queueSoundDma(1, 0);
    bus.instruction_bus_origin = bus.bus_cycles;
    bus.bus_cycles += 3;
    bus.arbitrateDma();
    try std.testing.expectEqual(ewram_base + 16, bus.dma.channels[1].next_source);
    try std.testing.expectEqual(ewram_base, bus.dma.channels[2].next_source);
    try std.testing.expectEqual(2, bus.sound_dma_requests);
    bus.arbitrateDma();
    try std.testing.expectEqual(ewram_base + 16, bus.dma.channels[2].next_source);
    try std.testing.expectEqual(0, bus.sound_dma_requests);
}

test "hardware FIFO requests select their DMA channel independently of destination" {
    for (1..3) |request_index| {
        for (1..3) |channel_index| {
            for ([_]u32{ Audio.base + 0x40, Audio.base + 0x44, iwram_base + 0x20 }) |destination| {
                var bus: Bus = .{ .rom = &.{} };
                const values = [_]u32{ 0x1111_1111, 0x2222_2222, 0x3333_3333, 0x4444_4444 };
                for (values, 0..) |value, i| bus.writeData(u32, ewram_base + @as(u32, @intCast(i * 4)), value);
                bus.writeData(u32, iwram_base + 0x20, 0xdead_beef);
                bus.writeData(u32, iwram_base + 0x24, 0xdead_beef);
                const base = DMA.base + @as(u32, @intCast(channel_index * 12));
                bus.writeData(u32, base, ewram_base);
                bus.writeData(u32, base + 4, destination);
                bus.writeData(u32, base + 8, 0xf200_0001);
                bus.queueSoundDma(@as(u2, 1) << @intCast(request_index - 1), 0);
                bus.instruction_bus_origin = bus.bus_cycles;
                bus.bus_cycles += 3;
                bus.arbitrateDma();
                const triggered = request_index == channel_index;
                try std.testing.expectEqual(ewram_base + @as(u32, if (triggered) 16 else 0), bus.dma.channels[channel_index].next_source);
                try std.testing.expectEqual(destination, bus.dma.channels[channel_index].next_destination);
                if (destination == iwram_base + 0x20) {
                    try std.testing.expectEqual(if (triggered) values[3] else 0xdead_beef, bus.readData(u32, destination));
                    try std.testing.expectEqual(@as(u32, 0xdead_beef), bus.readData(u32, destination + 4));
                }
            }
        }
    }
}

test "hardware DMA completion IF becomes visible on the second chained DMA sample" {
    for ([_]u16{ 1, 8, 32 }) |count| {
        for ([_]bool{ false, true }) |irq| {
            var bus: Bus = .{ .rom = &.{} };
            bus.writeData(u32, DMA.base, iwram_base);
            bus.writeData(u32, DMA.base + 4, ewram_base);
            bus.writeData(u32, DMA.base + 8, (if (irq) @as(u32, 0xe100_0000) else 0xa100_0000) | count);
            bus.writeData(u32, DMA.base + 12, if_address);
            bus.writeData(u32, DMA.base + 16, iwram_base + 0x100);
            bus.writeData(u32, DMA.base + 20, 0xa100_0006);
            bus.advanceDevices(0, timing.hblank_start);
            const ready = bus.immediate_dma_at.?;
            const wait = ready -| (bus.bus_cycles + bus.cpu_internal_cycles);
            bus.cpu_internal_cycles += wait;
            bus.advanceWithinDisplayInterval(wait);
            const before = bus.bus_cycles;
            bus.instruction_bus_origin = before;
            bus.arbitrateDma();
            bus.instruction_bus_origin = null;
            bus.advanceWithinDisplayInterval(bus.bus_cycles - before);
            for (0..6) |i| {
                const sample = std.mem.readInt(u16, bus.iwram[0x100 + i * 2 ..][0..2], .little);
                try std.testing.expectEqual(@as(u16, if (irq and i != 0) 1 << 8 else 0), sample);
            }
            try std.testing.expectEqual(@as(u16, if (irq) 1 << 8 else 0), bus.irq_flags);
        }
    }
}

test "completion IRQ sound DMA scheduled by a device interval uses timed arbitration" {
    var bus: Bus = .{ .rom = &.{} };
    bus.audio.master_enabled = true;
    bus.audio.direct_control = 0x0100;
    bus.writeData(u32, DMA.base + 12, ewram_base);
    bus.writeData(u32, DMA.base + 16, Audio.base + 0x40);
    bus.writeData(u32, DMA.base + 20, 0xf200_0004);
    bus.timers.write(u32, Timers.base, 0x0080_fff8);
    bus.timers.write(u16, Timers.base, 0);
    bus.advanceWithinDisplayInterval(32);
    try std.testing.expectEqual(@as(u2, 1), bus.sound_dma_requests);
    try std.testing.expectEqual(ewram_base, bus.dma.channels[1].next_source);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);

    const before = bus.bus_cycles;
    bus.instruction_bus_origin = before;
    bus.arbitrateDma();
    bus.instruction_bus_origin = null;
    bus.advanceWithinDisplayInterval(bus.bus_cycles - before);
    try std.testing.expectEqual(ewram_base + 16, bus.dma.channels[1].next_source);
    try std.testing.expectEqual(@as(u4, 0), bus.dma_irq_pending);
    try std.testing.expectEqual(@as(u14, 1 << 9), bus.peripheral_irq_pending);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, 1 << 9), bus.irq_flags);
}

test "simultaneous FIFO DMA refills share the bus entry and exit clocks" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u32, DMA.base + 12, ewram_base);
    bus.writeData(u32, DMA.base + 16, Audio.base + 0x40);
    bus.writeData(u32, DMA.base + 20, 0xB600_0004);
    bus.writeData(u32, DMA.base + 24, ewram_base + 16);
    bus.writeData(u32, DMA.base + 28, Audio.base + 0x44);
    bus.writeData(u32, DMA.base + 32, 0xB600_0004);

    for ([_]u2{ 0, 1, 3 }, [_]u64{ 0, 30, 58 }) |requests, expected| {
        const before = bus.bus_cycles;
        bus.sound_dma_requests = requests;
        bus.runDma(.special);
        // Each word takes six EWRAM clocks and one I/O clock.
        try std.testing.expectEqual(expected, bus.bus_cycles - before);
    }
    try std.testing.expectEqual(ewram_base + 32, bus.dma.channels[1].next_source);
    try std.testing.expectEqual(ewram_base + 32, bus.dma.channels[2].next_source);
}

test "IE and IME assertion wait two CPU clocks after enabling a latched request" {
    for ([_]bool{ false, true }) |enable_ime| {
        var bus: Bus = .{ .rom = &.{} };
        if (enable_ime) {
            bus.writeData(u16, ie_address, 1 << 3);
        } else {
            bus.writeData(u16, ime_address, 1);
        }
        bus.requestInterrupt(1 << 3);
        bus.instruction_bus_origin = bus.bus_cycles;
        bus.writeData(u16, if (enable_ime) ime_address else ie_address, if (enable_ime) 1 else 1 << 3);
        bus.instruction_bus_origin = null;
        bus.advanceWithinDisplayInterval(1); // Retire the already sampled write beat.

        try std.testing.expectEqual(@as(u2, 2), bus.irq_assert_delay);
        try std.testing.expect(!bus.irqLine());
        if (enable_ime) try std.testing.expect(bus.haltWakeLine());
        bus.cpu_internal_cycles += 1;
        bus.advanceWithinDisplayInterval(1);
        try std.testing.expectEqual(@as(u2, 1), bus.irq_assert_delay);
        try std.testing.expect(!bus.irqLine());
        bus.cpu_internal_cycles += 1;
        bus.advanceWithinDisplayInterval(1);
        try std.testing.expect(bus.irqLine());
        try std.testing.expectEqual(@as(u2, 0), bus.irq_assert_delay);
    }
}

test "VBlank latches IF before IRQ delivery without delaying other sources" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, dispstat_address, 8);
    bus.writeData(u16, ie_address, 3);
    bus.writeData(u16, ime_address, 1);
    bus.advanceDevices(timing.vblank_start - 1, 4);
    try std.testing.expectEqual(@as(u16, 160), bus.readData(u16, vcount_address));
    try std.testing.expectEqual(@as(u16, 1), bus.irq_flags);
    try std.testing.expect(!bus.irqLine());
    try std.testing.expect(!bus.haltWakeLine());
    bus.requestInterrupt(2);
    try std.testing.expect(bus.haltWakeLine());
    try std.testing.expect(bus.irqLine());
    bus.writeData(u16, if_address, 2);
    bus.advanceWithinDisplayInterval(3);
    try std.testing.expect(!bus.irqLine());
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expect(bus.irqLine());
    try std.testing.expect(bus.haltWakeLine());

    // An unacknowledged VBlank stays asserted across the following frame.
    bus.advanceDevices(bus.display_phase, timing.cycles_per_frame - 7);
    try std.testing.expect(bus.irqLine());
}

test "display timing orders VCOUNT, comparison and interrupt requests" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, dispstat_address, 0xA0FF);
    try std.testing.expectEqual(@as(u16, 0xA038), bus.readData(u16, dispstat_address));
    bus.advanceDevices(0, timing.hblank_start - 1);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.advanceDevices(timing.hblank_start - 1, 1);
    try std.testing.expectEqual(@as(u16, 0xA03A), bus.readData(u16, dispstat_address));
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, 2), bus.irq_flags);
    bus.writeData(u16, if_address, 2);
    bus.advanceDevices(timing.vblank_start - 1, 1);
    try std.testing.expectEqual(@as(u32, 0x00A0_A039), bus.readData(u32, dispstat_address));
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u32, 0x00A0_A03D), bus.readData(u32, dispstat_address));
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, 1), bus.irq_flags);
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expectEqual(@as(u16, 5), bus.irq_flags);
    bus.writeData(u32, dispstat_address, 0xFFFF_A038);
    try std.testing.expectEqual(@as(u8, 160), bus.readData(u8, vcount_address));
    bus.advanceDevices(bus.display_phase, timing.vblank_end - bus.display_phase);
    try std.testing.expectEqual(@as(u32, 0x00E3_A038), bus.readData(u32, dispstat_address));
    bus.advanceDevices(timing.vblank_end, timing.cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, vcount_address));
}

test "timed IF reads observe HBlank IRQ propagation at the data beat" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, dispstat_address, 1 << 4);
    bus.writeData(u16, ie_address, 2);
    bus.writeData(u16, ime_address, 1);
    bus.advanceDevices(0, timing.hblank_start);
    bus.instruction_bus_origin = bus.bus_cycles;
    try std.testing.expectEqual(@as(u16, 0), bus.readData(u16, if_address));
    try std.testing.expectEqual(@as(u16, 2), bus.readData(u16, if_address));
    bus.instruction_bus_origin = null;
    bus.advanceWithinDisplayInterval(2);
    try std.testing.expect(!bus.irqLine());
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expect(bus.haltWakeLine());
    try std.testing.expect(!bus.irqLine());
    bus.advanceWithinDisplayInterval(1);
    try std.testing.expect(bus.irqLine());
}

test "Game Pak mirrors use their own wait states and restart at a page boundary" {
    var bus: Bus = .{ .rom = &.{ 0x11, 0x22, 0x33, 0x44 } };
    try std.testing.expectEqual(@as(u32, 0x4433_2211), bus.readData(u32, 0x0A00_0000));
    try std.testing.expectEqual(@as(u64, 10), bus.bus_cycles);
    _ = bus.readData(u32, 0x0A00_0004);
    try std.testing.expectEqual(@as(u64, 20), bus.bus_cycles);
    _ = bus.readData(u16, 0x0C01_FFFE);
    _ = bus.readData(u16, 0x0C02_0000);
    try std.testing.expectEqual(@as(u64, 30), bus.bus_cycles);
    try std.testing.expectEqual(@as(u16, 0x2211), bus.fetch16(0x0C00_0000, .sequential));
    try std.testing.expectEqual(@as(u64, 35), bus.bus_cycles);
}

test "timer IRQ propagates through IF to the CPU while repeated overflows keep the line high" {
    var bus: Bus = .{ .rom = &.{} };
    bus.writeData(u16, ie_address, 8);
    bus.writeData(u16, ime_address, 1);
    bus.writeData(u32, Timers.base, 0x00C0_FFFF);
    bus.advanceDevices(0, 2); // Load, then overflow.
    try std.testing.expect(!bus.hasEnabledInterrupt());
    bus.advanceDevices(2, 1);
    try std.testing.expect(bus.hasEnabledInterrupt());
    try std.testing.expect(!bus.irqLine());
    bus.advanceDevices(3, 1);
    try std.testing.expect(!bus.irqLine());
    bus.advanceDevices(4, 1);
    try std.testing.expect(bus.irqLine());
    bus.advanceDevices(5, 8);
    try std.testing.expect(bus.irqLine());
    bus.writeData(u16, if_address, 8);
    try std.testing.expect(!bus.irqLine());
    bus.advanceDevices(13, 3);
    try std.testing.expect(bus.irqLine());
}

test "ARM BIOS refills match two individual fetches" {
    const bios = [_]u8{ 0x79, 0x41, 0x36, 0x18, 0x54, 0x32, 0x10, 0x81 } ** (bios_size_bytes / 8);
    for ([_]u32{ 0x18, 0x17AC, bios_size_bytes - 8 }) |address| {
        for ([_]bool{ false, true }) |dma_pending| {
            var bus: Bus = .{
                .bios = &bios,
                .rom = &.{},
                .next_fetch_nonsequential = true,
                .next_rom_data_address = rom_base,
                .cartridge_prefetch = .{ .next_address = rom_base + 4, .halfword_cycles = 3 },
            };
            if (dma_pending) {
                bus.writeData(u16, iwram_base, 0xBEEF);
                bus.writeData(u32, DMA.base, iwram_base);
                bus.writeData(u32, DMA.base + 4, ewram_base);
                bus.writeData(u32, DMA.base + 8, 0x8000_0001);
                // The second refill beat should encounter the ready DMA.
                _ = bus.fetch32(address - 4, .nonsequential);
            }
            var reference = bus;
            const expected = [2]u32{
                reference.fetch32(address, .nonsequential),
                reference.fetch32(address + 4, .sequential),
            };
            const expected_latch: ?u32 = if (dma_pending) 0xBEEF_BEEF else null;
            try std.testing.expectEqual(expected, bus.fetchArmPair(address));
            try std.testing.expectEqual(expected_latch, bus.dma_bus_word);
            try std.testing.expectEqualDeep(reference, bus);
        }
    }
}

test "sequential ARM cartridge fetch preserves wait states and bus latches" {
    const rom = [_]u8{ 1, 2, 3, 4 } ** 0x8001;
    for ([_]u16{ 0, 0x0303, 0x001C, 0x4000 }) |waitcnt| {
        for ([_]bool{ false, true }) |after_data| {
            var bus: Bus = .{ .rom = &rom, .waitcnt = waitcnt };
            var reference = bus;
            for ([_]u32{ 4, 0x1FFFC, 0x20000, 0x20004 }) |offset| {
                if (after_data) {
                    _ = bus.readData(u32, iwram_base);
                    _ = reference.readData(u32, iwram_base);
                }
                const address = rom_base + offset;
                const expected = reference.fetch(u32, address, .sequential);
                try std.testing.expectEqual(expected, bus.fetch32(address, .sequential));
                try std.testing.expectEqualDeep(reference, bus);
            }
        }
    }
}

test "ARM pipeline refill matches individual fetches in all cartridge windows" {
    const rom = [_]u8{ 0x79, 0x41, 0x36, 0x18, 0x54, 0x32, 0x10, 0x81 } ** 0x4002;
    for ([_]u16{ 0, 0x4317, 0x0397, 0x4397 }) |wait| {
        for ([_]u32{ 0x0800_0004, 0x0A01_FFF8, 0x0A01_FFFC, 0x0C02_0000, 0x0802_000C }) |pc| {
            var bus: Bus = .{ .rom = &rom, .waitcnt = wait };
            _ = bus.fetch16(pc - 2, .sequential);
            bus.cartridge_prefetch.advance(3);
            bus.next_fetch_nonsequential = true;
            var reference = bus;

            const expected = [2]u32{ reference.fetch32(pc, .nonsequential), reference.fetch32(pc + 4, .sequential) };
            try std.testing.expectEqual(expected, bus.fetchArmPair(pc));
            try std.testing.expectEqualDeep(reference, bus);
        }
    }
}
