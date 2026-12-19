//! Run a separate local link session inside the paused player's Mach window.
const std = @import("std");
const mach = @import("mach");
const gba = @import("libzaza");
const Link = @import("link_session.zig");
const cartridge = @import("../cartridge/cartridge.zig");
const Web = @import("windows/web_dialog.zig");
const gtk = @import("windows/gtk.zig");
const Key = @import("desktop_config.zig").Key;
const capacity = gba.LinkCable.capacity;
const Setup = struct { count: usize, mode: enum { same, choose, single } };

const Keys = [capacity]gba.input.LiveKeys;
// Each row follows input.Button order.
const layouts = [capacity][10]Key{
    .{ .z, .x, .backspace, .enter, .right, .left, .up, .down, .s, .a },
    .{ .j, .k, .u, .i, .h, .f, .t, .g, .o, .p },
    .{ .c, .v, .one, .two, .six, .four, .eight, .five, .w, .r },
    .{ .n, .m, .minus, .equal, .backslash, .semicolon, .left_bracket, .apostrophe, .period, .comma },
};

fn input(keys: *Keys, physical: Key, pressed: bool) void {
    for (layouts, keys) |row, *player| for (row, 0..) |code, i| {
        if (code != physical) continue;
        const button: gba.input.Button = @enumFromInt(i);
        if (pressed) player.press(button) else player.release(button);
        return;
    };
}

pub fn run(app: anytype, core: *mach.Core, cm: mach.Mod(mach.Core), window: mach.ObjectID) !bool {
    var arena = std.heap.ArenaAllocator.init(app.session.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = core.io;
    const reply = try Web.run(a, "Local Link Cable", .{ .width = 540, .height = 460 }, @embedFile("windows/linux_link.html"), "link:") orelse return false;
    const setup = try std.json.parseFromSliceLeaky(Setup, a, reply, .{});
    if (setup.count < 2 or setup.count > capacity) return error.InvalidPlayerCount;
    var roms: [capacity]?[]const u8 = @splat(null);
    roms[0] = app.rom;
    for (1..setup.count) |i| {
        roms[i] = switch (setup.mode) {
            .single => null,
            .same => app.rom,
            .choose => blk: {
                const title = try std.fmt.allocPrintSentinel(a, "Choose a GBA ROM for Player {d}", .{i + 1}, 0);
                const file = try gtk.choose(a, null, title.ptr, .open) orelse return false;
                break :blk try cartridge.loadRom(io, a, file);
            },
        };
    }
    const frames = try a.alloc(gba.video.Frame, setup.count);
    try app.session.flush(io);
    var link = try Link.open(a, io, app.capture.root, app.options, &@import("preferences.zig").user, roms[0..setup.count]);
    const result = play(app, core, cm, window, &link, frames);
    try link.close();
    return result;
}

fn play(app: anytype, core: *mach.Core, cm: mach.Mod(mach.Core), window: mach.ObjectID, link: *Link, frames: []gba.video.Frame) !bool {
    const io = core.io;
    const players = link.players();
    const host = players[0];
    app.session.machine.setAudioCapture(null);
    defer {
        app.link_frames = &.{};
        host.setAudioCapture(null);
        if (app.audio) |audio| {
            audio.buffer.discardQueued();
            audio.player.pause() catch {};
        }
        core.fmtTitle(window, "{s}", .{app.title}) catch {};
    }
    if (app.audio) |audio| try audio.player.play();
    var keys: Keys = @splat(.{});
    var focused = true;
    var paused = false;
    var deadline = std.Io.Clock.awake.now(io).nanoseconds;
    while (true) {
        var events = core.events(.poll);
        while (events.next()) |event| switch (event) {
            .close => return true,
            .focus_gained => focused = true,
            .focus_lost => {
                focused = false;
                keys = @splat(.{});
            },
            .key_press, .key_release => |key| {
                const pressed = event == .key_press;
                if (pressed and key.key == .escape) return false;
                if (pressed and key.key == .space) paused = !paused;
                input(&keys, switch (key.key) {
                    inline else => |k| @field(Key, @tagName(k)),
                }, pressed);
            },
            else => {},
        };
        const stopped = paused or (!focused and app.pause_unfocused);
        try core.fmtTitle(window, "Zaza · Link Cable · {d} players · {s}", .{ players.len, if (stopped) @as([]const u8, "Paused") else "Esc to return" });
        if (app.outputs.enabled and app.outputs.changed.load(.acquire)) {
            host.setAudioCapture(null);
            app.audio = app.outputs.sync(app.mix) catch |err| blk: {
                std.log.warn("Audio output change failed ({s})", .{@errorName(err)});
                break :blk app.audio;
            };
        }
        if (app.audio) |audio| {
            audio.buffer.setSourceRate(if (stopped) 0 else gba.sample_rate);
            host.setAudioCapture(&audio.capture);
        }
        if (!stopped) {
            var buttons: [capacity]gba.input.Buttons = undefined;
            for (&keys, &buttons) |*key, *bits| bits.* = key.sample();
            try link.cable.runPlayersFrame(buttons[0..players.len]);
            if (app.audio) |audio| audio.publish();
        }
        for (players, frames) |player, *frame| try player.snapshotFrame(frame);
        app.link_frames = frames;
        try core.tick(cm, io);
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        link.sample(now, focused and !stopped);
        deadline = @max(now, deadline + gba.frame_period_ns);
        if (deadline > now) try io.sleep(.fromNanoseconds(deadline - now), .awake);
    }
}
