//! Caller-owned GBA emulation. All mutable state belongs to one Emulator.
const Machine = @import("core/machine.zig");
const MatrixMemory = @import("hardware/matrix_memory.zig");
const std = @import("std");
pub const video = @import("display/video.zig");
pub const input = @import("core/input.zig");
pub const LinkCable = @import("core/link_cable.zig");
pub const AudioCapture = @import("audio/audio.zig").Capture;
pub const sample_rate = @import("audio/audio.zig").sample_rate;
pub const SaveMemory = @import("hardware/save_memory.zig");
pub const cycles_per_frame = @import("core/timing.zig").cycles_per_frame;
pub const frame_period_ns = cycles_per_frame * std.time.ns_per_s / (1 << 24);
pub const Bios = [@import("core/bus.zig").bios_size_bytes]u8;
const linear_rom_size = 32 * 1024 * 1024;
pub const max_rom_size = MatrixMemory.rom_size;

pub fn validateRom(rom: []const u8) !void {
    if (rom.len < 8) return error.RomTooShort;
    if (rom.len > linear_rom_size and MatrixMemory.detect(rom) == null)
        return error.RomTooLarge;
}

pub const Rtc = @import("hardware/rtc.zig");
pub const Options = struct {
    rtc_start: i64 = Rtc.epoch,
    rtc_enabled: ?bool = null,
    bios: *const Bios = bundled_bios,
    boot: enum { cartridge, bios } = .cartridge,
};

pub const Emulator = struct {
    machine: Machine,

    /// Borrows both images for the lifetime of this emulator and its checkpoints.
    pub fn init(self: *Emulator, rom: []const u8, options: Options) !void {
        try validateRom(rom);
        switch (options.boot) {
            .cartridge => self.machine.initCartridgeWithBios(rom, options.bios),
            .bios => self.machine.initBios(rom, options.bios),
        }
        if (options.rtc_enabled orelse Rtc.detect(rom)) self.machine.bus.rtc = .{ .seconds = options.rtc_start };
    }

    pub fn runFrame(self: *Emulator, buttons: input.Buttons) !void {
        try self.machine.runFrame(buttons);
        if (self.machine.bus.audio.capture) |sink| if (sink.failure) |err| return err;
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
            if (self.instructionAddress() == address and m.bus.power_mode == .running and m.dma_cycles_pending == 0 and !(m.bus.irqLine() and !m.cpu.irqMasked())) handler(context, self, buttons);
            try self.stepTimed();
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
