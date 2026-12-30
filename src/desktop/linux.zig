const std = @import("std");
const mach = @import("mach");
const gba = @import("libzaza");
const cartridge = @import("../cartridge/cartridge.zig");
const MotionPad = @import("linux_motion_pad.zig");
const Renderer = @import("linux_renderer.zig");
const Outputs = @import("linux_audio_outputs.zig");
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
const gtk = @import("windows/gtk.zig");
const LinuxWeb = @import("windows/linux_web.zig");
const Playtime = @import("../library/playtime.zig");
const Last = @import("last_session.zig");
const Layout = @import("controller_layout.zig");
const Gestures = @import("controller_gestures.zig");
const Speedrun = @import("speedrun_controls.zig");
const Replay = @import("shared_replay.zig");
const ReplaySource = @import("replay_source.zig");
const Capture = @import("linux_capture.zig");
const Fps = @import("fps.zig");
const Modules = mach.Modules(.{ mach.Core, App });

fn openAudio(outputs: *Outputs, settings: AudioSettings) ?*Playback {
    return outputs.sync(settings) catch |err| {
        std.log.warn("Playing without audio because the output failed to open ({s})", .{@errorName(err)});
        return null;
    };
}

const Profile = @import("linux_backup.zig");

pub fn backup(init: std.process.Init, path: []const u8, restoring: bool) !void {
    const profile = try Profile.open(init);
    defer profile.close();
    try profile.transfer(path, restoring);
}

pub fn settingsWindow(init: std.process.Init) !void {
    const profile = try Profile.open(init);
    defer profile.close();
    var pad: @import("linux_gamepad.zig").Listener = .{};
    try pad.start();
    defer pad.close();
    LinuxWeb.gamepad = &pad;
    defer LinuxWeb.gamepad = null;
    try Menu.edit(profile);
}

const Drop = @import("linux_drop");
const Sessions = @import("linux_sessions.zig");
const Start = enum { automatic, library, resume_last };
const Exit = union(enum) { quit, library, stop, open: Sessions.Request };

pub fn openReplay(init: std.process.Init, options: cartridge.Options, path: []const u8, flags: Settings.Launch, audio_stats: bool) !void {
    watchReplay(init, options, path, flags, audio_stats) catch |err| {
        try Menu.showError(err);
        return err;
    };
}

fn watchReplay(init: std.process.Init, options: cartridge.Options, path: []const u8, flags: Settings.Launch, audio_stats: bool) !void {
    const Viewer = @import("linux_replay.zig");
    const profile = try Profile.open(init);
    defer profile.close();
    const root = profile.paths.root;
    const a = init.arena.allocator();
    const source = try ReplaySource.File.open(a, init.io, path);
    const game = try Viewer.choose(a, init.gpa, init.io, root, source) orelse return;
    var launch = try Viewer.chooseOptions(a, init.io, root, source, game.rom, options) orelse return;
    while (true) {
        var attempt = std.heap.ArenaAllocator.init(init.gpa);
        defer attempt.deinit();
        _ = runGame(init, attempt.allocator(), root, launch, game, flags, audio_stats, source) catch |err| {
            if (err != error.DifferentCartridge and err != error.InvalidBiosSize) return err;
            launch.bios_path = try Viewer.chooseBios(a, source) orelse return;
            continue;
        };
        return;
    }
}

