const std = @import("std");
const mach = @import("mach");
const gba = @import("libzaza");
const cartridge = @import("../cartridge/cartridge.zig");
const Renderer = @import("linux_renderer.zig");
const Playback = @import("desktop_audio.zig");
const Keyboard = @import("windows/keyboard_window.zig");
const Prefs = @import("preferences.zig");
const Config = @import("desktop_config.zig");
const Settings = @import("scoped_settings.zig");
const Library = @import("../library/linux_library.zig");
const Menu = @import("linux_settings.zig");
const AudioSettings = @import("audio_settings.zig");
const Session = @import("game_session.zig");
const GameplayInput = @import("gameplay_input.zig");
const LinuxWeb = @import("windows/linux_web.zig");
const Playtime = @import("../library/playtime.zig");
const Modules = mach.Modules(.{ mach.Core, App });

fn openAudio(playback: *Playback, allocator: std.mem.Allocator, settings: AudioSettings) ?*Playback {
    playback.init(allocator, settings) catch |err| {
        std.log.warn("Playing without audio because the output failed to open ({s})", .{@errorName(err)});
        return null;
    };
    return playback;
}

fn loadPreferences(init: std.process.Init) !void {
    Prefs.user = .{ .allocator = init.gpa, .io = init.io, .path = try Prefs.userPath(init) };
    try Prefs.user.reload();
}

pub fn settingsWindow(init: std.process.Init) !void {
    try loadPreferences(init);
    defer init.gpa.free(Prefs.user.text);
    try Menu.edit();
}

pub fn play(init: std.process.Init, options: cartridge.Options, direct: ?[]const u8, volume: ?u8, audio_stats: bool) !void {
    try loadPreferences(init);
    defer init.gpa.free(Prefs.user.text);
    const arena = init.arena.allocator();
    const data = init.environ_map.get("XDG_DATA_HOME") orelse "";
    const base = if (std.fs.path.isAbsolute(data)) data else try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse return error.MissingHomeDirectory, ".local/share" });
    const root = try std.fs.path.join(arena, &.{ base, "zaza" });
    while (true) {
        var pool = std.heap.ArenaAllocator.init(init.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const game: Library.Game = if (direct) |file| .{ .path = file, .rom = try cartridge.loadRom(init.io, a, file), .hash = "" } else try Library.choose(a, init.io, root) orelse return;
        const back = runGame(init, a, root, options, game, volume, audio_stats) catch |err| {
            if (direct != null) return err;
            try Menu.showError(err);
            continue;
        };
        if (game.hash.len != 0 and Prefs.user.trackPlaytime()) {
            try Prefs.user.save(&.{
                .{ .rom = null, .key = try std.fmt.allocPrint(a, "played.{s}", .{game.hash}), .value = try std.fmt.allocPrint(a, "{d}", .{std.Io.Clock.real.now(init.io).toSeconds()}) },
            });
        }
        if (!back and direct != null) return;
        // Mach releases the GPU but keeps the Linux display connection until
        // process exit. Replace this player after flushing saves and preferences
        // so repeated launches never retain an old window or event thread.
        const exe = try std.process.executablePathAlloc(init.io, a);
        const args = try init.minimal.args.toSlice(a);
        const argv = try a.dupe([]const u8, if (direct == null) args else &.{exe});
        argv[0] = exe;
        return std.process.replace(init.io, .{ .argv = argv });
    }
}

