//! Caller-owned GBA emulation. All mutable state belongs to one Emulator.
const Machine = @import("core/machine.zig");
const MatrixMemory = @import("hardware/matrix_memory.zig");
const std = @import("std");
pub const VideoWorker = @import("display/worker.zig");
pub const Sprite = @import("display/sprite_scanline.zig").Descriptor;
pub const video = @import("display/video.zig");
pub const input = @import("core/input.zig");
pub const LinkCable = @import("core/link_cable.zig");
pub const StateCodec = @import("state/codec.zig");
/// Interleaved S16LE stereo. A normal frame produces 548 or 549 sample
/// pairs. Leave headroom for instructions and DMA crossing VBlank.
pub const AudioBuffer = [4096]u8;
pub const AudioCapture = @import("audio/audio.zig").Capture;
pub const sample_rate = @import("audio/audio.zig").sample_rate;
pub const BatteryFile = @import("state/battery_file.zig");
pub const SaveMemory = @import("hardware/save_memory.zig");
pub const cycles_per_frame = @import("core/timing.zig").cycles_per_frame;
pub const frame_period_ns = cycles_per_frame * std.time.ns_per_s / (1 << 24);
pub const Bios = [@import("core/bus.zig").bios_size_bytes]u8;
const linear_rom_size = 32 * 1024 * 1024;
pub const max_rom_size = MatrixMemory.rom_size;

/// On Linux, call once on each emulation thread after its last emulator call.
/// The next run on this thread can allocate a fresh cache.
pub const releaseThreadCache = @import("core/jit/cache.zig").releaseThreadCache;

pub fn validateRom(rom: []const u8) !void {
    if (rom.len < 8) return error.RomTooShort;
    if (rom.len > linear_rom_size and MatrixMemory.detect(rom) == null)
        return error.RomTooLarge;
}

pub const BattleChipGate = @import("hardware/battle_chip_gate.zig");
pub const Gyro = @import("hardware/gyro.zig");
pub const Tilt = @import("hardware/tilt.zig");
pub const Solar = @import("hardware/solar.zig");
pub const Rtc = @import("hardware/rtc.zig");
pub const Peripheral = enum {
    rumble,
    tilt,
    solar,
    gyro,

    pub fn detected(self: Peripheral, rom: []const u8) bool {
        return switch (self) {
            .rumble => @import("hardware/rumble.zig").detect(rom),
            .tilt => Tilt.detect(rom),
            .gyro => Gyro.detect(rom),
            .solar => Solar.detect(rom),
        };
    }
};
pub const PeripheralOverrides = std.EnumArray(Peripheral, ?bool);
pub const Options = struct {
    peripherals: PeripheralOverrides = .initFill(null),
    rtc_start: i64 = Rtc.epoch,
    rtc_enabled: ?bool = null,
    bios: *const Bios = bundled_bios,
    boot: enum { cartridge, bios } = .cartridge,
};

pub const EReader = @import("hardware/e_reader.zig");