pub fn play(init: std.process.Init, options: cartridge.Options, direct: ?[]const u8, flags: Settings.Launch, audio_stats: bool, replay: ?[]const u8, start: Start) !void {
    const profile = try Profile.open(init);
    defer profile.close();
    const root = profile.paths.root;
    var restore = start == .resume_last or (start == .automatic and direct == null and std.meta.eql(options, cartridge.Options{}) and Prefs.user.resumeOnLaunch());
    while (true) {
        var pool = std.heap.ArenaAllocator.init(init.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const resuming = restore;
        restore = false;
        const saved = if (resuming) Library.resumeLast(a, init.io, root, start == .automatic) catch |err| {
            try Menu.showError(err);
            continue;
        } else null;
        const game = saved orelse if (direct) |file| try Library.direct(a, init.io, file) else try Library.choose(a, init.io, profile) orelse return;
        const bundle = if (replay) |path| try ReplaySource.File.open(a, init.io, path) else null;
        const next = runGame(init, a, root, options, game, flags, audio_stats, bundle) catch |err| {
            if (direct != null) return err;
            try Menu.showError(err);
            continue;
        };
        if (next == .quit and (direct != null or saved != null)) return;
        // Mach releases the GPU but keeps the Linux display connection until
        // process exit. Replace this player after flushing saves and preferences
        // so repeated launches never retain an old window or event thread.
        const exe = try std.process.executablePathAlloc(init.io, a);
        // A return to the library must not immediately reopen the game we just closed.
        const argv: []const []const u8 = switch (next) {
            .open => |request| switch (request) {
                .resume_last => &.{ exe, "--resume-last" },
                .rom => |path| &.{ exe, path },
            },
            else => blk: {
                if (direct != null or start == .resume_last) break :blk &.{ exe, "--new-window" };
                const args = try init.minimal.args.toSlice(a);
                const prefix: []const []const u8 = if (start == .library) &.{exe} else &.{ exe, "--new-window" };
                break :blk try std.mem.concat(a, []const u8, &.{ prefix, args[1..] });
            },
        };
        return std.process.replace(init.io, .{ .argv = argv });
    }
}

fn gameStartup(arena: std.mem.Allocator, root: []const u8, game: Library.Game, launch: cartridge.Options) !Session.Startup {
    const digest = Session.imageHash(game.rom);
    return .{
        .rom = game.rom,
        .digest = digest,
        .preferences = if (game.checkpoint == null) &Prefs.user else null,
        .options = if (game.checkpoint) |saved| saved.meta.cartridge.options else try @import("bios_settings.zig").resolve(arena, root, &Prefs.user, digest, launch),
        .paths = .{
            .root = root,
            .states = try std.fs.path.join(arena, &.{ root, "states" }),
            .cheats = try std.fs.path.join(arena, &.{ root, "cheats" }),
        },
    };
}

const Loaded = struct {
    paused: bool = false,
    reused: ?@import("../state/save_file.zig").Session,
};

fn loadGameFiles(arena: std.mem.Allocator, io: std.Io, root: []const u8, game: Library.Game, options: cartridge.Options, session: *Session, previous: ?*Session) !Loaded {
    const saves = try std.fs.path.join(arena, &.{ root, "saves" });
    const reused = try session.openBattery(arena, io, saves, options.save.path, if (previous) |old| old.save else null);
    try session.openClock(arena, io, reused, options.rtc_start == null, localOffset);
    if (std.Io.Dir.cwd().access(io, session.cheat_path, .{})) |_| {
        try session.loadCheats(io, null);
    } else |err| if (err != error.FileNotFound) return err;
    session.configureBoot(Prefs.user.hardcore(), game.resume_game or game.checkpoint != null);
    if (!game.resume_game and game.checkpoint == null) return .{ .reused = reused };
    const checkpoint = game.checkpoint orelse try Last.readPath(arena, io, try Last.gamePath(arena, root, game.hash, .zaza));
    try checkpoint.restore(session.gpa, session.states, session.machine, if (reused orelse session.save) |save| save.exists else false);
    session.speed = checkpoint.meta.speed;
    return .{ .paused = checkpoint.meta.paused, .reused = reused };
}

fn runGame(init: std.process.Init, arena: std.mem.Allocator, root: []const u8, launch_options: cartridge.Options, game: Library.Game, flags: Settings.Launch, audio_stats: bool, replay: ?ReplaySource.File) !Exit {
    const rom = game.rom;
    var start = try gameStartup(arena, root, game, launch_options);
    const digest = start.digest;
    const options = start.options;
    var settings = Settings.load(digest);
    const config = try Config.load(init.io, arena, Prefs.user.text);
    // Open the sound device while the main thread prepares the cartridge and save file.
    // Playback must stay at a stable address for the entire callback lifetime.
    var outputs: Outputs = .{ .allocator = init.gpa, .enabled = flags.muted != true, .audio_stats = audio_stats };
    defer outputs.deinit();
    var opening = if (outputs.enabled) init.io.async(openAudio, .{ &outputs, settings.playback(flags) }) else null;
    errdefer if (opening) |*task| {
        _ = task.await(init.io);
    };
    start.rewind_seconds = config.rewind_seconds;
    // Keep the session address stable while replacing its cartridge-owned allocations.
    var cartridge_pool = std.heap.ArenaAllocator.init(init.gpa);
    defer cartridge_pool.deinit();
    var storage = (try Session.create(init.gpa, cartridge_pool.allocator(), init.io, start)).*;
    const session = &storage;
    defer session.deinit(init.io);
    var viewer: ?Replay.Player = null;
    var paused = false;
    if (replay) |source| {
        var movie_options = options;
        movie_options.boot = launch_options.boot;
        viewer = try source.player(arena, init.io, rom, movie_options, session.boot);
        if (source.info().display) |display| try display.apply(&settings);
    } else {
        paused = (try loadGameFiles(cartridge_pool.allocator(), init.io, root, game, options, session, null)).paused;
        try session.setRunAhead(settings.effective(.run_ahead) == 1);
    }
    var modules: Modules = undefined;
    try modules.init(arena, init.io);
    defer modules.deinit(arena);
    const app = &modules.mods.app;
    const mmpx = settings.effective(.filtering) == @intFromEnum(@import("../media/processed_screenshot.zig").Filter.mmpx);
    const affine = settings.effective(.affine_2x) != 0 and !mmpx;
    app.* = .{
        .arena = arena,
        .cartridge_pool = &cartridge_pool,
        .launch_options = launch_options,
        .sources = game.sources,
        .enhanced = null,
        .affine = null,
        .session = session,
        .viewer = viewer,
        .rom = rom,
        .options = options,
        .paused = paused,
        .capture = try Capture.init(arena, root, game, session, settings),
        .launch = flags,
        .outputs = &outputs,
        .mix = settings.playback(flags),
        .pause_unfocused = (Prefs.user.number(null, "pause_unfocused") orelse 0) != 0,
        .settings = settings,
        .config = config,
        .title = if (replay) |source| try std.fmt.allocPrintSentinel(arena, "{s} · {s}", .{ source.info().title, @as([]const u8, if (source == .movie) "BK2 Replay" else "Replay") }, 0) else try game.title(arena),
    };
    if (replay == null) {
        session.bindRunMonitor(&app.speedrun_panel.monitor, game.resume_game or game.checkpoint != null);
        if (paused) session.noteAssist(.emulator_pause);
        if (game.sources.len == 1 and game.sources[0].member == null) {
            const path = game.sources[0].path;
            app.recent_path = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(init.io, arena), path });
        }
        app.indexGame(init.io);
    }
    defer if (app.enhanced) |buffer| init.gpa.destroy(buffer);
    defer if (app.affine) |buffer| init.gpa.destroy(buffer);
    if (mmpx or affine) app.enhanced = try init.gpa.create(Renderer.Enlarged);
    if (affine) app.affine = try init.gpa.create(gba.video.AffineFrame);
    if (opening) |*task| {
        app.audio = task.await(init.io);
        opening = null;
    }
    defer app.capture.close(init.io);
    defer app.capture.finishMovie() catch |err| std.log.err("Could not finish movie ({s})", .{@errorName(err)});
    app.video_thread.configure(init.io, init.gpa, settings, flags);
    defer app.video_thread.deinit();
    modules.get(.app).run(.main);
    try app.capture.finishMovie();
    if (app.failure) |err| return err;
    if (app.faulted) return .library;
    if (replay != null) return .quit;
    try app.checkpoint(init.io, app.next != .open);
    return app.next;
}

