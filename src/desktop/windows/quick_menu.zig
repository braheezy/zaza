const std = @import("std");

pub const Options = struct {
    paused: bool,
    can_load: bool,
    muted: ?bool,
    extra: []const u8 = "",
    hint: []const u8,
    replay: bool = false,
};

pub fn render(a: std.mem.Allocator, options: Options) ![:0]u8 {
    var buttons: std.Io.Writer.Allocating = .init(a);
    defer buttons.deinit();
    const w = &buttons.writer;
    if (options.replay) {
        try w.writeAll(if (options.paused) "<button id=done autofocus value=toggle_pause>Resume Replay</button>" else "<button id=done autofocus value=cancel>Back to Replay</button><button value=toggle_pause>Pause Replay</button>");
    } else {
        try w.writeAll(if (options.paused) "<button id=done autofocus value=toggle_pause>Resume</button>" else "<button id=done autofocus value=cancel>Back to Game</button>");
        try w.writeAll("<button value=save_state>Quick Save</button>");
        try w.writeAll(if (options.can_load) "<button value=load_state>Quick Load</button>" else "<button disabled>Quick Load</button>");
    }
    if (options.muted) |muted| {
        try w.writeAll(if (muted) "<button value=toggle_mute>Unmute Audio</button>" else "<button value=toggle_mute>Mute Audio</button>");
    } else if (!options.replay) try w.writeAll("<button disabled>Mute Audio</button>");
    try w.writeAll(options.extra);
    try w.writeAll("<hr>");
    if (options.replay) {
        try w.writeAll("<button value=close_replay>Close Replay</button>");
    } else {
        try w.writeAll(
            \\<button value=library>Game Library…</button>
            \\<button value=restart_game>Restart Game</button>
            \\<button value=stop_game>Stop Game</button>
        );
    }
    return std.fmt.allocPrintSentinel(a, @embedFile("quick_menu.html"), .{ buttons.written(), options.hint }, 0);
}
