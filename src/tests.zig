pub const releaseThreadCache = api.releaseThreadCache;
pub const Cpu = @import("core/cpu.zig");
const api = @import("lib.zig");
pub const VideoWorker = api.VideoWorker;
pub const video = api.video;
pub const LinkCable = api.LinkCable;
pub const input = api.input;
pub const StateCodec = api.StateCodec;
pub const AudioCapture = api.AudioCapture;
pub const sample_rate = api.sample_rate;
pub const BatteryFile = api.BatteryFile;
pub const SaveMemory = api.SaveMemory;
pub const cycles_per_frame = api.cycles_per_frame;
pub const frame_period_ns = api.frame_period_ns;
pub const Bios = api.Bios;
pub const validateRom = api.validateRom;
pub const max_rom_size = api.max_rom_size;
pub const BattleChipGate = api.BattleChipGate;
pub const Rtc = api.Rtc;
pub const Solar = api.Solar;
pub const Peripheral = api.Peripheral;
pub const PeripheralOverrides = api.PeripheralOverrides;
pub const Gyro = api.Gyro;
pub const Tilt = api.Tilt;
pub const Options = api.Options;
pub const Emulator = api.Emulator;
pub const bundled_bios = api.bundled_bios;

test {
    _ = @import("hardware/e_reader.zig");
    _ = @import("state/codec.zig");
    _ = @import("tests/machine_tests.zig");
    _ = @import("tests/fuzz.zig");
    _ = @import("display/compositor.zig");
    _ = @import("core/link_cable.zig");
    _ = @import("cli/session.zig");
    _ = @import("netplay/recovery.zig");
    _ = @import("netplay/reconnect.zig");
    _ = @import("netplay/live.zig");
    _ = @import("netplay/control.zig");
    _ = @import("tests/wireless.zig");
    _ = @import("desktop/link_session.zig");
    if (@import("builtin").os.tag == .linux) _ = @import("desktop/desktop_movie.zig");
    _ = @import("desktop/desktop_config.zig");
    _ = @import("desktop/idle.zig");
    _ = @import("desktop/viewport.zig");
    _ = @import("desktop/macos_audio_outputs.zig");
    _ = @import("desktop/preferences.zig");
    _ = @import("desktop/playback_buffer.zig");
    _ = @import("desktop/lcd_shutdown.zig");
    _ = @import("desktop/scoped_settings.zig");
    _ = @import("desktop/save_hardware.zig");
    _ = @import("desktop/bios_settings.zig");
    _ = @import("media/processed_screenshot.zig");
    _ = @import("media/sharpness.zig");
    _ = @import("desktop/hid_gamepad.zig");
    _ = @import("desktop/controller_layout.zig");
    if (@import("builtin").os.tag == .linux) {
        _ = @import("desktop/linux_drop.zig");
        _ = @import("desktop/linux_gamepad.zig");
        _ = @import("desktop/linux_controller.zig");
        _ = @import("desktop/linux_link.zig");
        _ = @import("desktop/linux_sessions.zig");
        _ = @import("desktop/linux_players.zig");
        _ = @import("desktop/linux_motion_pad.zig");
        _ = @import("library/linux_library.zig");
    }
    _ = @import("desktop/motion_tilt.zig");
    _ = @import("desktop/controller_gestures.zig");
    _ = @import("desktop/gameplay_input.zig");
    _ = @import("desktop/game_session.zig");
    _ = @import("desktop/run_ahead.zig");
    _ = @import("desktop/windows/keyboard_window.zig");
    _ = @import("state/state_file.zig");
    _ = @import("state/mgba_state.zig");
    _ = @import("desktop/portable_backup.zig");
    _ = @import("desktop/shared_replay.zig");
    _ = @import("desktop/replay_source.zig");
    _ = @import("desktop/diagnostic.zig");
    _ = @import("state/named_states.zig");
    _ = @import("cheats/cheats.zig");
    _ = @import("desktop/desktop_recording.zig");
    _ = @import("desktop/last_session.zig");
    _ = @import("state/rewind.zig");
    _ = @import("patches/ips.zig");
    _ = @import("patches/xdelta.zig");
    _ = @import("library/playtime.zig");
    _ = @import("library/catalog.zig");
    _ = @import("library/library.zig");
    _ = @import("library/game_files.zig");
    _ = @import("library/library_page.zig");
    _ = @import("library/collections.zig");
    _ = @import("library/library_action.zig");
}

test {
    _ = @import("core/jit/tests.zig");
    _ = @import("core/arm_channel_mix.zig");
    _ = @import("core/arm_packed_audio.zig");
    _ = @import("core/arm_sprite_attributes.zig");
}

test "native host observes work RAM before and after a hooked guest store" {
    const std = @import("std");
    var rom: [24]u8 = undefined;
    // Store 42 in EWRAM, then IWRAM, then loop.
    for ([_]u32{ 0xe3a00402, 0xe3a0102a, 0xe5c01000, 0xe3a00403, 0xe5c01000, 0xeafffffe }, 0..) |op, i|
        std.mem.writeInt(u32, rom[4 * i ..][0..4], op, .little);
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom, .{});
    const Observation = struct {
        count: u32 = 0,
        external: u8 = 0,
        internal: u8 = 0,
        buttons: input.Buttons = 0,
        fn capture(self: *@This(), host: *Emulator, buttons: input.Buttons) void {
            self.count += 1;
            self.external = host.workRam(.ewram)[0];
            self.internal = host.workRam(.iwram)[0];
            self.buttons = buttons;
        }
    };
    var observation: Observation = .{};
    const buttons = input.Button.a.mask();
    try emu.runFrameWithHook(buttons, 0x08000010, &observation, Observation.capture);
    try std.testing.expectEqual(1, observation.count);
    try std.testing.expectEqual(42, observation.external);
    try std.testing.expectEqual(0, observation.internal);
    try std.testing.expectEqual(buttons, observation.buttons);
    try std.testing.expectEqual(42, emu.workRam(.iwram)[0]);
    try std.testing.expectEqual(256 * 1024, emu.workRam(.ewram).len);
    try std.testing.expectEqual(32 * 1024, emu.workRam(.iwram).len);
}
