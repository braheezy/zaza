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
    _ = @import("machine_tests.zig");
    _ = @import("link_cable.zig");
    _ = @import("desktop_config.zig");
    _ = @import("state_file.zig");
    _ = @import("mgba_state.zig");
    _ = @import("named_states.zig");
    _ = @import("cheats.zig");
    _ = @import("desktop_recording.zig");
    _ = @import("rewind.zig");
    _ = @import("ips.zig");
    _ = @import("xdelta.zig");
    _ = @import("library.zig");
    _ = @import("library_page.zig");
    _ = @import("library_action.zig");
}
