const api = @import("lib.zig");
pub const video = api.video;
pub const input = api.input;
pub const AudioCapture = api.AudioCapture;
pub const sample_rate = api.sample_rate;
pub const SaveMemory = api.SaveMemory;
pub const cycles_per_frame = api.cycles_per_frame;
pub const frame_period_ns = api.frame_period_ns;
pub const Bios = api.Bios;
pub const validateRom = api.validateRom;
pub const max_rom_size = api.max_rom_size;
pub const Rtc = api.Rtc;
pub const Options = api.Options;
pub const Emulator = api.Emulator;
pub const bundled_bios = api.bundled_bios;

test {
    _ = @import("tests/machine_tests.zig");
    _ = @import("display/compositor.zig");
    _ = @import("core/link_cable.zig");
    _ = @import("desktop/desktop_config.zig");
    _ = @import("desktop/macos_audio_outputs.zig");
    _ = @import("desktop/preferences.zig");
    _ = @import("media/processed_screenshot.zig");
    _ = @import("media/sharpness.zig");
    _ = @import("desktop/hid_gamepad.zig");
    _ = @import("desktop/controller_gestures.zig");
    _ = @import("desktop/gameplay_input.zig");
    _ = @import("desktop/windows/keyboard_window.zig");
    _ = @import("state/state_file.zig");
    _ = @import("state/mgba_state.zig");
    _ = @import("desktop/portable_backup.zig");
    _ = @import("desktop/shared_replay.zig");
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
}
