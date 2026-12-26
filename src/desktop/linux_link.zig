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
const Live = @import("../netplay/live.zig");
const Netplay = @import("windows/netplay.zig");
const Setup = struct { count: usize, connection: Link.Connection, mode: enum { same, choose, single } };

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

pub fn run(app: anytype, core: *mach.Core, cm: mach.Mod(mach.Core), window: mach.ObjectID, online: bool) !bool {
    var arena = std.heap.ArenaAllocator.init(app.session.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = core.io;
    const config = if (online) try Netplay.choose(a) orelse return false else null;
    const setup: Setup = if (config) |net| .{ .connection = .network, .count = 2, .mode = if (net.same) .same else .choose } else local: {
        const reply = try Web.run(a, "Local Multiplayer", .{ .width = 540, .height = 506 }, @embedFile("windows/linux_link.html"), "link:") orelse return false;
        const local_setup = try std.json.parseFromSliceLeaky(Setup, a, reply, .{});
        if (local_setup.connection == .network) return error.InvalidLinkSession;
        break :local local_setup;
    };
    if (setup.count < 2 or setup.count > capacity) return error.InvalidPlayerCount;
    var roms: [capacity]?[]const u8 = @splat(null);
    roms[0] = app.rom;
    for (1..setup.count) |i| {
        roms[i] = switch (setup.mode) {
            .single => null,
            .same => app.rom,
            .choose => blk: {
                const title = try std.fmt.allocPrintSentinel(a, "Choose a GBA ROM for Player {d}", .{i + 1}, 0);
                const file = try gtk.choose(a, null, title.ptr, .rom) orelse return false;
                break :blk try cartridge.loadRom(io, a, file);
            },
        };
    }
    const frames = try a.alloc(gba.video.Frame, if (online) 1 else setup.count);
    try app.session.flush(io);
    var link = try Link.open(a, io, app.capture.root, app.options, &@import("preferences.zig").user, roms[0..setup.count], setup.connection);
    const result = play(app, core, cm, window, &link, frames, a, config);
    try link.close();
    return result;
}

fn play(app: anytype, core: *mach.Core, cm: mach.Mod(mach.Core), window: mach.ObjectID, link: *Link, frames: []gba.video.Frame, a: std.mem.Allocator, config: ?Live.Config) !bool {
    const io = core.io;
    const players = link.players();
    const host = players[0];
    const Players = @import("linux_players.zig");
    var title: [64]u8 = undefined;
    const connection: []const u8 = if (config != null) "Netplay" else if (link.cable.wireless != null) "Wireless Adapter" else "Link Cable";
    Players.publish(try std.fmt.bufPrint(&title, "{s} · {d} players", .{ connection, players.len }));
    defer Players.publish(app.title);
    app.session.machine.setAudioCapture(null);
    defer {
        app.link_frames = &.{};
        host.setAudioCapture(null);
        if (app.audio) |audio| {
            audio.buffer.extra_frame.store(false, .monotonic);
            audio.buffer.discardQueued();
            audio.player.pause() catch {};
        }
        core.fmtTitle(window, "{s}", .{app.title}) catch {};
    }
    if (app.audio) |audio| try audio.player.play();
    const layout = Netplay.layout(players[if (config) |net| net.index() else 0].machine.bus.rom);
    const network = if (config) |net| try Live.start(a, io, net, &link.cable, app.mix.muted_channels) else null;
    defer if (network) |net| net.stop();
    if (network != null) @memset(std.mem.sliceAsBytes(frames), 0);
    var shown: u64 = 0;
    var keys: Keys = @splat(.{});
    var focused = true;
    var paused = false;
    var space_held = false;
    var reset_held = false;
    var pacing: Pacing = .{ .deadline = std.Io.Clock.awake.now(io).nanoseconds };
    defer if (app.outputs.audio_stats) pacing.report(players.len);
    while (true) {
        var events = core.events(.poll);
        while (events.next()) |event| switch (event) {
            .close => return true,
            .focus_gained => focused = true,
            .focus_lost => {
                focused = false;
                space_held = false;
                reset_held = false;
                keys = @splat(.{});
            },
            .key_press, .key_release => |key| {
                const pressed = event == .key_press;
                if (pressed and key.key == .escape) return false;
                if (network == null and pressed and key.key == .f3) {
                    keys = @splat(.{});
                    @import("card.zig").scanLink(io, players) catch |err| std.log.warn("Cannot scan card ({s})", .{@errorName(err)});
                    pacing.deadline = std.Io.Clock.awake.now(io).nanoseconds;
                    continue;
                }
                if (pressed and key.key == .f1) {
                    keys = @splat(.{});
                    Players.choose(io) catch |err| std.log.warn("Cannot switch players ({s})", .{@errorName(err)});
                    pacing.deadline = std.Io.Clock.awake.now(io).nanoseconds;
                    continue;
                }
                if (key.key == .f5) {
                    if (pressed and !reset_held) {
                        if (network) |net| net.control.voteReset(io);
                    }
                    reset_held = pressed;
                }
                if (key.key == .space) {
                    if (pressed and !space_held) {
                        if (network) |net| net.requestPause() else paused = !paused;
                    }
                    space_held = pressed;
                }
                input(&keys, switch (key.key) {
                    inline else => |k| @field(Key, @tagName(k)),
                }, pressed);
            },
            else => {},
        };
        const stopped = network == null and (paused or (!focused and app.pause_unfocused));
        var counting = !stopped;
        if (network) |net| {
            const state = net.status();
            if (state.peer_left) return false;
            counting = shown > 0 and !state.paused and !state.stalled;
            var title_buf: [160]u8 = undefined;
            const label = if (shown == 0 and state.retry_seconds == 0 and state.reconnects == 0) Netplay.waiting(net.config.endpoint.host) else Netplay.title(&title_buf, net.config.endpoint.host, state);
            try core.fmtTitle(window, "Zaza · {s} · Space pause/resume · Esc exit", .{label});
        } else try core.fmtTitle(window, "Zaza · {s} · {d} players · {s}", .{ connection, players.len, if (stopped) @as([]const u8, "Paused") else "Esc to return" });
        if (app.outputs.enabled and app.outputs.changed.load(.acquire)) {
            if (network == null) host.setAudioCapture(null);
            app.audio = app.outputs.sync(app.mix) catch |err| blk: {
                std.log.warn("Audio output change failed ({s})", .{@errorName(err)});
                break :blk app.audio;
            };
        }
        if (app.audio) |audio| {
            // Cover bursts of CPU work across several stations, including
            // after the user switches devices mid-session.
            audio.buffer.extra_frame.store(players.len > 2, .monotonic);
            audio.buffer.setSourceRate(if (stopped) 0 else gba.sample_rate);
            if (network == null) host.setAudioCapture(&audio.capture);
        }
        const start = std.Io.Clock.awake.now(io).nanoseconds;
        if (network) |net| {
            const physical = if (@import("windows/linux_web.zig").gamepad) |pad| pad.physical.load(.acquire) else 0;
            shown = try net.poll(keys[0].sample() | layout.map(physical).buttons, focused, &frames[0], if (app.audio) |audio| &audio.buffer else null);
        } else if (!stopped) {
            var buttons: [capacity]gba.input.Buttons = undefined;
            for (&keys, &buttons) |*key, *bits| bits.* = key.sample();
            try link.cable.runPlayersFrame(buttons[0..players.len]);
            if (app.audio) |audio| audio.publish();
        }
        const ready = std.Io.Clock.awake.now(io).nanoseconds;
        if (pacing.present(ready, stopped)) {
            if (network == null) for (players, frames) |player, *frame| try player.snapshotFrame(frame);
            app.link_frames = frames;
            Players.poll();
            try core.tick(cm, io);
        }
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (!stopped and app.outputs.audio_stats) pacing.record(ready - start, now - ready);
        link.sample(now, focused and counting);
        if (pacing.deadline > now) try io.sleep(.fromNanoseconds(pacing.deadline - now), .awake);
    }
}

// Keep the emulation clock independent of presentation stalls. If an entire
// frame is late, run the next frame before presenting. Never skip two draws
// in a row because Mach also pumps window events during tick.
const Pacing = struct {
    const period = gba.frame_period_ns;
    deadline: i96,
    skipped: bool = false,
    skipped_count: u64 = 0,
    frames: u64 = 0,
    emulation_ns: i96 = 0,
    peak_emulation_ns: i96 = 0,
    peak_draw_ns: i96 = 0,

    fn present(self: *Pacing, ready: i96, paused: bool) bool {
        self.deadline += period;
        if (paused and self.deadline < ready) self.deadline = ready;
        // Bound catch-up after a long stall or system suspend.
        self.deadline = @max(self.deadline, ready - 2 * period);
        self.skipped = !self.skipped and ready >= self.deadline + period;
        if (self.skipped) self.skipped_count += 1;
        return !self.skipped;
    }

    fn record(self: *Pacing, emulation: i96, draw: i96) void {
        self.frames += 1;
        self.emulation_ns += emulation;
        self.peak_emulation_ns = @max(self.peak_emulation_ns, emulation);
        self.peak_draw_ns = @max(self.peak_draw_ns, draw);
    }

    fn report(self: Pacing, players: usize) void {
        if (self.frames == 0) return;
        std.debug.print("Link {d} players, {d} frames, emulation mean {d} us, peak {d} us, peak draw {d} us, {d} skipped draws\n", .{
            players, self.frames, @divTrunc(self.emulation_ns, self.frames * 1000), @divTrunc(self.peak_emulation_ns, 1000), @divTrunc(self.peak_draw_ns, 1000), self.skipped_count,
        });
    }
};

test "desktop link pacing retains short delays and bounds catch-up without starving input" {
    const period = Pacing.period;
    var clock: Pacing = .{ .deadline = 0 };
    try std.testing.expect(clock.present(period + 100, false));
    try std.testing.expectEqual(period, clock.deadline);
    try std.testing.expect(!clock.present(period * 100, false));
    try std.testing.expectEqual(period * 98, clock.deadline);
    try std.testing.expect(clock.present(period * 100, false));
    try std.testing.expect(clock.present(period * 200, true));
    try std.testing.expectEqual(period * 200, clock.deadline);
    try std.testing.expectEqual(1, clock.skipped_count);
}