// Linux libc extends struct tm with the local UTC offset and time zone name.
const LocalTime = extern struct { calendar: [9]c_int, offset: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(seconds: *const std.c.time_t, result: *LocalTime) ?*LocalTime;

fn localOffset(io: std.Io) i64 {
    const now: std.c.time_t = @intCast(std.Io.Clock.real.now(io).toSeconds());
    var result: LocalTime = undefined;
    return if (localtime_r(&now, &result)) |local| local.offset else 0;
}

const Players = @import("linux_players.zig");
const Command = enum { scan_card, close_replay, motion_pad, players, dropped_file, open_rom, open_replay, apply_patch, sessions, settings, test_rumble, new_player, import_mgba, link, netplay, movie, record, report, screenshot, processed, pause_unfocused, menu, cancel, toggle_pause, save_state, load_state, states, accessories, achievements, speedrun_timer, speedrun_retry, cheats, toggle_mute, library, restart_game, stop_game };
fn allowedInReplay(command: Command) bool {
    return switch (command) {
        .menu, .close_replay, .toggle_mute, .players, .dropped_file, .new_player, .movie, .toggle_pause, .screenshot, .processed => true,
        else => false,
    };
}

const App = struct {
    pub const mach_module = .app;
    pub const mach_systems = .{ .main, .render };
    arena: std.mem.Allocator,
    cartridge_pool: *std.heap.ArenaAllocator,
    launch_options: cartridge.Options,
    sources: []const @import("../library/library_archive.zig").Source,
    next: Exit = .quit,
    recent_path: ?[]const u8 = null,
    faulted: bool = false,
    playtime: Playtime.Timer = .{},
    session: *Session,
    viewer: ?Replay.Player,
    rom: []const u8,
    options: cartridge.Options,
    link_frames: []const gba.video.Frame = &.{},
    capture: Capture,
    mix: AudioSettings,
    launch: Settings.Launch,
    video_thread: @import("video_thread.zig") = .{},
    pause_unfocused: bool,
    fps: Fps = .{},
    meters: bool = false,
    viewport: @import("viewport.zig") = .{ .x = 0, .y = 0, .width = gba.video.width, .height = gba.video.height },
    notice: Fps.StateNotice.Timer = .{},
    achievement_panel: @import("windows/achievements.zig").Panel = .{},
    speedrun_panel: @import("windows/speedrun.zig").Panel = .{},
    slot: usize = 0,
    paused: bool = false,
    settings: Settings,
    config: Config,
    title: [:0]const u8,
    failure: ?anyerror = null,
    outputs: *Outputs,
    motion_pad: MotionPad = .{},
    device: @import("linux_controller.zig") = .{},
    audio: ?*Playback = null,
    preview_running: bool = false,
    renderer: ?Renderer = null,
    enhanced: ?*Renderer.Enlarged,
    affine: ?*gba.video.AffineFrame,
    frame: gba.video.Frame = undefined,
    pub fn main(app: *App, core: *mach.Core, mod: mach.Mod(App), cm: mach.Mod(mach.Core), io: std.Io) void {
        app.run(core, mod, cm, io) catch |err| {
            app.failure = err;
        };
    }
    fn resetPad(app: *App) void {
        const bus = &app.session.machine.machine.bus;
        const kind: MotionPad.Kind = if (bus.tilt != null) .tilt else if (bus.gyro != null) .gyro else if (bus.solar != null) .solar else .none;
        app.motion_pad = MotionPad.init(if (app.viewer == null) kind else .none);
        if (app.motion_pad.visible) @import("linux_motion_face.zig").load() catch |err| {
            std.log.warn("Sensor panel unavailable ({s})", .{@errorName(err)});
            app.motion_pad = .{};
        };
    }

    fn setSunlight(app: *App, level: u8) void {
        const solar = if (app.session.machine.machine.bus.solar) |*s| s else return;
        if (solar.level == level) return;
        solar.level = level;
        if (app.capture.recording) |*rec| rec.pending_sunlight = level;
    }

    fn updateSunlight(app: *App) void {
        const change = app.motion_pad.sunlightChange() orelse return;
        app.setSunlight(change.level);
        if (change.commit) Prefs.saveNumber(app.session.rom_hash, "sunlight", change.level) catch |err|
            std.log.warn("Could not save the sunlight level ({s})", .{@errorName(err)});
    }

    fn run(app: *App, core: *mach.Core, mod: mach.Mod(App), cm: mach.Mod(mach.Core), io: std.Io) !void {
        try core.init(io);
        defer core.deinit() catch {};
        defer app.achievement_panel.close();
        defer app.speedrun_panel.finish(io);
        app.resetPad();
        defer {
            app.motion_pad.cancel();
            app.updateSunlight();
        }
        const window = try core.windows.new(.{ .title = app.title, .vsync_mode = if (app.settings.effective(.vsync) == 1) .triple else .none_max_throughput, .width = if (app.motion_pad.visible) 960 + MotionPad.width else 960, .height = 640, .on_render = mod.id.render });
        Players.start(io, app.capture.root, app.title);
        defer Players.stop();
        defer if (app.renderer) |r| r.deinit();
        if (app.recent_path) |path| Sessions.remember(app.arena, path) catch |err|
            std.log.warn("Could not remember recent game ({s})", .{@errorName(err)});
        var bindings = Keyboard.effective(app.session.rom_hash);
        var keys: GameplayInput = .{};
        var pad: @import("linux_gamepad.zig").Listener = .{};
        pad.start() catch |err| std.log.warn("Gamepad unavailable ({s})", .{@errorName(err)});
        defer pad.close();
        defer app.device.close();
        LinuxWeb.gamepad = &pad;
        defer LinuxWeb.gamepad = null;
        const session = app.session;
        var fast_key: ?Config.Key = null;
        var rewind_key: ?Config.Key = null;
        var shown_speed: ?Config.Speed = .normal;
        var layout = Layout.effective(session.rom_hash);
        var gestures: Gestures = .{ .mode = .wait_for_release };
        var controller_binding: u32 = 0;
        var controller_rewind = false;
        var focused = true;
        // The first tick also creates the window and Vulkan pipeline. Allow one
        // extra frame of catch-up so audio can prime without a sleep between
        // the second and third frames. Keep normal stall recovery after that.
        var starting = app.audio != null;
        var deadline = std.Io.Clock.awake.now(io).nanoseconds;
        while (true) {
            app.slot = 0;
            var cmd: ?Command = null;
            var step = false;
            var redraw_strip = false;
            var events = core.events(.poll);
            while (events.next()) |event| switch (event) {
                .close => return,
                .mouse_press => |e| if (e.button == .left) app.motion_pad.press(@floatCast(e.pos.x), @floatCast(e.pos.y), &app.device),
                .mouse_motion => |e| app.motion_pad.move(@floatCast(e.pos.x), @floatCast(e.pos.y)),
                .mouse_release => |e| if (e.button == .left) app.motion_pad.release(std.Io.Clock.awake.now(io).nanoseconds),
                .focus_gained => focused = true,
                .focus_lost => {
                    app.device.stop();
                    focused = false;
                    app.motion_pad.release(std.Io.Clock.awake.now(io).nanoseconds);
                    keys = .{};
                    fast_key = null;
                    rewind_key = null;
                    session.finishRewind();
                    controller_rewind = false;
                    gestures = .{ .mode = .wait_for_release };
                },
                .key_press, .key_release, .key_repeat => |key| {
                    const pressed = event == .key_press;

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
                    if (controller_rewind) continue;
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
                            .quit => return,
                            .showFps => {
                                app.config.show_fps = !app.config.show_fps;
                                continue;
                            },
                            .recordSession => {
                                cmd = .record;
                                continue;
                            },
                            .fastForward => {
                                fast_key = physical;
                                continue;
                            },
                            .rewind => {
                                if (cmd == null and session.canRewind()) {
                                    keys = .{};
                                    step = false;
                                    try app.capture.stop(io);
                                    rewind_key = physical;
                                    session.beginRewind(std.Io.Clock.awake.now(io).nanoseconds);
                                    redraw_strip = true;
                                }
                                continue;
                            },
                        };
                        if (!mods.control and !mods.alt and !mods.super) {
                            if (bindings.speedrunAction(physical)) |control| {
                                app.speedrunControl(io, control);
                                continue;
                            }
                        }
                        // Match the Mac player’s Command shortcuts before handling bare GBA keys.
                        if (mods.control and !mods.alt and !mods.super) shortcut: {
                            switch (physical) {
                                .l => {
                                    app.slot = 0;
                                    cmd = if (mods.shift) .library else .load_state;
                                    continue;
                                },
                                .one, .two, .three => {
                                    app.slot = if (physical == .one) 1 else if (physical == .two) 2 else 3;
                                    cmd = if (mods.shift) .save_state else .load_state;
                                    continue;
                                },
                                else => {},
                            }
                            if (mods.shift) break :shortcut;
                            switch (physical) {
                                .w => return,
                                .comma => cmd = .settings,
                                .o => cmd = .open_rom,
                                .n => cmd = .new_player,
                                .p => cmd = .toggle_pause,
                                .s => {
                                    app.slot = 0;
                                    cmd = .save_state;
                                },
                                .r => cmd = .restart_game,
                                .period => cmd = .stop_game,
                                .f => session.speed = session.speed.cycleFastForward(),
                                .j => if (session.allowAssist()) {
                                    session.speed = if (session.speed == .half) .normal else .half;
                                },
                                .right_bracket => step = app.paused and session.allowAssist(),
                                .i => cmd = .import_mgba,
                                .v => cmd = .movie,
                                .t => if (app.motion_pad.face.kind != .none) app.motion_pad.toggle() else break :shortcut,
                                .m => app.meters = !app.meters,
                                else => break :shortcut,
                            }
                            continue;
                        }
                    }
                    if (bindings.button(physical)) |button| {
                        if (pressed) keys.buttons.press(button) else keys.buttons.release(button);
                    } else if (bindings.turboButton(physical)) |button| {
                        if (pressed) keys.turbo_keys.press(button) else keys.turbo_keys.release(button);
                    } else if (bindings.optional_keys[2] == physical) {
                        keys.cheat_held = pressed;
                        if (pressed) keys.cheat_pending = true;
                    } else if (physical == .left_bracket) {
                        keys.gyro_left = pressed;
                    } else if (physical == .right_bracket) {
                        keys.gyro_right = pressed;
                    } else if (pressed) switch (physical) {
                        .f1 => cmd = .menu,
                        .f3 => cmd = .scan_card,
                        .f2 => session.speed = session.speed.cycleFastForward(),
                        .f4 => if (session.allowAssist()) {
                            session.speed = if (session.speed == .half) .normal else .half;
                        },
                        .f11 => cmd = .report,
                        .f12 => cmd = if (key.mods.shift) .processed else .screenshot,
                        .f5 => cmd = .save_state,
                        .f8 => cmd = .load_state,
                        .f6 => cmd = .states,
                        .f7 => cmd = .cheats,
                        .f9 => cmd = .library,
                        .f10 => step = app.paused and session.allowAssist(),
                        .space => cmd = .toggle_pause,
                        else => {},
                    };
                },
                else => {},
            };
            const current_binding = pad.binding.load(.acquire);
            if (current_binding != controller_binding) {
                controller_binding = current_binding;
                gestures = .{ .mode = .wait_for_release };
                if (controller_rewind) {
                    controller_rewind = false;
                    session.finishRewind();
                    redraw_strip = true;
                }
            }
            app.device.attach(io, current_binding);
            const physical = if (focused) pad.physical.load(.acquire) else 0;
            const state = layout.map(physical);
            const gesture = if (focused) gestures.sample(state, std.Io.Clock.awake.now(io).nanoseconds) else Gestures.Output{};
            if (rewind_key == null and cmd == null and !gesture.capture_input) {
                if (gesture.speedrun & Speedrun.Action.retry.mask() != 0) {
                    app.speedrunControl(io, .retry);
                } else {
                    for (std.enums.values(Speedrun.Action)) |control| {
                        if (gesture.speedrun & control.mask() != 0) app.speedrunControl(io, control);
                    }
                }
            }
            if (app.speedrun_panel.takeRetryRequest() and cmd == null) {
                rewind_key = null;
                controller_rewind = false;
                session.finishRewind();
                cmd = .speedrun_retry;
            }
            if (rewind_key == null and cmd == null) switch (gesture.action) {
                .none => {},
                .save => cmd = .save_state,
                .load => cmd = .load_state,
                .library => cmd = .library,
                .quick_menu => cmd = .menu,
                .begin => if (session.canRewind()) {
                    try app.capture.stop(io);
                    keys = .{};
                    controller_rewind = true;
                    session.beginRewind(null);
                    redraw_strip = true;
                },
                .older, .newer => if (controller_rewind) {
                    redraw_strip = session.moveRewind(if (gesture.action == .older) .older else .newer);
                },
                .finish => if (controller_rewind) {
                    controller_rewind = false;
                    session.finishRewind();
                },
            };
            if (Drop.ready() and cmd == null and !controller_rewind and rewind_key == null) cmd = .dropped_file;
            if (app.viewer != null and cmd != null and !allowedInReplay(cmd.?)) cmd = null;
            if (cmd != null) app.motion_pad.release(std.Io.Clock.awake.now(io).nanoseconds);
            if (app.motion_pad.pending_sunlight != null) {
                if (rewind_key != null or controller_rewind) {
                    rewind_key = null;
                    controller_rewind = false;
                    session.finishRewind();
                }
                app.updateSunlight();
            }
            if (cmd) |command| {
                app.device.stop();
                fast_key = null;
                keys = .{};
                app.playtime.sample(0, false);
                if (app.audio) |audio| {
                    audio.buffer.discardQueued();
                    if (!app.paused) audio.player.pause() catch {};
                }
                const done = app.perform(core, cm, window, command) catch |err| blk: {
                    Menu.showError(err) catch std.log.err("Player command failed ({s})", .{@errorName(err)});
                    break :blk false;
                };
                if (done) {
                    if (app.next == .stop and app.settings.effective(.power_off_fade) != 0 and app.renderer != null)
                        app.powerOff(core, cm, io) catch |err|
                            std.log.warn("Skipping LCD fade ({s})", .{@errorName(err)});
                    return;
                }
                shown_speed = null;
                bindings = Keyboard.effective(session.rom_hash);
                const updated_layout = Layout.effective(session.rom_hash);
                if (!std.meta.eql(layout, updated_layout)) gestures = .{ .mode = .wait_for_release };
                layout = updated_layout;
                const mode: mach.Core.VSyncMode = if (app.settings.effective(.vsync) == 1) .triple else .none_max_throughput;
                if (core.windows.get(window, .vsync_mode) != mode) core.windows.set(window, .vsync_mode, mode);
                if (!app.paused) if (app.audio) |audio| {
                    audio.player.play() catch {};
                };
                deadline = std.Io.Clock.awake.now(io).nanoseconds;
            }
            if (app.outputs.enabled and app.outputs.changed.load(.acquire)) {
                app.switchOutput() catch |err| std.log.warn("Audio output change failed ({s})", .{@errorName(err)});
            }
            app.motion_pad.sync(&app.device);
            const machine = if (app.viewer) |viewer| viewer.machine else session.machine;
            const rewinding = rewind_key != null or controller_rewind;
            const paused = app.paused or (!focused and app.pause_unfocused and !app.speedrun_panel.monitor.enabled.load(.acquire));
            if (paused and app.viewer == null) session.noteAssist(.emulator_pause);
            const speed = session.speed.effective(fast_key != null or gesture.fast, paused or rewinding);
            if (app.viewer == null) session.pollAchievements(io);
            app.achievement_panel.poll(session, std.Io.Clock.awake.now(io).nanoseconds);
            app.achievement_panel.serviceSettings(app);
            app.speedrun_panel.poll(io, std.Io.Clock.awake.now(io).nanoseconds);
            if (app.preview_running) {
                if (!app.paused or app.audio == null) {
                    app.preview_running = false;
                } else if (!app.audio.?.buffer.notification.active.load(.acquire)) {
                    app.audio.?.player.pause() catch {};
                    app.preview_running = false;
                }
            }
            if (!rewinding and speed != shown_speed) {
                try core.fmtTitle(window, "{s} · {s}", .{ app.title, speed.label() });
                shown_speed = speed;
            }
            if (app.audio) |audio| {
                const rate = if (rewinding or paused) 0 else speed.audioRate();
                audio.buffer.setSourceRate(rate);
                audio.capture.peaks = if (app.meters) @splat(0) else null;
                machine.setAudioCapture(if (rate == 0) null else &audio.capture);
            }
            if (app.video_thread.worker) |worker| worker.bind();
            defer if (app.video_thread.worker) |worker| worker.unbind();
            if (app.affine) |samples| samples.rows = .initEmpty();
            if (rewinding) {
                if (session.advanceRewind(std.Io.Clock.awake.now(io).nanoseconds) or redraw_strip) {
                    try machine.snapshotFrame(&app.frame);
                    _ = session.history.drawStrip(&app.frame);
                    try core.fmtTitle(window, "{s} · Rewind {d}/{d}", .{ app.title, session.history.cursor.? + 1, session.history.count + 1 });
                    shown_speed = null;
                }
            } else {
                const enabled = focused and !gesture.capture_input and cmd == null;
                const stick: gba.Tilt.Axes = if (enabled) @bitCast(pad.motion.load(.acquire)) else .{};
                const controller: GameplayInput.Pad = if (gesture.capture_input or cmd != null) .{} else .{ .buttons = state.buttons, .turbo = state.turbo, .cheat_button = state.cheat_button };
                const manual = if (app.motion_pad.face.kind != .none) app.motion_pad.sample(std.Io.Clock.awake.now(io).nanoseconds) else app.motion_pad.rest;
                if (paused and !app.motion_pad.face.motion) app.motion_pad.face.axes = manual;
                if (!paused or step) {
                    if (app.viewer == null) {
                        if (step and paused) session.noteAssist(.frame_advance);
                        if (speed != .normal) session.noteAssist(.speed);
                    }
                    if (session.clock_path != null and app.capture.recording == null) session.syncWallClock(io);
                    const predict = !paused and speed == .normal and session.run_ahead != null;
                    if (predict and app.viewer == null) session.noteAssist(.run_ahead);
                    const sensors = enabled and app.viewer == null;
                    const tilt_sample = if (sensors and machine.machine.bus.tilt != null) app.device.tilt() else null;
                    const gyro_sample = if (sensors and machine.machine.bus.gyro != null) app.device.gyro() else null;
                    for (0..speed.framesPerTick()) |index| {
                        const starts = if (machine.machine.bus.rumble) |r| r.starts else 0;
                        machine.machine.affine_output = if (!predict and index + 1 == speed.framesPerTick()) app.affine else null;
                        defer machine.machine.affine_output = null;
                        const live = if (!paused and speed.audioRate() != 0) app.audio else null;
                        var storage: [4096]u8 = undefined;
                        var pcm: std.Io.Writer = .fixed(&storage);
                        var offline: gba.AudioCapture = .{ .writer = &pcm, .muted_channels = app.mix.muted_channels };
                        const offline_movie = live == null and app.capture.movie != null;
                        if (offline_movie) machine.setAudioCapture(&offline);
                        defer if (offline_movie) machine.setAudioCapture(null);
                        if (app.viewer) |*viewer| {
                            if (!try viewer.next()) {
                                if (viewer.hasEndpointDigest()) {
                                    std.log.info("Replay verified after {d} frames", .{viewer.frame});
                                } else {
                                    std.log.info("BK2 playback finished after {d} frames; source synchronization unverified", .{viewer.frame});
                                }
                                return;
                            }
                        } else {
                            if (machine.machine.bus.tilt) |*tilt| {
                                const axes = tilt_sample orelse if (stick.x != 0 or stick.y != 0) stick else manual;
                                app.motion_pad.face.axes = axes;
                                if (tilt.input != axes) {
                                    tilt.input = axes;
                                    if (app.capture.recording) |*rec| rec.pending_tilt = axes;
                                }
                            }
                            if (machine.machine.bus.gyro) |*gyro| {
                                const rate = if (keys.gyro_left or keys.gyro_right) @as(i8, @intFromBool(keys.gyro_right)) * 28 - @as(i8, @intFromBool(keys.gyro_left)) * 28 else gyro_sample orelse if (stick.x != 0 or app.motion_pad.face.kind != .gyro) stick.x else manual.x;
                                if (app.motion_pad.face.kind == .gyro) app.motion_pad.face.axes = .{ .x = rate };
                                if (gyro.rate != rate) {
                                    gyro.rate = rate;
                                    if (app.capture.recording) |*rec| rec.pending_gyro = rate;
                                }
                            }
                            if (keys.turboActive(controller)) session.noteAssist(.turbo);
                            const buttons = keys.sample(controller);
                            const cheat = keys.sampleCheatButton(controller);
                            session.runFrame(buttons, cheat) catch |err| {
                                try app.recover(io, err);
                                if (app.faulted) return;
                                break;
                            };
                            app.speedrun_panel.observe(io, machine, session.observation_epoch);
                            if (app.capture.recording) |*rec| rec.frame(io, buttons, cheat, session.cheats.active, machine.machine.bus.serial.selection()) catch |err| {
                                std.log.err("Input recording failed ({s})", .{@errorName(err)});
                                app.capture.close(io);
                                app.capture.indicator.set(.failed);
                            };
                        }
                        if (focused and !paused and app.device.motor != null) {
                            if (machine.machine.bus.rumble) |r| {
                                if (r.active() or r.starts != starts) app.device.pulse(std.Io.Clock.awake.now(io).nanoseconds, false) catch {
                                    app.device.disableMotor();
                                };
                            }
                        }
                        if (app.capture.movie) |movie| {
                            try machine.snapshotFrame(&app.frame);
                            movie.submit(&app.frame, if (live) |audio| audio.pcm.written() else pcm.buffered()) catch {
                                app.capture.finishMovie() catch |err| std.log.err("Video recording failed ({s})", .{@errorName(err)});
                            };
                        }
                        if (live) |audio| audio.publish();
                    }
                }
                if (!paused and speed == .normal and session.run_ahead != null) {
                    machine.machine.affine_output = app.affine;
                    defer machine.machine.affine_output = null;
                    session.preview(keys, controller, &app.frame) catch {
                        if (app.affine) |samples| samples.rows = .initEmpty();
                        try machine.snapshotFrame(&app.frame);
                    };
                } else try machine.snapshotFrame(&app.frame);
            }
            app.fps.tick(std.Io.Clock.awake.now(io).nanoseconds, !paused and !rewinding);
            Players.poll();
            try core.tick(cm, io);
            app.playtime.sample(std.Io.Clock.awake.now(io).nanoseconds, focused and !app.paused and !rewinding);
            deadline += if (speed == .half) 2 * gba.frame_period_ns else gba.frame_period_ns;
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            if (deadline > now) try io.sleep(.fromNanoseconds(deadline - now), .awake) else if (now - deadline > gba.frame_period_ns) {
                deadline = if (starting) now - gba.frame_period_ns else now;
            }
            starting = false;
        }
    }
    fn powerOff(app: *App, core: *mach.Core, cm: mach.Mod(mach.Core), io: std.Io) !void {
        const Shutdown = @import("lcd_shutdown.zig");
        var lcd: Shutdown = undefined;
        lcd.start(&app.frame, std.Io.Clock.awake.now(io).nanoseconds);
        while (true) {
            var events = core.events(.poll);
            while (events.next()) |event| if (event == .close) return;
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            if (now - lcd.start_ns >= Shutdown.duration_ns) return;
            lcd.draw(&app.frame, now);
            try core.tick(cm, io);
            const remaining = now + gba.frame_period_ns - std.Io.Clock.awake.now(io).nanoseconds;
            if (remaining > 0) try io.sleep(.fromNanoseconds(remaining), .awake);
        }
    }

    fn indexGame(app: *App, io: std.Io) void {
        const session = app.session;
        const files: @import("../library/game_files.zig").Location = .{ .root = app.capture.root, .image = session.rom_hash };
        files.rememberGame(io, app.capture.manifest.source, session.states.identity, if (session.save) |file| file.path else null, app.sources[0].name()) catch |err|
            std.log.warn("Could not index game files ({s})", .{@errorName(err)});
    }

    fn checkpoint(app: *App, io: std.Io, update_last: bool) !void {
        const session = app.session;
        const root = app.capture.root;
        const hash = app.capture.manifest.source;
        try session.flush(io);
        try app.capture.stop(io);
        const last = app.sources.len - 1;
        var options = app.options;
        options.save.kind = session.machine.saveMemory().kind;
        var scratch = std.heap.ArenaAllocator.init(session.gpa);
        defer scratch.deinit();
        const recipe = try Last.Cartridge.capture(scratch.allocator(), io, app.sources[0..last], app.sources[last], options);
        try Last.writeGame(session.gpa, io, root, hash, .{
            .cartridge = recipe,
            .stopped = app.next == .stop,
            .paused = app.paused,
            .speed = session.speed,
            .battery_digest = Last.batteryDigest(session.machine, if (session.save) |save| save.exists else false),
        }, session.states, session.machine, update_last);
        if (Prefs.user.trackPlaytime()) {
            try app.playtime.flush(io, root, hash[0..40]);
            var key: [47]u8 = undefined;
            var timestamp: [24]u8 = undefined;
            try Prefs.user.save(&.{.{
                .rom = null,
                .key = try std.fmt.bufPrint(&key, "played.{s}", .{hash}),
                .value = try std.fmt.bufPrint(&timestamp, "{d}", .{std.Io.Clock.real.now(io).toSeconds()}),
            }});
        }
    }

    fn applyPatch(app: *App, io: std.Io, path: []const u8) !void {
        const session = app.session;
        const root = app.capture.root;
        var pool = std.heap.ArenaAllocator.init(session.gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const game = try Library.patched(a, io, app.rom, app.sources, app.capture.manifest.source, path);
        var start = try gameStartup(a, root, game, app.launch_options);
        start.rewind_seconds = app.config.rewind_seconds;
        const next = try Session.create(session.gpa, a, io, start);
        errdefer next.deinit(io);
        const settings = Settings.load(start.digest);
        const title = try game.title(a);
        var capture = try Capture.init(a, root, game, next, settings);
        if (app.sources.len == 1) capture.manifest.base = try a.dupe(u8, app.capture.manifest.source);
        try next.setRunAhead(settings.effective(.run_ahead) == 1);
        try session.flush(io);
        const files = try loadGameFiles(a, io, root, game, start.options, next, session);
        try app.capture.finishMovie();
        try app.checkpoint(io, false);

        // Transfer a reused battery lock only after the replacement is ready.
        if (files.reused) |save| {
            session.save = null;
            next.save = save;
        }
        if (!std.mem.eql(u8, &session.rom_hash, &next.rom_hash)) app.speedrun_panel.finishGame(io) else app.speedrun_panel.rebaseline(io);
        session.switchAchievements(io, next);
        session.deinit(io);
        app.cartridge_pool.deinit();
        app.cartridge_pool.* = pool;
        session.* = next.*;
        session.bindRunMonitor(&app.speedrun_panel.monitor, game.resume_game or game.checkpoint != null);
        app.capture = capture;
        app.capture.session = session;
        app.sources = game.sources;
        app.rom = game.rom;
        app.options = start.options;
        app.title = title;
        Players.publish(title);
        app.paused = false;
        app.resetPad();
        app.playtime = .{};
        app.notice = .{};
        app.indexGame(io);
        app.applySettings(settings) catch |err| std.log.warn("Could not update player settings ({s})", .{@errorName(err)});
    }

    fn context(app: *App) @import("diagnostic.zig").Context {
        return .{ .revision = @import("build_info").revision, .display = Replay.Display.from(app.settings), .audio = app.mix, .speed = app.session.speed, .paused = app.paused };
    }

    fn speedrunControl(app: *App, io: std.Io, control: Speedrun.Action) void {
        if (app.viewer != null) return;
        if (control == .retry) {
            app.speedrun_panel.requestRetry();
            return;
        }
        if (control.timerAction()) |action| {
            app.speedrun_panel.action(io, action);
        } else {
            app.speedrun_panel.open({}, io, app.capture.root, app.session.rom_identity, app.title) catch |err| {
                Menu.showError(err) catch std.log.err("Speedrun command failed ({s})", .{@errorName(err)});
            };
        }
    }

    fn switchOutput(app: *App) !void {
        const machine = if (app.viewer) |viewer| viewer.machine else app.session.machine;
        machine.setAudioCapture(null);
        const previous = app.audio;
        app.audio = try app.outputs.sync(app.mix);
        if (app.paused and app.audio != previous) {
            if (app.audio) |audio| try audio.player.pause();
        }
    }

    fn editSettings(app: *App) !void {
        const session = app.session;
        if (!try Menu.editGame(session.rom_hash, app.title, &app.launch, null, app.outputs, .{ .frame = &app.frame, .affine = app.affine })) return;
        try app.applySettings(Settings.load(session.rom_hash));
    }

    fn applySettings(app: *App, next: Settings) !void {
        const session = app.session;
        const mmpx = next.effective(.filtering) == @intFromEnum(@import("../media/processed_screenshot.zig").Filter.mmpx);
        const affine = next.effective(.affine_2x) != 0 and !mmpx;
        try session.setRunAhead(next.effective(.run_ahead) == 1);
        if (app.renderer) |renderer| renderer.deinit();
        app.renderer = null;
        if (mmpx or affine) {
            if (app.enhanced == null) app.enhanced = try session.gpa.create(Renderer.Enlarged);
        } else if (app.enhanced) |buffer| {
            session.gpa.destroy(buffer);
            app.enhanced = null;
        }
        if (affine) {
            if (app.affine == null) app.affine = try session.gpa.create(gba.video.AffineFrame);
        } else if (app.affine) |buffer| {
            session.gpa.destroy(buffer);
            app.affine = null;
        }
        app.video_thread.configure(Prefs.user.io, session.gpa, next, app.launch);
        app.settings = next;
        app.capture.manifest.display = Replay.Display.from(next);
        app.mix = next.playback(app.launch);
        try app.switchOutput();
        if (app.audio) |audio| {
            audio.buffer.volume.store(app.mix.volume, .monotonic);
            audio.buffer.filter.store(app.mix.filter, .monotonic);
            audio.buffer.setLatency(app.mix.latency);
            audio.buffer.muted.store(app.mix.muted, .monotonic);
            audio.capture.muted_channels = app.mix.muted_channels;
        }
    }

    fn perform(app: *App, core: *mach.Core, cm: mach.Mod(mach.Core), window: mach.ObjectID, command: Command) !bool {
        const io = core.io;
        const a = std.heap.page_allocator;
        const muted = if (app.audio) |audio| audio.buffer.muted.load(.monotonic) else true;
        var choice = command;
        if (choice == .menu) {
            const replay = app.viewer != null;
            if (!replay) app.session.states.refresh(io);
            const captures = try std.fmt.allocPrint(a,
                \\<button value=movie>{s}</button>
                \\<button value=screenshot>Save Screenshot…</button>
                \\<button value=processed>Save Processed Screenshot…</button>
                \\{s}
            , .{
                if (app.capture.movie == null) @as([]const u8, "Start Video Recording…") else "Stop Video Recording",
                if (replay) @as([]const u8, "") else "<button value=report>Save Diagnostic Report…</button>",
            });
            defer a.free(captures);
            const menu_buttons = if (replay) try std.fmt.allocPrint(a,
                \\{s}<button value=new_player>New Player Window</button>
                \\<button value=players>Player Windows…</button>
            , .{captures}) else try std.fmt.allocPrint(a, @embedFile("windows/linux_menu.html"), .{
                @as([]const u8, switch (app.motion_pad.face.kind) {
                    .none => "",
                    .solar => if (app.motion_pad.visible) "<button value=motion_pad>Hide Sunlight (Ctrl+T)</button>" else "<button value=motion_pad>Show Sunlight (Ctrl+T)</button>",
                    .tilt => if (app.motion_pad.visible) "<button value=motion_pad>Hide Tilt Pad (Ctrl+T)</button>" else "<button value=motion_pad>Show Tilt Pad (Ctrl+T)</button>",
                    .gyro => if (app.motion_pad.visible) "<button value=motion_pad>Hide Gyroscope (Ctrl+T)</button>" else "<button value=motion_pad>Show Gyroscope (Ctrl+T)</button>",
                }),
                if (app.device.motor == null) @as([]const u8, "disabled") else "",
                if (app.capture.recording == null) @as([]const u8, "Start") else "Stop",
                captures,
                if (app.pause_unfocused) @as([]const u8, "Disable") else "Enable",
            });
            defer a.free(menu_buttons);
            const html = try @import("windows/quick_menu.zig").render(a, .{
                .paused = app.paused,
                .can_load = !replay and app.session.states.occupied[0],
                .muted = if (app.audio != null) muted else null,
                .extra = menu_buttons,
                .hint = "↑ ↓ Select　 Enter Confirm　 Esc Back",
                .replay = replay,
            });
            defer a.free(html);
            const reply = try @import("windows/web_dialog.zig").run(a, if (replay) "Replay" else "Quick Menu", .{ .width = 330, .height = if (replay) 430 else 660 }, html.ptr, "choose:") orelse return false;
            defer a.free(reply);
            choice = std.meta.stringToEnum(Command, reply) orelse return false;
        }
        if (app.viewer != null and !allowedInReplay(choice)) return false;
        const output: ?Capture.Output = switch (choice) {
            .movie => if (app.capture.movie == null) .movie else null,
            .screenshot => .screenshot,
            .processed => .processed,
            .report => .report,
            else => null,
        };
        const selected = if (command == .menu and output != null) try output.?.choose(a) orelse return false else null;
        defer if (selected) |path| a.free(path);
        switch (choice) {
            .cancel, .menu => {},
            .close_replay => return app.viewer != null,
            .open_replay => try gtk.openReplay(io, a, null),
            .apply_patch => {
                const path = try gtk.choose(a, null, "Apply ROM Patch", .patch) orelse return false;
                defer a.free(path);
                try app.applyPatch(io, path);
            },
            .open_rom, .sessions, .dropped_file => {
                const request: Sessions.Request = switch (choice) {
                    .open_rom => try Sessions.openRom(app.arena, null) orelse return false,
                    .sessions => try Sessions.choose(app.arena, io, app.capture.root) orelse return false,
                    .dropped_file => blk: {
                        const path = Drop.take() orelse return false;
                        if (try gtk.launchDrop(io, a, path, app.viewer != null)) return false;
                        break :blk .{ .rom = try app.arena.dupe(u8, path) };
                    },
                    else => unreachable,
                };
                // Check ROMs, archives and patches before releasing the running game.
                var temp = std.heap.ArenaAllocator.init(a);
                defer temp.deinit();
                const arena = temp.allocator();
                const game = try Library.openRequest(arena, io, app.capture.root, request);
                var start = try gameStartup(arena, app.capture.root, game, .{});
                start.rewind_seconds = 0;
                const candidate = try Session.create(a, arena, io, start);
                defer candidate.deinit(io);
                _ = try loadGameFiles(arena, io, app.capture.root, game, start.options, candidate, app.session);
                app.next = .{ .open = request };
                return true;
            },
            .settings => try app.editSettings(),
            .motion_pad => app.motion_pad.toggle(),
            .players => try Players.choose(io),
            .new_player => try gtk.newPlayer(io, a),
            .test_rumble => try app.device.pulse(std.Io.Clock.awake.now(io).nanoseconds, true),
            .import_mgba => {
                if (!app.session.allowAssist()) return false;
                const mgba = @import("../state/mgba_state.zig");
                const path = try gtk.choose(a, null, "Import mGBA State", .mgba) orelse return false;
                defer a.free(path);
                const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(mgba.max_file_size));
                defer a.free(data);
                // Validate the whole state before touching the running game or its recording.
                const next = try mgba.decode(a, app.session.machine, data);
                defer a.destroy(next);
                try app.capture.stop(io);
                app.session.machine.* = next.*;
                app.session.noteAssist(.state_load);
                if (app.session.achievements) |client| client.reset();
                app.session.clearHistory();
                app.notice.show(.{ .kind = .loaded });
            },
            .pause_unfocused => {
                try Prefs.saveNumber(null, "pause_unfocused", @intFromBool(!app.pause_unfocused));
                app.pause_unfocused = !app.pause_unfocused;
            },
            .link, .netplay => return @import("linux_link.zig").run(app, core, cm, window, choice == .netplay),
            .movie => try app.capture.toggleMovie(io, selected),
            .record => if (app.capture.recording != null) try app.capture.stop(io) else try app.capture.start(io, app.context()),
            .report => {
                try app.capture.report(io, selected, app.context());
                app.notice.show(.{ .kind = .diagnostic });
            },
            .screenshot, .processed => {
                const Image = @import("../media/processed_screenshot.zig");
                const filter: Image.Filter = @enumFromInt(app.settings.effective(.filtering));
                const view = app.viewport;
                const options: ?Image.Options = if (choice == .processed) .{
                    .width = view.width,
                    .height = view.height,
                    .filter = filter.atViewport(view.width, view.height),
                    .profile = app.settings.effective(.profile),
                    .pixel_grid = app.settings.effective(.pixel_grid),
                    .sharpness = app.settings.effective(.sharpness),
                } else null;
                const samples = if (app.session.run_ahead == null and view.width >= 480 and view.height >= 320) app.affine else null;
                try app.capture.screenshot(io, selected, if (app.viewer) |viewer| viewer.machine else app.session.machine, options, samples);
            },
            .toggle_pause => {
                app.paused = !app.paused;
                if (app.paused) app.session.noteAssist(.emulator_pause);
            },
            .scan_card => {
                if (app.viewer != null or app.session.machine.machine.bus.e_reader == null) return false;
                if (app.capture.recording != null) return error.ScanDuringRecording;
                const raw = try @import("card.zig").choose(io) orelse return false;
                defer a.free(raw);
                try app.session.machine.scanCard(raw);
                app.session.clearHistory();
            },
            .save_state => {
                if (app.slot != 0) {
                    app.session.states.refresh(io);
                    if (app.session.states.occupied[app.slot] and !try Menu.confirmReplace(app.slot)) return false;
                }
                try app.session.applyStateChoice(a, io, &.{}, .{ .action = .save_slot, .row = app.slot, .name = "", .replace = app.slot == 0 or app.session.states.occupied[app.slot] });
                app.notice.show(.{ .kind = .saved, .slot = app.slot });
            },
            .load_state => {
                if (!app.session.allowAssist()) return false;
                try app.capture.stop(io);
                try app.session.applyStateChoice(a, io, &.{}, .{ .action = .load_slot, .row = app.slot, .name = "" });
                app.notice.show(.{ .kind = .loaded, .slot = app.slot });
                app.session.clearHistory();
            },
            .toggle_mute => if (app.audio) |audio| {
                if (app.viewer != null) {
                    app.launch.muted = !muted;
                } else {
                    try app.settings.storeEffective(.muted, app.session.rom_hash, @intFromBool(!muted));
                    app.launch.muted = null;
                }
                app.mix.muted = !muted;
                audio.buffer.muted.store(!muted, .monotonic);
            } else return error.AudioDisabledAtLaunch,
            .states => try app.manageStates(io, false),
            .accessories => {
                const bus = &app.session.machine.machine.bus;
                const current = bus.serial.selection();
                const draft = try @import("linux_accessories.zig").edit(bus.rom, current, if (bus.solar) |solar| solar.level else null, if (bus.tilt != null) app.motion_pad.rest else null, bus.gyro != null, &app.device) orelse return false;
                if (bus.solar) |*solar| {
                    if (solar.level != draft.level) {
                        try Prefs.saveNumber(app.session.rom_hash, "sunlight", draft.level);
                        app.setSunlight(draft.level);
                    }
                }
                app.motion_pad.cancel();
                app.motion_pad.rest = draft.tilt;
                if (!std.meta.eql(current, draft.chip)) bus.serial.selectGate(draft.chip);
            },
            .achievements => {
                const dialog = @import("windows/achievements.zig");
                if (app.session.needsLogin()) {
                    const credentials = try dialog.prompt() orelse return false;
                    defer credentials.deinit();
                    try dialog.signIn(app.session, io, credentials);
                }
                try app.achievement_panel.open({});
            },
            .speedrun_timer => app.speedrunControl(io, .show),
            .cheats => {
                try app.session.loadCheats(io, null);
                var edited = try @import("windows/cheat_window.zig").edit(a, app.title, app.session.cheats.entries, app.session.cheatGameId()) orelse return false;
                errdefer edited.deinit();
                if (app.capture.recording) |*rec| rec.cheats_changed = true;
                try app.session.replaceCheats(io, &edited);
                app.session.clearHistory();
            },
            .library, .stop_game => {
                app.next = if (choice == .library) .library else .stop;
                return true;
            },
            .restart_game, .speedrun_retry => {
                try app.capture.stop(io);
                const rtc = app.session.machine.machine.bus.rtc;
                const battery = try a.create(gba.SaveMemory);
                defer a.destroy(battery);
                battery.* = app.session.machine.saveMemory().*;
                try app.session.machine.init(app.session.machine.machine.bus.rom, app.session.boot);
                app.session.machine.saveMemory().* = battery.*;
                if (rtc) |previous| {
                    if (app.session.machine.machine.bus.rtc) |*clock| clock.battery = previous.battery;
                }
                if (app.audio) |audio| app.session.machine.setAudioCapture(&audio.capture);
                app.session.configureBoot(Prefs.user.hardcore(), false);
                if (app.session.hardcore_boot or choice == .speedrun_retry) app.session.speed = .normal;
                app.session.restartAchievements();
                app.session.clearHistory();
                app.paused = false;
                app.session.bindRunMonitor(&app.speedrun_panel.monitor, false);
                if (choice == .speedrun_retry) app.speedrun_panel.didRetry(io);
            },
        }
        return false;
    }

    fn recover(app: *App, io: std.Io, failure: anyerror) !void {
        const session = app.session;
        const machine = session.machine;
        var diagnostic = app.context();
        diagnostic.fault = .{ .reason = @errorName(failure), .pc = machine.instructionAddress(), .cycles = machine.machine.elapsed_cycles, .input = session.history.sample(session.history.elapsed - 1).* };
        if (app.audio) |audio| {
            audio.buffer.discardQueued();
            audio.pcm.clearRetainingCapacity();
            audio.capture.bytes = 0;
            audio.buffer.setSourceRate(0);
        }
        if (app.capture.recording) |*rec| {
            rec.diagnostic.?.context.fault = diagnostic.fault;
            app.capture.stop(io) catch |err| std.log.warn("Could not finish recording ({s})", .{@errorName(err)});
        }
        app.faulted = true;
        while (true) switch (try Menu.recovery(failure, diagnostic.fault.?.pc)) {
            .quit => return,
            .report => app.capture.report(io, null, diagnostic) catch |err| try Menu.showError(err),
            .states => {
                app.manageStates(io, true) catch |err| {
                    try Menu.showError(err);
                    continue;
                };
                if (session.history.elapsed == 0) {
                    app.faulted = false;
                    app.paused = false;
                    return;
                }
            },
        };
    }

    fn manageStates(app: *App, io: std.Io, recovering: bool) !void {
        const Named = @import("../state/named_states.zig");
        while (true) {
            var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer pool.deinit();
            const a = pool.allocator();
            const entries = try Named.list(a, io, app.session.states);
            const choice = try @import("windows/state_manager.zig").choose(a, io, app.session.states, app.title, entries, recovering) orelse return;
            if (recovering and choice.action != .load and choice.action != .load_slot) return error.InvalidStateSelection;
            try app.session.validateChoice(entries, choice);
            if (choice.action == .load or choice.action == .load_slot) try app.capture.stop(io);
            try app.session.applyStateChoice(a, io, entries, choice);
            switch (choice.action) {
                .load, .load_slot => {
                    app.session.clearHistory();
                    app.notice.show(.{ .kind = .loaded, .slot = if (choice.action == .load_slot) choice.row else null });
                    return;
                },
                .create, .save_slot => app.notice.show(.{ .kind = .saved, .slot = if (choice.action == .save_slot) choice.row else null }),
                .delete, .delete_slot => app.notice.show(.{ .kind = .deleted, .slot = if (choice.action == .delete_slot) choice.row else null }),
                .rename => {},
            }
        }
    }
    pub fn render(app: *App, core: *mach.Core) void {
        const window = core.windows.getValue(core.window);
        if (app.renderer == null) {
            app.renderer = Renderer.init(window.device, window.framebuffer_format, app.settings, app.enhanced);
            const renderer = &app.renderer.?;
            if (app.link_frames.len == 0)
                renderer.background.update(window, renderer.bind_layout, core.io, &app.settings.backgroundImage());
        }
        if (app.link_frames.len != 0) return app.renderer.?.drawLinked(window, app.link_frames);
        const now = std.Io.Clock.awake.now(core.io).nanoseconds;
        if (window.width == 0 or window.height == 0) return;
        if (app.motion_pad.face.kind == .solar) {
            if (app.session.machine.machine.bus.solar) |solar| app.motion_pad.face.sunlight = solar.level;
        }
        const game_width = app.motion_pad.layout(window.width, window.height);
        const pixels = @as(u64, game_width) * window.framebuffer_width / window.width;
        app.viewport = @import("viewport.zig").fit(@intCast(pixels), window.framebuffer_height, app.settings.effective(.scaling) != 0);
        if (app.next == .stop) return app.renderer.?.draw(window, app.viewport, &app.frame, null, .{
            .meters = null,
            .fps = null,
            .capture = .{},
            .notice = null,
        });
        app.renderer.?.draw(window, app.viewport, &app.frame, app.affine, .{
            .pad = if (app.motion_pad.visible) &app.motion_pad else null,
            .meters = if (app.audio) |audio| if (audio.capture.peaks) |peaks| .{ .peaks = peaks, .muted = audio.capture.muted_channels } else null else null,
            .fps = if (app.config.show_fps) app.fps else null,
            .capture = .{ .input = app.capture.indicator.visible(now), .video = app.capture.video_indicator.visible(now) },
            .notice = app.notice.visible(now),
            .achievement = if (app.session.achievements) |client| client.overlay(now) else null,
        });
    }
};