pub const Emulator = struct {
    pub fn scanCard(self: *Emulator, raw: []const u8) !void {
        const scanner = if (self.machine.bus.e_reader) |*s| s else return error.NoEReader;
        try scanner.scan(raw);
    }

    machine: Machine,

    /// Borrows both images for the lifetime of this emulator and its checkpoints.
    pub fn init(self: *Emulator, rom: []const u8, options: Options) !void {
        try validateRom(rom);
        switch (options.boot) {
            .cartridge => self.machine.initCartridgeWithBios(rom, options.bios),
            .bios => self.machine.initBios(rom, options.bios),
        }
        inline for (comptime std.meta.tags(Peripheral)) |device| {
            if (options.peripherals.get(device) orelse device.detected(rom))
                @field(self.machine.bus, @tagName(device)) = .{};
        }
        if (self.machine.bus.e_reader != null) EReader.calibrate(&self.machine.bus.save.storage);
        if (options.rtc_enabled orelse Rtc.detect(rom)) self.machine.bus.rtc = .{ .seconds = options.rtc_start };
    }

    /// Reset a cartridge-free GBA. The BIOS receives Single-Pak software over SIO.
    pub fn initMultibootGuest(self: *Emulator, bios: *const Bios) void {
        self.machine.initBios(&.{}, bios);
    }

    pub fn runFrame(self: *Emulator, buttons: input.Buttons) !void {
        try self.machine.runFrame(buttons);
        if (self.machine.bus.audio.capture) |sink| if (sink.failure) |err| return err;
    }

    /// Did the last frame sample KEYINPUT? A read need not affect gameplay.
    pub fn inputPolled(self: *const Emulator) bool {
        return self.machine.bus.input_polled;
    }

    /// Advance one frame and return the filled prefix of buffer. A temporary
    /// capture replaces any streaming sink for this call only. Pass null for
    /// silent advancement. STOP can produce an empty slice.
    pub fn runFrameWithAudio(self: *Emulator, buttons: input.Buttons, buffer: ?*AudioBuffer) ![]const u8 {
        const previous = self.machine.bus.audio.capture;
        defer self.setAudioCapture(previous);
        var writer = std.Io.Writer.fixed(if (buffer) |out| out else &.{});
        var capture: AudioCapture = .{ .writer = &writer };
        self.setAudioCapture(if (buffer != null) &capture else null);
        try self.runFrame(buttons);
        return writer.buffered();
    }

    /// Observe the exact cartridge instruction selected by a cheat master code.
    /// Ordinary frames continue to use the batched CPU path.
    pub fn runFrameWithHook(self: *Emulator, buttons: input.Buttons, address: u32, context: anytype, comptime handler: anytype) !void {
        const timing = @import("core/timing.zig");
        const m = &self.machine;
        m.bus.setPressedButtons(buttons);
        m.bus.oam_latch = .dirty;
        defer m.bus.oam_latch = .untracked;
        const target = m.elapsed_cycles + timing.cyclesUntil(m.elapsed_cycles % timing.cycles_per_frame, timing.vblank_start, timing.cycles_per_frame);
        for (0..timing.cycles_per_frame) |_| {
            if (self.instructionAddress() == address and m.bus.power_mode == .running and m.dma_cycles_pending == 0 and m.bus.dma_grant == null and m.dma_instruction == null and !(m.bus.irqLine() and !m.cpu.irqMasked())) handler(context, self, buttons);
            try m.stepTimedUntil(target);
            if (m.elapsed_cycles >= target or m.bus.waitingInStop()) {
                if (m.bus.audio.capture) |sink| if (sink.failure) |err| return err;
                return;
            }
        }
        return error.InstructionBudgetExceeded;
    }

    pub fn snapshotFrame(self: *const Emulator, out: *video.Frame) !void {
        try self.machine.snapshotFrame(out);
    }

    pub fn stepTimed(self: *Emulator) !void {
        try self.machine.stepTimed();
    }

    pub fn snapshotBitmap(self: *const Emulator, out: *video.Frame) !void {
        try self.machine.snapshotBitmap(out);
    }

    pub fn instructionAddress(self: *const Emulator) u32 {
        return self.machine.cpu.instruction_address;
    }

    pub fn setAudioCapture(self: *Emulator, sink: ?*AudioCapture) void {
        self.machine.bus.audio.capture = sink;
    }

    pub const WorkRam = enum { ewram, iwram };

    /// Borrow physical work RAM at the current emulation step, in guest byte order.
    pub fn workRam(self: *const Emulator, region: WorkRam) []const u8 {
        return switch (region) {
            .ewram => &self.machine.bus.ewram,
            .iwram => &self.machine.bus.iwram,
        };
    }

    pub fn saveMemory(self: *Emulator) *SaveMemory {
        return &self.machine.bus.save;
    }

    pub const Checkpoint = struct { state: Machine.Checkpoint };

    pub fn checkpoint(self: *const Emulator, out: *Checkpoint) void {
        self.machine.checkpoint(&out.state);
    }

    pub fn restore(self: *Emulator, saved: *const Checkpoint) void {
        saved.state.restore(&self.machine, self.machine.bus.audio.capture);
    }
};

pub const bundled_bios = @embedFile("emibios");
comptime {
    @setEvalBranchQuota(2_000_000);
    if (bundled_bios.len != @sizeOf(Bios)) @compileError("Invalid bundled BIOS size");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bundled_bios, &digest, .{});
    var expected_buffer: [32]u8 = undefined;
    const expected = std.fmt.hexToBytes(&expected_buffer, "95e6c8a6c236ed8e2629bdb60bc75791434c4f08ca69ad2305e30ca3f3c29d1b") catch unreachable;
    if (!std.mem.eql(u8, &digest, expected)) @compileError("Bundled BIOS checksum mismatch");
}