fn runGame(init: std.process.Init, arena: std.mem.Allocator, root: []const u8, options: cartridge.Options, game: Library.Game, volume: ?u8, audio_stats: bool) !bool {
    const path = game.path;
    const rom = game.rom;
    const digest = Session.imageHash(rom);
    const settings = Settings.load(digest);
    const config = try Config.load(init.io, arena, Prefs.user.text);
    // Open the sound device while the main thread prepares the cartridge and save file.
    // Playback must stay at a stable address for the entire callback lifetime.
    var playback: Playback = undefined;
    var opening = if (volume != 0) init.io.async(openAudio, .{ &playback, init.gpa, settings.playback(.fromFlag(volume)) }) else null;
    errdefer if (opening) |*task| {
        if (task.await(init.io)) |audio| audio.deinit();
    };
    const session = try Session.create(init.gpa, arena, init.io, .{
        .rom = rom,
        .digest = digest,
        .rewind_seconds = config.rewind_seconds,
        .preferences = &Prefs.user,
        .options = try @import("bios_settings.zig").resolve(arena, root, &Prefs.user, digest, options),
        .paths = .{
            .states = try std.fs.path.join(arena, &.{ root, "states" }),
            .cheats = try std.fs.path.join(arena, &.{ root, "cheats" }),
        },
    });
    defer session.deinit(init.io);
    const saves = try std.fs.path.join(arena, &.{ root, "saves" });
    _ = try session.openBattery(arena, init.io, saves, options.save.path, null);
    if (std.Io.Dir.cwd().access(init.io, session.cheat_path, .{})) |_| {
        try session.loadCheats(init.io, null);
    } else |err| if (err != error.FileNotFound) return err;
    try session.setRunAhead(settings.effective(.run_ahead) == 1);
    var modules: Modules = undefined;
    try modules.init(arena, init.io);
    defer modules.deinit(arena);
    const app = &modules.mods.app;
    app.* = .{
        .session = session,
        .settings = settings,
        .config = config,
        .title = try std.fmt.allocPrintSentinel(arena, "Zaza - {s}", .{std.fs.path.basename(path)}, 0),
    };
    if (opening) |*task| {
        app.audio = task.await(init.io);
        opening = null;
        if (app.audio) |audio| session.machine.setAudioCapture(&audio.capture);
    }
    defer if (app.audio) |audio| {
        audio.deinit();
        if (audio_stats) {
            const stats = audio.buffer.pacing.?;
            const queued_ms = stats.queued_total * 1000 / @max(1, stats.callbacks) / gba.sample_rate;
            std.debug.print("Audio {d} Hz, {d} complete callbacks, mean queue {d} ms, {d} underruns, {d} missing output frames, {d} dropped source frames\n", .{
                audio.buffer.rate, stats.callbacks, queued_ms, stats.underruns, stats.missing_frames, audio.dropped,
            });
        }
    };
    modules.get(.app).run(.main);
    try session.flush(init.io);
    if (game.hash.len == 40 and Prefs.user.trackPlaytime()) try app.playtime.flush(init.io, root, game.hash[0..40]);
    if (app.failure) |err| return err;
    return app.back;
}

const Command = enum { menu, cancel, toggle_pause, save_state, load_state, states, cheats, toggle_mute, library, restart_game, stop_game };
const App = struct {
    pub const mach_module = .app;
    pub const mach_systems = .{ .main, .render };
    back: bool = false,
    playtime: Playtime.Timer = .{},
    session: *Session,
    paused: bool = false,
    settings: Settings,
    config: Config,
    title: [:0]const u8,
    failure: ?anyerror = null,
    audio: ?*Playback = null,
    renderer: ?Renderer = null,
    frame: gba.video.Frame = undefined,
    pub fn main(app: *App, core: *mach.Core, mod: mach.Mod(App), cm: mach.Mod(mach.Core), io: std.Io) void {
        app.run(core, mod, cm, io) catch |err| {
            app.failure = err;
        };
    }
    fn run(app: *App, core: *mach.Core, mod: mach.Mod(App), cm: mach.Mod(mach.Core), io: std.Io) !void {
        try core.init(io);
        defer core.deinit() catch {};
        const window = try core.windows.new(.{ .title = app.title, .vsync_mode = if (app.settings.effective(.vsync) == 1) .triple else .none_max_throughput, .width = 960, .height = 640, .on_render = mod.id.render });
        defer if (app.renderer) |r| r.deinit();
        const bindings = Keyboard.effective(app.session.rom_hash);
        var keys: GameplayInput = .{};
        var pad: @import("linux_gamepad.zig").Listener = .{};
        pad.start() catch |err| std.log.warn("Gamepad unavailable ({s})", .{@errorName(err)});
        defer pad.close();
        LinuxWeb.gamepad = &pad;
        defer LinuxWeb.gamepad = null;
        const session = app.session;
        var fast_key: ?Config.Key = null;
        var rewind_key: ?Config.Key = null;
        var shown_speed: ?Config.Speed = .normal;
        var focused = true;
        // The first tick also creates the window and Vulkan pipeline. Allow one
        // extra frame of catch-up so audio can prime without a sleep between
        // the second and third frames. Keep normal stall recovery after that.
        var starting = app.audio != null;
        var deadline = std.Io.Clock.awake.now(io).nanoseconds;
        while (true) {
            var cmd: ?Command = null;
            var step = false;
            var redraw_strip = false;
            var events = core.events(.poll);
            while (events.next()) |event| switch (event) {
                .close => return,
                .focus_gained => focused = true,
                .focus_lost => {
                    focused = false;
                    keys = .{};
                    fast_key = null;
                    rewind_key = null;
                    session.finishRewind();
                },
                .key_press, .key_release, .key_repeat => |key| {
                    const pressed = event == .key_press;
                    if (pressed and key.key == .escape) return;
                    const physical: Config.Key = switch (key.key) {
                        inline else => |k| @field(Config.Key, @tagName(k)),
                    };
                    if (event == .key_release) {
                        if (fast_key == physical) fast_key = null;
                        if (rewind_key == physical) {
                            rewind_key = null;
                            session.finishRewind();
                        }
                    }
                    if (rewind_key != null) {
                        if (event != .key_release and (physical == .left or physical == .right)) {
                            redraw_strip = session.moveRewind(if (physical == .left) .older else .newer) or redraw_strip;
                        }
                        continue;
                    }
                    if (event == .key_repeat) continue;
                    if (pressed) {
                        const mods = key.mods;
                        if (app.config.action(physical, .{ .ctrl = mods.control, .shift = mods.shift, .alt = mods.alt, .meta = mods.super })) |action| switch (action) {
                            .fastForward => {
                                fast_key = physical;
                                continue;
                            },
                            .rewind => {
                                if (cmd == null and session.canRewind()) {
                                    keys = .{};
                                    step = false;
                                    rewind_key = physical;
                                    session.beginRewind(std.Io.Clock.awake.now(io).nanoseconds);
                                    redraw_strip = true;
                                }
                                continue;
                            },
                            else => {},
                        };
                    }
                    if (bindings.button(physical)) |button| {
                        if (pressed) keys.buttons.press(button) else keys.buttons.release(button);
                    } else if (bindings.turboButton(physical)) |button| {
                        if (pressed) keys.turbo_keys.press(button) else keys.turbo_keys.release(button);
                    } else if (bindings.optional_keys[2] == physical) {
                        keys.cheat_held = pressed;
                        if (pressed) keys.cheat_pending = true;
                    } else if (pressed) switch (physical) {
                        .f1 => cmd = .menu,
                        .f2 => session.speed = session.speed.cycleFastForward(),
                        .f5 => cmd = .save_state,
                        .f8 => cmd = .load_state,
                        .f6 => cmd = .states,
                        .f7 => cmd = .cheats,
                        .f9 => cmd = .library,
                        .f10 => step = app.paused,
                        .space => cmd = .toggle_pause,
                        else => {},
                    };
                },
                else => {},
            };
            if (cmd) |command| {
                fast_key = null;
                keys = .{};
                app.playtime.sample(0, false);
                if (app.audio) |audio| {
                    audio.buffer.discardQueued();
                    if (!app.paused) audio.player.pause() catch {};
                }
                const done = app.perform(io, command) catch |err| blk: {
                    Menu.showError(err) catch std.log.err("Player command failed ({s})", .{@errorName(err)});
                    break :blk false;
                };
                if (done) return;
                if (!app.paused) if (app.audio) |audio| {
                    audio.player.play() catch {};
                };
                deadline = std.Io.Clock.awake.now(io).nanoseconds;
            }
            const rewinding = rewind_key != null;
            const speed = session.speed.effective(fast_key != null, app.paused or rewinding);
            if (!rewinding and speed != shown_speed) {
                try core.fmtTitle(window, "{s} · {s}", .{ app.title, speed.label() });
                shown_speed = speed;
            }
            if (app.audio) |audio| {
                const rate = if (rewinding) 0 else speed.audioRate();
                audio.buffer.setSourceRate(rate);
                session.machine.setAudioCapture(if (rate == 0) null else &audio.capture);
            }
            if (rewinding) {
                if (session.advanceRewind(std.Io.Clock.awake.now(io).nanoseconds) or redraw_strip) {
                    try session.machine.snapshotFrame(&app.frame);
                    _ = session.history.drawStrip(&app.frame);
                    try core.fmtTitle(window, "{s} · Rewind {d}/{d}", .{ app.title, session.history.cursor.? + 1, session.history.count + 1 });
                    shown_speed = null;
                }
            } else {
                const controller: GameplayInput.Pad = .{ .buttons = if (focused) pad.sample() else 0 };
                if (!app.paused or step) {
                    for (0..speed.framesPerTick()) |_| {
                        try session.runFrame(keys.sample(controller), keys.sampleCheatButton(controller));
                        if (app.audio) |audio| {
                            if (speed.audioRate() != 0) audio.publish();
                        }
                    }
                }
                if (!app.paused and speed == .normal and session.run_ahead != null) {
                    session.preview(keys, controller, &app.frame) catch {
                        try session.machine.snapshotFrame(&app.frame);
                    };
                } else try session.machine.snapshotFrame(&app.frame);
            }
            try core.tick(cm, io);
            app.playtime.sample(std.Io.Clock.awake.now(io).nanoseconds, focused and !app.paused and !rewinding);
            deadline += gba.frame_period_ns;
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            if (deadline > now) try io.sleep(.fromNanoseconds(deadline - now), .awake) else if (now - deadline > gba.frame_period_ns) {
                deadline = if (starting) now - gba.frame_period_ns else now;
            }
            starting = false;
        }
    }
    fn perform(app: *App, io: std.Io, command: Command) !bool {
        const a = std.heap.page_allocator;
        const muted = if (app.audio) |audio| audio.buffer.muted.load(.monotonic) else true;
        var choice = command;
        if (choice == .menu) {
            const html = try std.fmt.allocPrintSentinel(a, @embedFile("windows/quick_menu.html"), .{
                if (app.paused) @as([]const u8, "toggle_pause") else "cancel",
                if (app.paused) @as([]const u8, "Resume") else "Back to Game",
                if (app.session.states.occupied[0]) @as([]const u8, "") else "disabled",
                if (app.audio != null) @as([]const u8, "") else "disabled",
                if (muted) @as([]const u8, "Unmute Audio") else "Mute Audio",
                "<button value=states>Manage Save States…</button><button value=cheats>Cheats…</button>",
                "↑ ↓ Select　 Enter Confirm　 Esc Back",
            }, 0);
            defer a.free(html);
            const reply = try @import("windows/web_dialog.zig").run(a, "Quick Menu", .{ .width = 330, .height = 450 }, html.ptr, "choose:") orelse return false;
            defer a.free(reply);
            choice = std.meta.stringToEnum(Command, reply) orelse return false;
        }
        switch (choice) {
            .cancel, .menu => {},
            .toggle_pause => app.paused = !app.paused,
            .save_state => try app.session.states.save(a, io, 0, app.session.machine),
            .load_state => {
                try app.session.states.load(a, io, 0, app.session.machine);
                app.session.clearHistory();
            },
            .toggle_mute => if (app.audio) |audio| {
                audio.buffer.muted.store(!muted, .monotonic);
            } else return error.AudioDisabledAtLaunch,
            .states => try app.manageStates(io),
            .cheats => {
                try app.session.loadCheats(io, null);
                var edited = try @import("windows/cheat_window.zig").edit(a, app.title, app.session.cheats.entries, app.session.cheatGameId()) orelse return false;
                errdefer edited.deinit();
                try app.session.replaceCheats(io, &edited);
                app.session.clearHistory();
            },
            .library, .stop_game => {
                app.back = choice == .library;
                return true;
            },
            .restart_game => {
                const battery = try a.create(gba.SaveMemory);
                defer a.destroy(battery);
                battery.* = app.session.machine.saveMemory().*;
                try app.session.machine.init(app.session.machine.machine.bus.rom, app.session.boot);
                app.session.machine.saveMemory().* = battery.*;
                if (app.audio) |audio| app.session.machine.setAudioCapture(&audio.capture);
                app.session.clearHistory();
                app.paused = false;
            },
        }
        return false;
    }

    fn manageStates(app: *App, io: std.Io) !void {
        const Named = @import("../state/named_states.zig");
        while (true) {
            var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer pool.deinit();
            const a = pool.allocator();
            const entries = try Named.list(a, io, app.session.states);
            const choice = try @import("windows/state_manager.zig").choose(a, io, app.session.states, app.title, entries, false) orelse return;
            if (choice.action == .load_slot) return error.InvalidStateSelection;
            try app.session.applyStateChoice(a, io, entries, choice);
            if (choice.action == .load) {
                app.session.clearHistory();
                return;
            }
        }
    }
    pub fn render(app: *App, core: *mach.Core) void {
        const window = core.windows.getValue(core.window);
        if (app.renderer == null) app.renderer = Renderer.init(window.device, window.framebuffer_format);
        app.renderer.?.draw(window, &app.frame, app.settings.effective(.scaling) != 0);
    }
};
