const std = @import("std");
const mach = @import("mach");
const gpu = mach.gpu;
const cartridge = @import("../cartridge/cartridge.zig");
const video = @import("libzaza").video;
const Shutdown = @import("lcd_shutdown.zig");
const LibraryMode = @import("../library/folder_picker.zig").Mode;
const Outputs = @import("macos_audio_outputs.zig");
const Playback = @import("desktop_audio.zig");
const VideoThread = @import("video_thread.zig");
const Machine = @import("libzaza").Emulator;
const Source = @import("../library/library_archive.zig").Source;
const GameFiles = @import("../library/game_files.zig");
const DialogHost = @import("windows/web_dialog.zig").Host;
const GameDetails = @import("../library/game_details.zig");
const LibraryPreferences = @import("../library/library_preferences.zig");
const fingerprint = @import("../library/library.zig").fingerprint;
const Config = @import("desktop_config.zig");
const Controller = @import("windows/controller_settings.zig");
const Gamepad = @import("gamepad.zig");
const ControllerGestures = @import("controller_gestures.zig");
const Speedrun = @import("speedrun_controls.zig");
const objc = @import("objc");
const GameplayInput = @import("gameplay_input.zig");
const Keyboard = @import("windows/keyboard_window.zig");
const GameSession = @import("game_session.zig");
const AudioSettings = @import("audio_settings.zig");
const Diagnostic = @import("diagnostic.zig");
const Replay = @import("shared_replay.zig");
const ReplaySource = @import("replay_source.zig");
const Backup = @import("portable_backup.zig");
const Prefs = @import("preferences.zig");
const Settings = @import("scoped_settings.zig");
const Players = @import("player_windows.zig");
const Menu = @import("macos_menu.zig");
const SaveFile = @import("../state/save_file.zig");
const SaveSession = SaveFile.Session;
const Fps = @import("fps.zig");
const History = @import("../state/rewind.zig");
const Movie = @import("desktop_movie.zig");
const LastSession = @import("last_session.zig");
const Recording = @import("desktop_recording.zig");
const ProcessedImage = @import("../media/processed_screenshot.zig");
const MmpxPass = @import("mmpx_pass.zig");
const Sharpness = @import("../media/sharpness.zig");
const screenshot = @import("../media/screenshot.zig");

const frame_period_ns = @import("libzaza").frame_period_ns;
const window_scale = 3;
const window_width = video.width * window_scale;
const window_height = video.height * window_scale;
const black: video.Rgb = .{ .red = 0, .green = 0, .blue = 0 };

const Modules = mach.Modules(.{ mach.Core, App });
const Storage = struct { root: []const u8, cheats: []const u8, states: []const u8, saves: []const u8, recordings: []const u8 };

pub fn play(init: std.process.Init, options: cartridge.Options, path: ?[]const u8, launch: Settings.Launch, new_window: bool) !void {
    const arena = init.arena.allocator();
    const home = init.environ_map.get("HOME") orelse return error.MissingHomeDirectory;
    const data_root = try std.fs.path.join(arena, &.{ home, "Library/Application Support/Zaza" });
    const profile_dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, data_root, .{});
    defer profile_dir.close(init.io);
    const profile_lock = try profile_dir.createFile(init.io, "profile.lock", .{ .truncate = false, .lock = .shared });
    defer profile_lock.close(init.io);
    Prefs.user = .{ .io = init.io, .allocator = init.gpa, .path = try Prefs.userPath(init) };
    @import("../library/catalog.zig").local_path = try init.arena.allocator().dupeZ(u8, try std.fs.path.join(init.arena.allocator(), &.{ std.fs.path.dirname(Prefs.user.path).?, "catalog.zcat" }));
    try Prefs.user.reload();
    defer init.gpa.free(Prefs.user.text);
    try @import("../cli/logging.zig").loadLayered(init.io, arena, Prefs.user.text);
    const config = Config.load(init.io, arena, Prefs.user.text) catch |err| {
        std.log.err("loading zaza.ini: {s}", .{@errorName(err)});
        return err;
    };
    const watching = if (Outputs.watch()) true else |err| blk: {
        std.log.warn("audio device notifications unavailable: {s}", .{@errorName(err)});
        break :blk false;
    };
    defer if (watching) Outputs.unwatch();

    var modules: Modules = undefined;
    try modules.init(init.gpa, init.io);
    defer modules.deinit(init.gpa);
    const app = &modules.mods.app;
    const storage: Storage = .{
        .root = data_root,
        .cheats = try std.fs.path.join(arena, &.{ data_root, "Cheats" }),
        .recordings = try std.fs.path.join(arena, &.{ data_root, "Recordings" }),
        .states = try std.fs.path.join(arena, &.{ data_root, "States" }),
        .saves = try std.fs.path.join(arena, &.{ data_root, "Saves" }),
    };
    app.* = .{ .profile_lock = profile_lock, .new_window = new_window, .launch = launch, .finder_allocator = init.gpa, .storage = storage, .options = options, .audio = null, .config = config, .bindings = .{} };
    defer app.video_thread.deinit();
    defer app.closeAudio();
    if (path) |initial| if (ReplaySource.isReplayPath(initial)) {
        if (options.save.path != null) return error.ReplayRequiresIsolatedSave;
        app.replay_path = initial;
    } else {
        if (Game.load(init.gpa, init.io, .{ .path = initial }, null, options, null, storage, config.rewind_seconds, null, &Prefs.user)) |loaded| {
            app.game = loaded.game;
            loaded.game.session.bindRunMonitor(&app.speedrun_panel.monitor, false);
            app.initial_rom = initial;
        } else |err| {
            app.open_failure = .{ .path = initial, .reason = err };
        }
        app.options.save = .{};
    };
    defer if (app.game) |*game| game.deinit(init.io);
    try Menu.installFinderHandler(app, App.openFromFinder);
    defer if (app.pending_finder_rom) |pending| init.gpa.free(pending);
    modules.get(.app).run(.main);
    if (app.startup_error) |err| return err;
}

// Each cartridge owns the storage borrowed by its emulator, including an optional custom BIOS.
const Game = struct {
    arena: std.heap.ArenaAllocator,
    session: *GameSession,
    title: [:0]const u8,
    rom_name: []const u8,
    cartridge_source: LastSession.Cartridge,
    paused: bool = false,

    speed_notice_until_ns: i96 = 0,
    input_indicator: Fps.Capture.Indicator = .{},
    video_indicator: Fps.Capture.Indicator = .{},
    state_notice: Fps.StateNotice.Timer = .{},
    frames_to_advance: u32 = 0,
    library_hash: [40]u8,
    playable_sha1: [40]u8,
    base_sha1: ?[40]u8,
    playtime: @import("../library/playtime.zig").Timer = .{},
    refresh_frame: bool = false,
    first_frame: bool = true,
    fault: ?Diagnostic.Fault = null,
    movie: ?*Movie = null,
    movie_interrupted: bool = false,
    recording: ?Recording = null,

    rewind_strip: ?History.Strip = null,
    controller_rewind: bool = false,

    const PatchBase = LastSession.PatchBase;

    const Loaded = struct { game: Game, reused_save: ?SaveSession = null };

    fn load(
        gpa: std.mem.Allocator,
        io: std.Io,
        source: Source,
        patch_base: ?PatchBase,
        options: cartridge.Options,
        audio: ?*Playback,
        storage: Storage,
        rewind_seconds: u8,
        previous_save: ?SaveSession,
        preferences: ?*const Prefs,
    ) !Loaded {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const filename = source.name();
        const rom_name = try allocator.dupe(u8, if (patch_base) |base| base.sources[0].name() else filename);
        var library_hash: [40]u8 = undefined;
        const rom = if (patch_base) |base| patched: {
            const patch = source.read(io, gpa, 64 * 1024 * 1024) catch |err| switch (err) {
                error.StreamTooLong => return error.PatchTooLarge,
                else => return err,
            };
            defer gpa.free(patch);
            if (base.primary_hash) |hash| library_hash = hash else _ = fingerprint(patch, &library_hash);
            break :patched try LastSession.applyPatch(allocator, base.rom, patch);
        } else try source.read(io, allocator, @import("libzaza").max_rom_size);
        const title = if (patch_base != null and patch_base.?.sources.len > 1)
            try std.fmt.allocPrintSentinel(allocator, "Zaza — {s} · {s} (+{d})", .{ rom_name, patch_base.?.sources[1].name(), patch_base.?.sources.len - 1 }, 0)
        else if (patch_base != null)
            try std.fmt.allocPrintSentinel(allocator, "Zaza — {s} · {s}", .{ rom_name, filename }, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "Zaza — {s}", .{rom_name}, 0);
        const digest = GameSession.imageHash(rom);
        const startup = if (preferences) |prefs| try @import("bios_settings.zig").resolve(allocator, storage.root, prefs, digest, options) else options;
        const session = try GameSession.create(gpa, allocator, io, .{
            .rewind_seconds = rewind_seconds,
            .rom = rom,
            .digest = digest,
            .options = startup,
            .preferences = preferences,
            .paths = .{ .root = storage.root, .states = storage.states, .cheats = storage.cheats },
        });
        errdefer session.deinit(io);
        const machine = session.machine;
        if (audio) |playback| machine.setAudioCapture(&playback.capture);
        var sha1: [40]u8 = undefined;
        _ = fingerprint(rom, &sha1);
        if (patch_base == null) library_hash = sha1;
        try session.loadCheats(io, &sha1);
        session.configureBoot(Prefs.user.hardcore(), preferences == null);
        var game: Game = .{
            .arena = undefined, // Take ownership after the final load allocation.
            .session = session,
            .title = title,
            .rom_name = rom_name,
            .cartridge_source = try LastSession.Cartridge.capture(allocator, io, if (patch_base) |base| base.sources else &.{}, source, startup),
            .library_hash = library_hash,
            .playable_sha1 = sha1,
            .base_sha1 = if (patch_base) |base| hash: {
                if (base.sources.len != 1) break :hash null;
                var hex: [40]u8 = undefined;
                _ = fingerprint(base.rom, &hex);
                break :hash hex;
            } else null,
        };
        // A resumed checkpoint must reopen its original chip, even after a preference edit.
        game.cartridge_source.options.save.kind = machine.saveMemory().kind;
        const reused = try session.openBattery(allocator, io, storage.saves, game.cartridge_source.options.save.path, previous_save);
        try session.openClock(allocator, io, reused, options.rtc_start == null, localClockOffset);
        game.arena = arena;
        return .{ .game = game, .reused_save = reused };
    }

    fn localClockOffset(_: std.Io) i64 {
        return Menu.localClockOffset();
    }

    fn togglePause(self: *Game) void {
        self.paused = !self.paused;
        if (self.paused) self.session.noteAssist(.emulator_pause);
        if (!self.paused) self.frames_to_advance = 0;
        if (self.paused and self.session.run_ahead != null) self.refresh_frame = true;
    }

    fn flush(self: *Game, io: std.Io) !void {
        if (self.fault != null) return;
        try self.session.flush(io);
    }

    fn files(self: *const Game, storage: Storage) GameFiles.Location {
        return .{ .root = storage.root, .image = self.session.rom_hash };
    }

    fn indexGame(self: *const Game, io: std.Io, storage: Storage, state: [32]u8) void {
        self.files(storage).rememberGame(io, &self.library_hash, state, if (self.session.save) |save| save.path else null, self.rom_name) catch |err|
            std.log.warn("indexing game files for {s}: {s}", .{ self.rom_name, @errorName(err) });
    }

    fn stopRecording(self: *Game, io: std.Io) !void {
        if (self.recording) |*recording| {
            defer {
                recording.close(io);
                self.recording = null;
            }
            errdefer self.input_indicator.set(.failed);
            try recording.finish(io, self.session.machine);
            self.input_indicator.set(.saved);
        }
    }

    fn deinit(self: *Game, io: std.Io) void {
        if (self.recording) |*recording| recording.close(io);
        if (self.movie) |movie| movie.stop() catch |err| std.log.err("finishing movie: {s}", .{@errorName(err)});
        self.session.deinit(io);
        self.arena.deinit();
    }
};

const App = struct {
    pub const mach_module = .app;
    pub const mach_systems = .{ .main, .init, .tick, .pollInput, .emulate, .publish, .render, .deinit };
    pub fn main(app: *App, core: *mach.Core, app_mod: mach.Mod(App), core_mod: mach.Mod(mach.Core), io: std.Io) void {
        app.init(core, app_mod, core_mod, io) catch |err| {
            app.startup_error = err;
            Menu.showError("Couldn’t start the player", "Player window", err);
            return;
        };
        core_mod.call(.main);
    }

    pub const tick = mach.schedule(.{
        .{ App, .pollInput },
        .{ App, .emulate },
        .{ App, .publish },
    });

    const TiltPad = @import("windows/tilt_pad.zig");
    const Axes = @import("libzaza").Tilt.Axes;
    motion: Gamepad.Motion = .{},
    use_motion: bool = false,
    gyro_present: bool = false,
    gyro_available: bool = false,
    gyro_motion: bool = true,
    gyro_input: std.atomic.Value(i8) = .init(0),
    tilt_pad: ?TiltPad = null,
    idle_account: ?*@import("achievements.zig") = null,
    achievement_panel: @import("windows/achievements.zig").Panel = .{},
    speedrun_panel: @import("windows/speedrun.zig").Panel = .{},
    speedrun_closing: std.atomic.Value(bool) = .init(false),
    tilt_rom: ?[32]u8 = null,
    tilt_input: std.atomic.Value(u16) = .init(0),
    menu: Menu = undefined,
    filtering: std.atomic.Value(ProcessedImage.Filter) = .init(.nearest),
    affine_2x: std.atomic.Value(bool) = .init(false),
    affine_buffers: ?*[2]video.AffineFrame = null,
    affine_write: u1 = 0,
    pending_affine: bool = false,
    pending_affine_generation: u64 = 0,
    display_affine_generation: u64 = 0,
    display_affine: ?*const video.AffineFrame = null,
    background_changed: std.atomic.Value(bool) = .init(false),
    pending_background: Settings.Background = .{},
    display_background: Settings.Background = .{},
    fractional_scaling: std.atomic.Value(bool) = .init(false),
    sharpness: std.atomic.Value(u8) = .init(0),
    pixel_grid: std.atomic.Value(u32) = .init(0),
    display_profile: std.atomic.Value(u32) = .init(0),
    finder_allocator: std.mem.Allocator,
    finder_ready: bool = false,
    pending_finder_rom: ?[]u8 = null,
    initial_rom: ?[]const u8 = null,
    open_failure: ?struct { path: []const u8, reason: anyerror } = null,
    replay_path: ?[]const u8 = null,
    replay_arena: ?std.heap.ArenaAllocator = null,
    replay: ?Replay.Player = null,
    replay_paused: bool = false,
    replay_speed: Config.Speed = .normal,
    replay_done: bool = false,
    replay_title: []const u8 = "",

    new_window: bool,
    profile_lock: std.Io.File,
    config: Config,
    bindings: Keyboard.Bindings,
    bindings_changed: bool = false,
    storage: Storage,
    options: cartridge.Options,
    game: ?Game = null,
    // AppKit replaces the cartridge on the main thread, between emulation frames.
    pause_menu_dirty: bool = false,
    menu_fps: bool = false,
    menu_recording: bool = false,
    fps_enabled: std.atomic.Value(u8) = .init(0),
    pause_unfocused: bool = false,
    always_on_top: bool = false,
    background: bool = false,
    quick_open: bool = false,
    clear_frame: bool = false,
    shutdown: Shutdown = undefined,
    library_after_shutdown: ?LibraryMode = null,
    managing_states: bool = false,
    game_mutex: std.Io.Mutex = .init,
    core: *mach.Core = undefined,
    window_id: mach.ObjectID = undefined,
    launch: Settings.Launch = .{},
    pending_sunlight: ?struct { rom: [32]u8, level: u8 } = null,
    pending_volume: ?u8 = null,
    show_meters: bool = false,
    pending_meters: ?Fps.Meters = null,
    display_meters: ?Fps.Meters = null,
    display_fps: bool = false,
    pending_speed_notice: ?Config.Speed = null,
    display_speed_notice: ?Config.Speed = null,
    pending_capture: Fps.Capture = .{},
    display_capture: Fps.Capture = .{},
    pending_achievement: ?Fps.Achievement = null,
    display_achievement: ?Fps.Achievement = null,
    pending_state_notice: ?Fps.StateNotice = null,
    display_state_notice: ?Fps.StateNotice = null,
    audio: ?*Playback,
    output_revision: u32 = 0,
    recovery_pending: std.atomic.Value(bool) = .init(false),
    reporting_recovery: bool = false,
    audio_suspended: bool = false,
    cartridge_generation: u64 = 0,
    frame: video.Frame = @splat(@splat(black)),
    app_thread: mach.Thread = undefined,
    video_thread: VideoThread = .{},
    startup_error: ?anyerror = null,
    graphics_warning_shown: bool = false,
    mmpx_warning_pending: std.atomic.Value(bool) = .init(false),
    renderer: ?Renderer = null,
    keys: GameplayInput = .{},
    player_window: *objc.app_kit.Window = undefined,
    controller_timer: *objc.objc.Id = undefined,
    fast_controller_timer: bool = false,
    window_visible: std.atomic.Value(bool) = .init(true),
    redraw_requested: std.atomic.Value(bool) = .init(true),
    fps_needs_sample: std.atomic.Value(bool) = .init(false),
    reset_visible_fps: std.atomic.Value(bool) = .init(false),
    redraw: @import("idle.zig").Redraw = .{},
    skipped_snapshot: bool = false,
    controller_buttons: std.atomic.Value(u16) = .init(0),
    controller_armed: bool = false,
    cancel_controller_rewind: std.atomic.Value(bool) = .init(false),
    controller_device: ?*objc.objc.Id = null,
    controller_gestures: ControllerGestures = .{},
    controller_fast: std.atomic.Value(bool) = .init(false),
    player_focused: bool = false,
    rumble: @import("controller_rumble.zig") = .{},
    rumble_until: std.atomic.Value(i64) = .init(0),
    playtime_focused: std.atomic.Value(bool) = .init(false),
    track_playtime: bool = true,
    next_playtime_flush_ns: i96 = 0,
    gamepad: Gamepad = .{},
    controller_layout: Gamepad.Layout = .{},
    rewind_key: ?mach.Core.KeyButtonID = null,
    fast_forward_key: ?mach.Core.KeyButtonID = null,
    next_frame_ns: ?i96 = null,
    pending: ?video.Frame = null,
    frame_revision: u64 = 0,
    pending_period_ns: ?i96 = null,
    display_period_ns: ?i96 = null,

    pub fn init(
        app: *App,
        core: *mach.Core,
        app_mod: mach.Mod(App),
        core_mod: mach.Mod(mach.Core),
        io: std.Io,
    ) !void {
        try core.init(io);
        app.core = core;
        core.on_exit = app_mod.id.deinit;
        const window_id = try core.windows.new(.{
            .title = if (app.game) |game| game.title else "Zaza — Open ROM (⌘O)",
            .width = window_width,
            .height = window_height,
            .on_render = app_mod.id.render,
        });
        // Create the AppKit window on the main thread
        // before starting the input and emulation thread.
        try core.tick(core_mod, io);
        const window = blk: {
            core.windows.lockShared();
            defer core.windows.unlockShared();
            const native = core.windows.get(window_id, .native) orelse return error.WindowNotCreated;
            break :blk native.window;
        };
        app.window_id = window_id;
        app.player_window = window;
        Players.setFullScreenRole(window, .primary);
        try @import("appearance.zig").restore();
        app.fps_enabled.store(@intFromBool(app.config.show_fps), .monotonic);
        app.menu = try Menu.install(app, performCommand, window, app.replay_path != null);
        app.syncOutput();
        Players.publishTitle(if (app.game) |g| g.title["Zaza — ".len..] else "Empty Player");
        app.syncSettingsLocked();
        if (app.initial_rom) |path| {
            app.game.?.indexGame(io, app.storage, app.game.?.session.states.identity);
            app.menu.rememberRom(io, app.storage.root, path);
            LibraryPreferences.recordLaunch(io, &app.game.?.library_hash);
        }
        app.menu.updateChannels(if (app.audio) |audio| audio.capture.muted_channels else null);
        app.menu.updateMute(if (app.audio) |audio| audio.buffer.muted.load(.monotonic) else null);
        app.menu.updateStates(if (app.game) |game| game.session.states.occupied else null);
        app.menu.updateGameControls(app.game != null, false, .normal);
        try Menu.installRomDrop(window, app, App.openFromFinder);
        app.finder_ready = true;
        const has_session = app.sessionAvailable();
        app.menu.enableResume(has_session);
        var cancel_replay = false;
        if (app.replay_path) |path| {
            Players.bringForward();
            cancel_replay = !(app.startReplay(path) catch |err| failed: {
                Menu.showError("Couldn’t open replay", path, err);
                break :failed false;
            });
        } else if (app.pending_finder_rom) |path| {
            app.pending_finder_rom = null;
            defer app.finder_allocator.free(path);
            _ = app.openFromFinder(path);
        } else if (app.open_failure) |failed| {
            Menu.showError("Couldn’t open the game", failed.path, failed.reason);
            app.open_failure = null;
        } else if (!app.new_window and has_session and app.game == null and Menu.resumeOnLaunch() and std.meta.eql(app.options, cartridge.Options{})) {
            app.resumeLast(true) catch |err| Menu.showError("Couldn’t resume the last session", LastSession.filename, err);
        }
        if (app.new_window) Players.bringForward();
        app.app_thread = try mach.startThread(core, app_mod.id.tick, core_mod, .app);
        app.gamepad.hid.start();
        app.controller_timer = Gamepad.startPolling(app, pollController, false);
        if (cancel_replay) core.exit();
    }

    fn sessionAvailable(app: *const App) bool {
        const io = app.core.io;
        const dir = std.Io.Dir.cwd().openDir(io, app.storage.root, .{}) catch return false;
        defer dir.close(io);
        dir.access(io, LastSession.filename, .{}) catch return false;
        return true;
    }

    // AppKit delivers this timer and all modal commands on the main thread.
    fn pollController(app: *App) void {
        // The library is modal. Keep AppKit responsive while Mach presents the fade.
        if (app.library_after_shutdown) |mode| {
            if (std.Io.Clock.awake.now(app.core.io).nanoseconds - app.shutdown.start_ns >= Shutdown.duration_ns)
                app.openLibrary(mode);
            return;
        }
        if (app.core.graphics_failed.load(.acquire)) {
            if (!app.graphics_warning_shown) {
                if (!app.game_mutex.tryLock()) return;
                app.graphics_warning_shown = true;
                const has_game = app.game != null and app.replay_path == null;
                if (app.game) |*game| {
                    game.paused = true;
                    game.playtime.sample(std.Io.Clock.awake.now(app.core.io).nanoseconds, false);
                }
                if (app.audio) |audio| audio.buffer.discardQueued();
                app.game_mutex.unlock(app.core.io);
                app.releaseController();
                app.rumble.close();
                _ = Menu.backupAlert("The graphics device stopped responding", if (has_game) "Playback has stopped. You can save your current game state from the States menu. Close and reopen the player to restore video." else "Close and reopen the player to restore video.", false);
            }
            return;
        }
        if (app.mmpx_warning_pending.swap(false, .acq_rel)) {
            _ = Menu.backupAlert("MMPX is unavailable", "This player is using nearest filtering. You can choose another filter from Settings → Display.", false);
        }
        // NSWindowOcclusionStateVisible includes partially exposed windows.
        const visible_bit = 1 << 1;
        const visible = (objc.objc.msgSend(app.player_window, "occlusionState", usize, .{}) & visible_bit) != 0;
        if (app.window_visible.swap(visible, .acq_rel) != visible) {
            app.reset_visible_fps.store(true, .release);
            app.redraw_requested.store(true, .release);
            app.core.events_ready.set(app.core.io);
        }
        defer {
            const fast = app.speedrun_panel.focused() or (visible and app.player_focused and (app.controller_device != null or app.tilt_pad != null));
            if (fast != app.fast_controller_timer) {
                objc.objc.msgSend(app.controller_timer, "invalidate", void, .{});
                app.controller_timer = Gamepad.startPolling(app, pollController, fast);
                app.fast_controller_timer = fast;
            }
        }
        if (app.reporting_recovery or app.quick_open) return;
        app.speedrun_panel.poll(app.core.io, std.Io.Clock.awake.now(app.core.io).nanoseconds);
        if (app.speedrun_panel.takeRetryRequest()) app.speedrunControl(.retry);
        if (app.game_mutex.tryLock()) {
            if (app.game) |*game| {
                app.achievement_panel.poll(game.session, std.Io.Clock.awake.now(app.core.io).nanoseconds);
            }
            if (app.pause_menu_dirty) {
                app.pause_menu_dirty = false;
                if (app.game) |*game| app.menu.updateGameControls(true, game.paused, game.session.speed);
            }
            const recording = if (app.game) |*game| game.recording != null else false;
            app.game_mutex.unlock(app.core.io);
            app.achievement_panel.serviceSettings(app);
            const fps = app.fps_enabled.load(.monotonic) != 0;
            if (fps != app.menu_fps or recording != app.menu_recording) {
                app.menu.updateIndicators(fps, recording);
                app.menu_fps = fps;
                app.menu_recording = recording;
            }
        }
        if (app.recovery_pending.load(.acquire) and Gamepad.focused(app.player_window))
            app.presentRecovery();
        const revision = Outputs.revision.load(.acquire);
        if (app.output_revision != revision) {
            app.output_revision = revision;
            app.audio_suspended = false;
            app.syncOutput();
        }
        if (app.replay_path != null) return;
        const focused = Gamepad.focused(app.player_window);
        app.playtime_focused.store(focused, .monotonic);
        const now = std.Io.Clock.awake.now(app.core.io).nanoseconds;
        if ((app.player_focused and !focused) or now >= app.next_playtime_flush_ns) {
            // AppKit can run this timer inside a modal command that holds the game lock.
            if (app.game_mutex.tryLock()) {
                app.drainPlaytimeAndUnlock();
                app.next_playtime_flush_ns = now + std.time.ns_per_min;
            } else app.next_playtime_flush_ns = now;
        }
        if (!focused) {
            app.rumble.test_until = 0;
            app.rumble.update(now, false);
            app.motion.pause();
            app.gyro_input.store(0, .release);
            app.tilt_input.store(0, .release);
            app.player_focused = false;
            app.releaseController();
            return;
        }
        if (!app.player_focused) {
            // Another player may have saved a state, changed settings, or closed with a checkpoint.
            app.player_focused = true;
            Prefs.user.reload() catch |err| std.log.warn("reading zaza.ini: {s}", .{@errorName(err)});
            @import("appearance.zig").restore() catch |err| std.log.warn("loading appearance: {s}", .{@errorName(err)});
            app.syncOutput();
            app.menu.refreshShared(app.sessionAvailable());
            app.game_mutex.lockUncancelable(app.core.io);
            defer app.game_mutex.unlock(app.core.io);
            if (app.game) |*game| {
                game.session.states.refresh(app.core.io);
                app.menu.updateStates(game.session.states.occupied);
            }
            app.syncSettingsLocked();
        }
        const physical = app.gamepad.physical();
        const could_rumble = app.rumble.capable;
        app.rumble.attach(if (physical.apple) physical.device else null);
        if (could_rumble != app.rumble.capable) objc.objc.msgSend(app.menu.rumble_item, "setEnabled:", void, .{app.rumble.capable});
        app.rumble.update(now, visible and now < app.rumble_until.load(.acquire));
        if (app.tilt_rom != null) {
            const profile = physical.motion();
            if (profile == null or (app.motion.profile != null and app.motion.profile != profile)) {
                app.use_motion = false;
                app.motion.stop();
            }
            const motion_axes = if (app.use_motion) app.motion.read(profile.?) else null;
            const axes = if (app.tilt_pad) |*panel| blk: {
                const value = panel.poll(physical.right_stick, profile != null, motion_axes);
                switch (panel.request) {
                    .enable => app.use_motion = profile != null,
                    .disable => {
                        app.use_motion = false;
                        app.motion.stop();
                    },
                    .center => app.motion.calibration = .{},
                    .none => {},
                }
                panel.request = .none;
                break :blk value;
            } else motion_axes orelse physical.right_stick;
            app.tilt_input.store(@bitCast(axes), .release);
        }
        if (app.gyro_present) {
            const profile = physical.motion();
            const available = if (profile) |p| objc.objc.msgSend(p, "hasRotationRate", bool, .{}) else false;
            if (available != app.gyro_available) {
                app.gyro_available = available;
                app.menu.updateGyro(true, available, app.gyro_motion);
            }
            const rate = if (available and app.gyro_motion) app.motion.gyro(profile.?) else blk: {
                if (!app.use_motion) app.motion.stop();
                break :blk @as(i8, 0);
            };
            app.gyro_input.store(if (physical.right_stick.x != 0) physical.right_stick.x else rate, .release);
        }
        if (physical.device != app.controller_device) {
            app.releaseController();
            app.controller_device = physical.device;
        }
        if (physical.device == null) return;
        const state = app.controller_layout.map(physical.held);
        if (!app.controller_armed) {
            app.controller_armed = std.meta.eql(state, Gamepad.Layout.State{});
            return;
        }
        const gesture = app.controller_gestures.sample(state, std.Io.Clock.awake.now(app.core.io).nanoseconds);
        app.controller_fast.store(gesture.fast, .release);
        if (gesture.capture_input) {
            app.controller_buttons.store(0, .release);
            if (gesture.action == .library or gesture.action == .quick_menu) {
                if (gesture.action == .quick_menu and app.game != null) app.performCommand(.quick_menu, 0) else app.openLibrary(.controller);
                return;
            }
            app.controllerRewind(gesture.action) catch |err| {
                app.releaseController();
                Menu.showError("Couldn’t rewind", "Checkpoints", err);
            };
            return;
        }
        const pad: GameplayInput.Pad = .{ .buttons = state.buttons, .turbo = state.turbo, .cheat_button = state.cheat_button };
        app.controller_buttons.store(@bitCast(pad), .release);
        if (gesture.speedrun & Speedrun.Action.retry.mask() != 0) {
            app.speedrunControl(.retry);
            return;
        }
        for (std.enums.values(Speedrun.Action)) |control| {
            if (gesture.speedrun & control.mask() != 0) app.speedrunControl(control);
        }
        switch (gesture.action) {
            .save => app.performCommand(.save_state, 0),
            .load => app.performCommand(.load_state, 0),
            else => {},
        }
    }

    fn presentRecovery(app: *App) void {
        if (!app.game_mutex.tryLock()) return;
        const io = app.core.io;
        app.recovery_pending.store(false, .release);
        var detail_buf: [512]u8 = undefined;
        const generation = app.cartridge_generation;
        const detail = if (app.game) |*game| text: {
            const fault = game.fault orelse break :text null;
            break :text std.fmt.bufPrintZ(&detail_buf, "{s} at PC 0x{x:0>8}. Load a saved state to continue, or export recent gameplay for diagnosis. Your saves on disk are safe.", .{ fault.reason, fault.pc }) catch unreachable;
        } else null;
        const audio_failed = if (app.audio) |p| p.capture.failure != null else false;
        app.game_mutex.unlock(io);
        app.reporting_recovery = true;
        defer app.reporting_recovery = false;
        if (audio_failed) {
            app.audio_suspended = true;
            app.switchOutput(null, Settings.load(app.settingsRom()).playback(app.launch)) catch unreachable;
            if (detail == null and Menu.replayPrompt("Audio output stopped", "Gameplay can continue silently. To reconnect later, choose Audio → Retry Audio Output.", "Retry Audio"))
                app.performCommand(.retry_audio, 0);
        }
        if (detail) |message| {
            const action = Menu.recoveryAction(message) orelse return;
            if (app.cartridge_generation == generation) app.performCommand(action, 0);
        }
    }

    fn retryAudio(app: *App) void {
        app.switchOutput(null, Settings.load(app.settingsRom()).playback(app.launch)) catch unreachable;
        app.audio_suspended = false;
        app.selectOutput(Outputs.preference(), false) catch |err| {
            Menu.showError("Couldn’t restart audio", "Audio output", err);
            return;
        };
        if (app.audio == null) Menu.showError("Couldn’t restart audio", "Audio output", error.NoPlaybackDevice);
    }

    fn controllerRewind(app: *App, action: ControllerGestures.Action) !void {
        if (action == .none) return;
        app.game_mutex.lockUncancelable(app.core.io);
        defer app.game_mutex.unlock(app.core.io);
        const game = if (app.game) |*current| current else return;
        app.cancelControllerRewindLocked(game);
        switch (action) {
            .begin => game.controller_rewind = try app.beginRewindLocked(game, false),
            .older, .newer => if (game.controller_rewind) {
                app.moveRewindLocked(game, if (action == .older) .older else .newer);
            },
            .finish => if (game.controller_rewind) app.finishRewindLocked(game),
            else => unreachable,
        }
    }

    fn cancelControllerRewindLocked(app: *App, game: *Game) void {
        if (!app.cancel_controller_rewind.swap(false, .acq_rel) or !game.controller_rewind) return;
        // Restore the live position when the controller loses ownership during browsing.
        _ = game.session.history.select(game.session.machine, game.session.history.count);
        app.finishRewindLocked(game);
    }

    fn releaseController(app: *App) void {
        if (app.controller_gestures.mode == .rewind) app.cancel_controller_rewind.store(true, .release);
        app.controller_gestures = .{};
        app.controller_fast.store(false, .release);
        app.controller_buttons.store(0, .release);
        app.controller_armed = false;
    }

    fn openFromFinder(app: *App, path: []const u8) bool {
        // AppKit also offers file-valued command-line options such as --save and --bios.
        const replay = ReplaySource.isReplayPath(path);
        if (!replay and !std.ascii.endsWithIgnoreCase(path, ".gba")) return false;
        if (app.replay_path) |opening| {
            if (std.mem.eql(u8, path, opening)) return true;
            if (!replay) return false;
        }
        // AppKit can deliver the initial document before Mach creates the player window.
        if (!app.finder_ready) {
            const allocator = app.finder_allocator;
            const owned = allocator.dupe(u8, path) catch return false;
            if (app.pending_finder_rom) |old| allocator.free(old);
            app.pending_finder_rom = owned;
            return true;
        }
        if (replay) {
            Players.launchWindow(app.core.io, app.finder_allocator, path) catch |err| {
                Menu.showError("Couldn’t open replay", path, err);
                return false;
            };
            return true;
        }
        app.openCartridge(.{ .path = path }, .rom) catch |err| {
            Menu.showError("Couldn’t open the ROM", path, err);
            return false;
        };
        return true;
    }

    fn settingsRom(app: *App) ?[32]u8 {
        return if (app.game) |*game| game.session.rom_hash else null;
    }

    fn syncSunlightLocked(app: *App) void {
        const game = if (app.game) |*g| g else return app.menu.updateSunlight(null);
        app.menu.updateSunlight(if (game.session.machine.machine.bus.solar) |s| s.level else null);
    }

    fn syncSettingsLocked(app: *App) void {
        app.syncSunlightLocked();
        const gyro_present = if (app.game) |g| g.session.machine.machine.bus.gyro != null else false;
        if (app.gyro_present != gyro_present) {
            app.gyro_present = gyro_present;
            app.gyro_available = false;
            app.gyro_motion = true;
            app.gyro_input.store(0, .release);
            if (!app.use_motion) app.motion.stop();
        }
        app.menu.updateGyro(gyro_present, app.gyro_available, app.gyro_motion);
        const tilt_rom: ?[32]u8 = if (app.game) |*g| (if (g.session.machine.machine.bus.tilt != null) g.session.rom_hash else null) else null;
        if (!std.meta.eql(app.tilt_rom, tilt_rom)) {
            app.motion.stop();
            app.use_motion = false;
            if (app.tilt_pad) |*panel| panel.close();
            app.tilt_pad = null;
            app.tilt_rom = tilt_rom;
            app.tilt_input.store(0, .release);
            if (tilt_rom != null) app.tilt_pad = TiltPad.open(app.player_window) catch |err| blk: {
                std.log.warn("Opening tilt pad: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        app.menu.updateReader(if (app.game) |*g| g.session.machine.machine.bus.e_reader != null else false);
        app.menu.updateTilt(tilt_rom != null, app.tilt_pad != null);
        app.pause_unfocused = (Prefs.user.number(null, "pause_unfocused") orelse 0) != 0;
        app.menu.checkWindowOptions(app.pause_unfocused, app.always_on_top);
        app.track_playtime = Prefs.user.trackPlaytime();
        const settings = Settings.load(app.settingsRom());
        if (app.game) |*game| {
            game.session.setRunAhead(settings.effective(.run_ahead) == 1) catch |err|
                std.log.warn("Run-ahead unavailable: {s}", .{@errorName(err)});
        }
        app.video_thread.configure(app.core.io, app.core.allocator, settings, app.launch);
        app.applyDisplayLocked(settings);
        app.applyAudioLocked(settings.playback(app.launch));
        const controller_layout = Controller.effective(app.settingsRom());
        if (!std.meta.eql(controller_layout, app.controller_layout)) {
            app.controller_layout = controller_layout;
            app.releaseController();
        }
        const layout = Keyboard.effective(app.settingsRom());
        if (!std.meta.eql(layout, app.bindings)) {
            app.bindings = layout;
            app.bindings_changed = true;
        }
    }

    fn vsyncMode(settings: Settings) mach.Core.VSyncMode {
        return if (settings.effective(.vsync) != 0) .triple else .none_low_latency;
    }

    fn applyDisplayLocked(app: *App, settings: Settings) void {
        {
            const mode = vsyncMode(settings);
            app.core.windows.lock();
            defer app.core.windows.unlock();
            if (app.core.windows.get(app.window_id, .vsync_mode) != mode)
                app.core.windows.set(app.window_id, .vsync_mode, mode);
        }
        app.pending_background = settings.backgroundImage();
        app.background_changed.store(true, .release);
        app.menu.checkDisplay(settings);
        app.display_profile.store(settings.effective(.profile), .monotonic);
        app.affine_2x.store(settings.effective(.affine_2x) != 0, .monotonic);
        app.fractional_scaling.store(settings.effective(.scaling) != 0, .monotonic);
        app.sharpness.store(settings.effective(.sharpness), .monotonic);
        app.pixel_grid.store(settings.effective(.pixel_grid), .monotonic);
        app.filtering.store(@enumFromInt(settings.effective(.filtering)), .monotonic);
        app.redraw_requested.store(true, .release);
        app.core.events_ready.set(app.core.io);
    }

    pub fn previewDisplay(app: *App, rom: ?[32]u8, draft: Settings) void {
        app.game_mutex.lockUncancelable(app.core.io);
        defer app.game_mutex.unlock(app.core.io);
        var current = draft;
        if (!std.meta.eql(app.settingsRom(), rom)) {
            const active = Settings.load(app.settingsRom());
            current.overrides = active.overrides;
            current.background.overrides = active.background.overrides;
        }
        app.applyDisplayLocked(current);
    }

    // Device enumeration and stream startup run on the UI thread. Only the capture
    // pointer handoff needs to wait for the current emulated frame to finish.
    pub fn selectOutput(app: *App, key: []const u8, require_match: bool) !void {
        var arena = std.heap.ArenaAllocator.init(app.finder_allocator);
        defer arena.deinit();
        const outputs = try Outputs.scan(arena.allocator());
        const selected = outputs.choose(key);
        if (require_match and key.len != 0 and
            (selected == null or !std.mem.eql(u8, selected.?.key, key))) return error.OutputDeviceDisconnected;

        const mix = Settings.load(app.settingsRom()).playback(app.launch);
        app.switchOutput(selected, mix) catch |err| {
            if (require_match or selected == null or selected.?.format.object == outputs.default_id) return err;
            try app.switchOutput(outputs.choose(""), mix);
        };
    }

    fn switchOutput(app: *App, selected: ?Outputs.Device, mix: AudioSettings) !void {
        const old = app.audio;
        const next = if (selected) |device| create: {
            if (old) |active| if (std.meta.eql(active.format, device.format)) return;
            const playback = try app.finder_allocator.create(Playback);
            errdefer app.finder_allocator.destroy(playback);
            try playback.open(app.finder_allocator, mix, device.format);
            break :create playback;
        } else null;
        if (old == next) return;
        {
            app.game_mutex.lockUncancelable(app.core.io);
            defer app.game_mutex.unlock(app.core.io);
            app.audio = next;
            if (next != null) app.audio_suspended = false;
            if (app.replay) |*replay| replay.machine.setAudioCapture(if (next) |p| &p.capture else null);
            if (app.game) |*game| game.session.machine.setAudioCapture(if (next) |p| &p.capture else null);
            app.applyAudioLocked(mix);
        }
        if (old) |p| {
            p.deinit();
            app.finder_allocator.destroy(p);
        }
    }

    fn syncOutput(app: *App) void {
        if (app.audio_suspended) return;
        app.selectOutput(Outputs.preference(), false) catch |err|
            std.log.warn("could not update audio output: {s}", .{@errorName(err)});
    }

    fn closeAudio(app: *App) void {
        if (app.audio) |audio| {
            audio.deinit();
            app.finder_allocator.destroy(audio);
            app.audio = null;
        }
    }

    fn applyAudioLocked(app: *App, next: AudioSettings) void {
        const volume = app.pending_volume orelse next.volume;
        app.menu.updateVolume(if (app.audio != null) volume else null);
        const audio = app.audio orelse {
            app.menu.updateChannels(null);
            app.menu.updateMute(null);
            return;
        };
        audio.buffer.volume.store(volume, .monotonic);
        audio.buffer.filter.store(next.filter, .monotonic);
        audio.buffer.setLatency(next.latency);
        audio.buffer.muted.store(next.muted, .monotonic);
        if (audio.capture.muted_channels != next.muted_channels) {
            audio.capture.muted_channels = next.muted_channels;
            audio.buffer.discardQueued();
        }
        app.menu.updateChannels(next.muted_channels);
        app.menu.updateMute(next.muted);
    }

    fn flushPlaytimeLocked(app: *App) void {
        if (app.game) |*game| game.playtime.flush(app.core.io, app.storage.root, &game.library_hash) catch |err|
            std.log.warn("saving playtime for {s}: {s}", .{ game.title, @errorName(err) });
    }

    fn drainPlaytimeAndUnlock(app: *App) void {
        const game = if (app.game) |*current| current else {
            app.game_mutex.unlock(app.core.io);
            return;
        };
        // The UI thread owns cartridge replacement. Emulation can keep adding time
        // while this batch waits for storage or another player's lock.
        var batch = game.playtime;
        batch.pending_ns -= batch.pending_ns % std.time.ns_per_ms;
        game.playtime.pending_ns -= batch.pending_ns;
        app.game_mutex.unlock(app.core.io);
        batch.flush(app.core.io, app.storage.root, &game.library_hash) catch |err| {
            app.game_mutex.lockUncancelable(app.core.io);
            defer app.game_mutex.unlock(app.core.io);
            game.playtime.pending_ns +|= batch.pending_ns;
            std.log.warn("saving playtime for {s}: {s}", .{ game.title, @errorName(err) });
        };
    }

    fn openLibrary(app: *App, mode: LibraryMode) void {
        app.playtime_focused.store(false, .monotonic);
        app.game_mutex.lockUncancelable(app.core.io);
        if (app.library_after_shutdown != null) {
            app.library_after_shutdown = null;
            app.clear_frame = true;
            app.syncSettingsLocked();
            app.core.events_ready.set(app.core.io);
        }
        app.drainPlaytimeAndUnlock();
        app.releaseController();
        defer app.releaseController();
        var arena = std.heap.ArenaAllocator.init(app.core.allocator);
        defer arena.deinit();
        const chosen = @import("../library/library_window.zig").choose(arena.allocator(), app.core.io, &app.gamepad, mode, app, App.editSettings, App.showGameDetails) catch |err| {
            Menu.showError("Couldn’t open the library", "Game Library", err);
            return;
        };
        if (chosen) |launch| {
            var reading = launch.sources[0];
            app.launchFromLibrary(arena.allocator(), launch, &reading) catch |err| {
                Menu.showError("Couldn’t launch the game", reading.name(), err);
                return;
            };
            launch.remember();
        }
    }

    fn launchFromLibrary(app: *App, a: std.mem.Allocator, launch: @import("../library/library_window.zig").Launch, reading: *Source) !void {
        const hash = launch.resume_hash orelse return app.openRecipe(.{ .sources = launch.sources, .options = app.options }, null, reading, false);
        const path = try LastSession.gamePath(a, app.storage.root, hash, .zaza);
        const saved = try LastSession.readPath(a, app.core.io, path);
        var recipe = saved.meta.cartridge;
        // Follow moved ROMs. A patched session retains its entire patch chain.
        if (recipe.sources.len == 1) recipe.sources = launch.sources;
        try app.openRecipe(recipe, saved, reading, false);
    }

    fn quickMenu(app: *App) !void {
        const io = app.core.io;
        const a = app.core.allocator;
        const result = menu: {
            app.game_mutex.lockUncancelable(io);
            if (app.quick_open or app.managing_states or app.game == null or app.game.?.session.history.cursor != null) {
                app.game_mutex.unlock(io);
                return;
            }
            app.quick_open = true;
            const can_load = app.game.?.session.states.occupied[0];
            const paused = app.game.?.paused;
            const muted = if (app.audio) |audio| audio.buffer.muted.load(.monotonic) else false;
            app.releaseController();
            app.game_mutex.unlock(io);
            defer {
                app.game_mutex.lockUncancelable(io);
                app.quick_open = false;
                app.bindings_changed = true;
                app.releaseController();
                app.game_mutex.unlock(io);
            }
            const html = try @import("windows/quick_menu.zig").render(a, .{
                .paused = paused,
                .can_load = can_load,
                .muted = muted,
                .hint = "↑ ↓ Select　 A Confirm　 B Back",
            });
            defer a.free(html);
            break :menu try @import("windows/web_dialog.zig").runWithAction(null, a, "Quick Menu", .{ .width = 310, .height = 360, .pad = &app.gamepad }, html.ptr, "choose:", {}, null, null);
        };
        const choice = result orelse return;
        defer a.free(choice);
        if (std.mem.eql(u8, choice, "library")) return app.openLibrary(.controller);
        inline for (.{ Menu.Action.toggle_pause, .save_state, .load_state, .toggle_mute, .restart_game, .stop_game }) |command| {
            if (std.mem.eql(u8, choice, @tagName(command))) return app.performCommand(command, if (command == .stop_game) 1 else 0);
        }
    }

    fn performCommand(app: *App, action: Menu.Action, slot: usize) void {
        app.playtime_focused.store(false, .monotonic);
        defer app.core.events_ready.set(app.core.io);
        app.handleCommand(action, slot) catch |err| Menu.showError("Couldn’t save settings", "zaza.ini", err);
    }

    fn speedrunControl(app: *App, control: Speedrun.Action) void {
        if (app.game == null or app.replay_path != null) return;
        switch (control) {
            .retry => app.performCommand(.speedrun_retry, 0),
            .show => app.performCommand(.speedrun_timer, 0),
            else => app.speedrun_panel.action(app.core.io, control.timerAction().?),
        }
    }

    const PendingSpeedrun = struct { app: *App, generation: u64, control: Speedrun.Action };

    // Keyboard events arrive on the emulation thread. Dispatch immediately to
    // the same main thread that owns the timer and its web view.
    fn enqueueSpeedrun(app: *App, generation: u64, control: Speedrun.Action) void {
        if (app.speedrun_closing.load(.acquire)) return;
        const request = std.heap.page_allocator.create(PendingSpeedrun) catch return;
        request.* = .{ .app = app, .generation = generation, .control = control };
        objc.system.dispatch_async_f(&objc.system._dispatch_main_q, request, deliverSpeedrun);
    }

    fn deliverSpeedrun(context: ?*anyopaque) callconv(.c) void {
        const request: *PendingSpeedrun = @ptrCast(@alignCast(context.?));
        defer std.heap.page_allocator.destroy(request);
        const app = request.app;
        if (app.speedrun_closing.load(.acquire) or app.cartridge_generation != request.generation) return;
        app.speedrunControl(request.control);
    }

    fn startReplay(app: *App, path: []const u8) !bool {
        const io = app.core.io;
        app.replay_arena = std.heap.ArenaAllocator.init(app.finder_allocator);
        const a = app.replay_arena.?.allocator();
        const source = try ReplaySource.File.open(a, io, path);
        const info = source.info();
        const window = @import("../library/library_window.zig");
        var image: ?[]const u8 = null;
        if (window.libraryFolder()) |folder| {
            image = @import("../library/replay_match.zig").find(app.finder_allocator, io, info.identity, folder, try window.cacheRoot(a)) catch |err| missing: {
                std.log.warn("matching replay against library: {s}", .{@errorName(err)});
                break :missing null;
            };
        }
        const matched = image;
        defer if (matched) |bytes| app.finder_allocator.free(bytes);
        if (matched) |bytes| image = try a.dupe(u8, bytes);
        const title = try a.dupeZ(u8, info.title);
        const seconds = info.frames *| @as(u64, @intCast(frame_period_ns)) / std.time.ns_per_s;
        const detail = try std.fmt.allocPrintSentinel(a, "{s} · {d}m {d}s{s}", .{ info.game, seconds / 60, seconds % 60, @as([]const u8, if (image == null) "\nChoose the matching ROM, including any patches used for this recording." else "") }, 0);
        if (image == null) {
            if (!Menu.replayPrompt(title, detail, "Locate ROM…")) return false;
            while (true) {
                const rom_path = Menu.chooseFile(.replay_rom) orelse return false;
                const candidate = (Source{ .path = rom_path }).read(io, app.finder_allocator, @import("libzaza").max_rom_size) catch |err| {
                    Menu.showError("Couldn’t read ROM", rom_path, err);
                    continue;
                };
                defer app.finder_allocator.free(candidate);
                if (info.identity.matches(candidate)) {
                    image = try a.dupe(u8, candidate);
                    break;
                }
                Menu.showError("Different ROM revision", rom_path, error.ReplayRomMismatch);
            }
        }
        const digest = GameSession.imageHash(image.?);
        var options = app.options;
        if (source == .movie) {
            options = try @import("bios_settings.zig").resolve(a, app.storage.root, &Prefs.user, digest, options);
            // The recorded movie determines boot mode, irrespective of the player's
            // normal per-game startup preference.
            options.boot = app.options.boot;
            while (true) {
                const firmware = source.firmwareNotice(a, io, options) catch "The selected BIOS could not be read. Choose a BIOS or cancel.";
                const playback_detail = try std.fmt.allocPrintSentinel(a, "{s} · {d}m {d}s\nBizHawk · {s}\n{s}\nSource synchronization is unverified. Playback uses an isolated game state.", .{ info.game, seconds / 60, seconds % 60, info.core, firmware }, 0);
                switch (Menu.moviePrompt(title, playback_detail)) {
                    .cancel => return false,
                    .bios => {
                        options.bios_path = try a.dupe(u8, Menu.chooseFile(.replay_bios) orelse return false);
                    },
                    .play => break,
                }
            }
        } else {
            const playback_detail = try std.fmt.allocPrintSentinel(a, "{s} · {d}m {d}s", .{ info.game, seconds / 60, seconds % 60 }, 0);
            if (!Menu.replayPrompt(title, playback_detail, "Play Replay")) return false;
        }
        while (true) {
            const player = source.player(a, io, image.?, options, if (source == .native) try options.emulatorOptions(io, a) else .{}) catch |err| {
                if (err != error.DifferentCartridge) return err;
                if (!Menu.replayPrompt(title, "This recording used a different BIOS. Choose the matching BIOS to play it.", "Locate BIOS…")) return false;
                options.bios_path = try a.dupe(u8, Menu.chooseFile(.replay_bios) orelse return false);
                continue;
            };
            app.replay = player;
            break;
        }
        var settings = Settings.load(digest);
        if (info.display) |display| try display.apply(&settings);
        app.video_thread.configure(app.core.io, app.core.allocator, settings, app.launch);
        app.applyDisplayLocked(settings);
        app.replay_title = title;
        app.menu.updateSpeed(true, app.replay_speed);
        app.core.windows.lock();
        defer app.core.windows.unlock();
        try app.core.fmtTitle(app.window_id, "{s} · {s}", .{ title, @as([]const u8, if (source == .movie) "BK2 Replay" else "Replay") });
        Players.publishTitle(title);
        return true;
    }

    fn manageBackup(app: *App, restoring: bool) !void {
        const io = app.core.io;
        const gpa = app.core.allocator;
        if (restoring and app.game != null) return error.BackupPlayerBusy;
        const path = if (restoring) Menu.chooseFile(.backup) orelse return else Menu.chooseCapturePath(.backup) orelse return;
        if (restoring and !Menu.backupAlert("Restore this backup?", "Matching saves, states, recordings, playtime totals, library preferences, and zaza.ini will be replaced. Other games and files will be kept.", true)) return;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const profile: Backup.Profile = .{ .root = app.storage.root, .config = Prefs.user.path };
        {
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            if (app.game) |*game| {
                if (restoring) return error.BackupPlayerBusy;
                if (game.recording != null or game.movie != null) return error.BackupRecordingActive;
                try game.flush(io);
            }
            // Every desktop process holds a shared lock, including empty players. During
            // a snapshot no peer can change files or start a game with the old settings.
            app.profile_lock.unlock(io);
            defer app.profile_lock.lock(io, .shared) catch |err| std.debug.panic("profile lock: {s}", .{@errorName(err)});
            if (!try app.profile_lock.tryLock(io, .exclusive)) return error.BackupOtherPlayers;
            defer app.profile_lock.unlock(io);
            if (restoring) {
                const result = try Backup.restoreZip(arena.allocator(), io, profile, path, GameFiles.Inventory);
                app.config = result.config;
                LibraryPreferences.restore(result.preferences);
                try Prefs.user.reload();
                try @import("appearance.zig").restore();
                app.menu.checkInterfaceSize();
                app.menu.refreshShared(app.sessionAvailable());
                app.syncSettingsLocked();
            } else {
                if (app.game) |*game| try game.playtime.flush(io, app.storage.root, &game.library_hash);
                try Backup.exportZip(gpa, io, profile, path, try LibraryPreferences.snapshot(arena.allocator()), GameFiles.Inventory);
            }
        }
        if (restoring) app.syncOutput();
        _ = if (restoring)
            Menu.backupAlert("Backup restored", "Open your ROM folder in Game Library to play your games. Load a restored state from the States menu.", false)
        else
            Menu.backupAlert("Backup exported", "Your ZIP is ready to copy to another computer.", false);
    }

    fn handleCommand(app: *App, action: Menu.Action, slot: usize) !void {
        if (action == .retry_audio) return app.retryAudio();
        if (app.replay_path != null) {
            switch (action) {
                .quit => app.core.exit(),
                .toggle_mute => {
                    app.game_mutex.lockUncancelable(app.core.io);
                    defer app.game_mutex.unlock(app.core.io);
                    const audio = app.audio orelse return;
                    const muted = !audio.buffer.muted.load(.monotonic);
                    app.launch.muted = muted;
                    audio.buffer.muted.store(muted, .monotonic);
                    app.menu.updateMute(muted);
                },
                .toggle_pause, .toggle_half_speed, .toggle_fast_forward => {
                    app.game_mutex.lockUncancelable(app.core.io);
                    defer app.game_mutex.unlock(app.core.io);
                    if (app.replay_done) return;
                    if (action == .toggle_pause) {
                        app.replay_paused = !app.replay_paused;
                    } else {
                        app.replay_speed = if (action == .toggle_fast_forward)
                            app.replay_speed.cycleFastForward()
                        else if (app.replay_speed == .half) .normal else .half;
                        app.menu.updateSpeed(true, app.replay_speed);
                    }
                    if (app.audio) |audio| audio.buffer.discardQueued();
                    app.core.windows.lock();
                    defer app.core.windows.unlock();
                    const label = if (app.replay_paused) "Paused" else if (ReplaySource.isMoviePath(app.replay_path.?)) "BK2 Replay" else "Replay";
                    try app.core.fmtTitle(app.window_id, "{s} · {s} · {s}", .{ app.replay_title, label, app.replay_speed.label() });
                },
                else => {},
            }
            return;
        }
        switch (action) {
            .retry_audio => unreachable,
            .close_window => {
                if (app.speedrun_panel.visible and objc.objc.msgSend(app.speedrun_panel.native.panel, "isKeyWindow", bool, .{})) {
                    app.speedrun_panel.close();
                } else if (app.achievement_panel.visible and objc.objc.msgSend(app.achievement_panel.native.panel, "isKeyWindow", bool, .{})) {
                    app.achievement_panel.close();
                } else app.core.exit();
            },
            .open_replay => if (Menu.chooseFile(.replay)) |path| {
                Players.launchWindow(app.core.io, app.core.allocator, path) catch |err| Menu.showError("Couldn’t open replay", path, err);
            },
            .export_backup, .restore_backup => app.manageBackup(action == .restore_backup) catch |err| Menu.showError("Couldn’t complete backup", "Zaza Backup", err),
            .netplay => app.linkSession(true) catch |err| Menu.showError("Netplay session", "Netplay", err),
            .link_session => app.linkSession(false) catch |err| Menu.showError("Local multiplayer session", "Local multiplayer", err),
            .preview_volume => {
                const audio = app.audio orelse return;
                const volume: u8 = @intCast(slot);
                if (app.pending_volume == volume) return;
                app.pending_volume = volume;
                audio.buffer.volume.store(volume, .monotonic);
                app.menu.updateVolume(volume);
            },
            .test_rumble => {
                const physical = app.gamepad.physical();
                app.rumble.attach(if (physical.apple) physical.device else null);
                const now = std.Io.Clock.awake.now(app.core.io).nanoseconds;
                objc.objc.msgSend(app.menu.rumble_item, "setEnabled:", void, .{app.rumble.capable});
                app.rumble.test_until = now + 250 * std.time.ns_per_ms;
                app.rumble.update(now, false);
            },
            .toggle_gyro_motion => {
                app.gyro_motion = !app.gyro_motion;
                if (!app.gyro_motion and !app.use_motion) app.motion.stop();
                app.menu.updateGyro(app.gyro_present, app.gyro_available, app.gyro_motion);
            },
            .scan_card => {
                const raw = try @import("card.zig").choose(app.core.io) orelse return;
                defer std.heap.page_allocator.free(raw);
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                const game = if (app.game) |*g| g else return;
                if (game.recording != null) return error.ScanDuringRecording;
                if (game.session.history.cursor != null) app.finishRewindLocked(game);
                try game.session.machine.scanCard(raw);
                game.session.clearHistory();
            },
            .battle_chip_gate, .progress_chip_gate, .beast_link_gate => {
                app.game_mutex.lockUncancelable(app.core.io);
                const active = if (app.game) |*game| game.session.machine else {
                    app.game_mutex.unlock(app.core.io);
                    return;
                };
                const generation = app.cartridge_generation;
                const current = active.machine.bus.serial.selection();
                const kind: @import("libzaza").BattleChipGate.Kind = switch (action) {
                    .beast_link_gate => .beastForRom(active.machine.bus.rom),
                    .progress_chip_gate => .progress,
                    .battle_chip_gate => .original,
                    else => unreachable,
                };
                app.game_mutex.unlock(app.core.io);
                const selected = Menu.chooseBattleChip(kind, current);
                if (std.meta.eql(selected, current)) return;
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                if (app.cartridge_generation != generation) return;
                const game = if (app.game) |*g| g else return;
                if (game.session.history.cursor != null) app.finishRewindLocked(game);
                game.session.machine.machine.bus.serial.selectGate(selected);
            },
            .toggle_tilt_pad => {
                if (app.tilt_rom == null) return;
                if (app.tilt_pad) |*panel| {
                    panel.close();
                    app.tilt_pad = null;
                    app.tilt_input.store(0, .release);
                } else app.tilt_pad = try TiltPad.open(app.player_window);
                app.menu.updateTilt(true, app.tilt_pad != null);
            },
            .preview_sunlight => {
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                const game = if (app.game) |*g| g else return;
                const solar = if (game.session.machine.machine.bus.solar) |*s| s else return;
                if (game.session.history.cursor != null) app.finishRewindLocked(game);
                const level: u8 = @intCast(slot);
                solar.level = level;
                if (game.recording) |*recording| recording.pending_sunlight = level;
                app.pending_sunlight = .{ .rom = game.session.rom_hash, .level = level };
                app.menu.updateSunlight(level);
            },
            .commit_sliders => {
                if (app.pending_sunlight) |pending| {
                    try Prefs.saveNumber(pending.rom, "sunlight", pending.level);
                    app.pending_sunlight = null;
                }
                const volume = app.pending_volume orelse return;
                app.pending_volume = null;
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                const rom = app.settingsRom();
                const settings = Settings.load(rom);
                defer app.applyAudioLocked(Settings.load(rom).playback(app.launch));
                try settings.storeEffective(.volume, rom, volume);
                app.launch.volume = null;
            },
            .toggle_meters => {
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                app.show_meters = !app.show_meters;
                app.menu.checkMeters(app.show_meters);
            },
            .achievements => app.achievements() catch |err| Menu.showError("Couldn’t update RetroAchievements", "RetroAchievements", err),
            .speedrun_timer => {
                const game = app.game orelse return;
                const title = if (std.mem.startsWith(u8, game.title, "Zaza — ")) game.title["Zaza — ".len..] else game.title;
                app.speedrun_panel.open(app.player_window, app.core.io, app.storage.root, game.session.rom_identity, title) catch |err| Menu.showError("Couldn’t open timer", "Speedrun Timer", err);
            },
            .speedrun_split => app.speedrun_panel.action(app.core.io, .split),
            .speedrun_reset => app.speedrun_panel.action(app.core.io, .reset),
            .speedrun_undo => app.speedrun_panel.action(app.core.io, .undo),
            .speedrun_skip => app.speedrun_panel.action(app.core.io, .skip),
            .speedrun_pause => app.speedrun_panel.action(app.core.io, .pause),
            .speedrun_retry => if (app.speedrun_panel.canRetry()) app.restartGame(true) catch |err| Menu.showError("Couldn’t restart the game", "Reset and Retry", err),
            .cheats => app.editCheats() catch |err| Menu.showError("Couldn’t save cheats", "Cheats", err),
            .import_mgba => app.importMgba() catch |err| Menu.showError("Couldn’t import the mGBA state", "Save state", err),
            .manage_states => app.manageStates() catch |err| Menu.showError("Couldn’t manage save states", "Save states", err),
            .save_state, .load_state, .delete_state => {
                const game = if (app.game) |*current| current else return;
                if (action == .delete_state and !Menu.confirmChange("Delete", slot)) return;
                const replace = action == .save_state and slot != 0 and game.session.states.occupied[slot];
                if (replace and !Menu.confirmChange("Replace", slot)) return;
                app.stateCommand(action, slot, replace) catch |err| Menu.showError("State operation failed", game.title, err);
            },
            .quit => app.core.exit(),
            .stop_game => {
                const mode: LibraryMode = if (slot == 1) .controller else .desktop;
                const stopped = app.stopGame(mode) catch |err| return Menu.showError("Couldn’t stop the game", "Current session", err);
                if (stopped and app.library_after_shutdown == null) app.openLibrary(mode);
            },
            .restart_game => app.restartGame(false) catch |err| Menu.showError("Couldn’t restart the game", "Current cartridge", err),
            .new_player => Players.launch(app.core.io, app.core.allocator) catch |err|
                Menu.showError("Couldn’t open a player window", "Zaza", err),
            .resume_last => app.resumeLast(false) catch |err| Menu.showError("Couldn’t resume the last session", LastSession.filename, err),
            .toggle_auto_resume => try app.menu.toggleAutoResume(),
            .toggle_pause, .toggle_fast_forward, .toggle_half_speed => {
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                const game = if (app.game) |*current| current else return;
                if (game.fault != null) return;
                if (action == .toggle_pause) {
                    game.togglePause();
                } else {
                    if (action == .toggle_half_speed and !game.session.allowAssist()) return;
                    game.session.speed = if (action == .toggle_fast_forward)
                        game.session.speed.cycleFastForward()
                    else if (game.session.speed == .half) .normal else .half;
                    game.speed_notice_until_ns = std.Io.Clock.awake.now(app.core.io).nanoseconds + std.time.ns_per_s;
                }
                app.menu.updateGameControls(true, game.paused, game.session.speed);
            },
            .advance_frame => {
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                const game = if (app.game) |*current| current else return;
                if (game.paused and game.session.history.cursor == null and game.session.allowAssist()) game.frames_to_advance +|= 1;
            },
            .default_rom_app => Menu.requestDefaultRomApp(),
            .settings, .audio_settings, .configure_input => {
                app.releaseController();
                defer app.releaseController();
                app.editSettingsPane(null, app.settingsRom(), if (app.game) |*g| g.title["Zaza — ".len..] else null, action) catch |err|
                    Menu.showError("Couldn’t save settings", "Settings", err);
            },
            .player_guide => Menu.openGuide(),
            .quick_menu => app.quickMenu() catch |err| Menu.showError("Couldn’t open the quick menu", "Quick Menu", err),
            .always_on_top => {
                app.always_on_top = !app.always_on_top;
                objc.objc.msgSend(app.player_window, "setLevel:", void, .{@as(isize, if (app.always_on_top) 3 else 0)});
                app.menu.checkWindowOptions(app.pause_unfocused, app.always_on_top);
            },
            .pause_unfocused => {
                try Prefs.saveNumber(null, "pause_unfocused", @intFromBool(!app.pause_unfocused));
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                app.pause_unfocused = !app.pause_unfocused;
                app.menu.checkWindowOptions(app.pause_unfocused, app.always_on_top);
            },
            .toggle_input => app.toggleRecording() catch |err| Menu.showError("Couldn’t record input", "Input recording", err),
            .toggle_fps => {
                _ = app.fps_enabled.fetchXor(1, .monotonic);
            },
            .toggle_channel, .toggle_mute, .graphics_preset => {
                app.game_mutex.lockUncancelable(app.core.io);
                defer app.game_mutex.unlock(app.core.io);
                const rom = app.settingsRom();
                const settings = Settings.load(rom);
                switch (action) {
                    .graphics_preset => {
                        var after = settings;
                        Settings.presets[slot].apply(&after);
                        var arena = std.heap.ArenaAllocator.init(app.core.allocator);
                        defer arena.deinit();
                        var changes: std.ArrayList(Prefs.Change) = .empty;
                        try settings.appendChanges(after, rom, arena.allocator(), &changes, &app.launch);
                        try Prefs.user.save(changes.items);
                    },
                    .toggle_channel => try settings.storeEffective(.muted_channels, rom, settings.effective(.muted_channels) ^ (@as(u8, 1) << @intCast(slot))),
                    .toggle_mute => {
                        try settings.storeEffective(.muted, rom, @intFromBool(!settings.playback(app.launch).muted));
                        app.launch.muted = null;
                    },
                    else => unreachable,
                }
                app.syncSettingsLocked();
            },
            .interface_size => {
                try @import("interface_size.zig").store(slot);
                app.menu.checkInterfaceSize();
            },
            .dock_icon => try app.menu.selectIcon(slot),
            .library => app.openLibrary(.desktop),
            .open_rom, .open_recent => {
                const path = if (action == .open_recent) app.menu.recentPath(slot) else Menu.chooseFile(.rom) orelse return;
                app.openCartridge(.{ .path = path }, .rom) catch |err| Menu.showError("Couldn’t open the ROM", path, err);
            },
            .apply_patch => {
                const path = Menu.chooseFile(.patch) orelse return;
                app.openCartridge(.{ .path = path }, .patch) catch |err| Menu.showError("Couldn’t apply the patch", path, err);
            },
            .toggle_movie => app.toggleMovie() catch |err| Menu.showError("Gameplay recording", "Gameplay movie", err),
            .save_diagnostic => app.saveDiagnostic() catch |err| Menu.showError("Couldn’t save gameplay diagnostics", "Diagnostic bundle", err),
            .save_processed_screenshot => app.saveProcessedScreenshot() catch |err|
                Menu.showError("Couldn’t save the processed screenshot", "Processed Screenshot.png", err),
            .save_screenshot => {
                var frame: video.Frame = undefined;
                const files = app.captureScreenshot(&frame) catch |err| {
                    Menu.showError("Couldn’t capture the screenshot", "Screenshot.png", err);
                    return;
                };
                const path = Menu.chooseCapturePath(.native) orelse return;
                screenshot.write(app.core.io, app.core.allocator, path, &frame, .replace) catch |err| {
                    Menu.showError("Couldn’t save the screenshot", path, err);
                    return;
                };
                files.rememberCapture(app.core.io, .screenshot, path);
            },
        }
    }

    fn editSettings(app: *App, host: ?*DialogHost, rom: ?[32]u8, title: ?[]const u8) !void {
        try app.editSettingsPane(host, rom, title, .settings);
    }

    fn editSettingsPane(app: *App, host: ?*DialogHost, rom: ?[32]u8, title: ?[]const u8, pane: Menu.Action) !void {
        defer {
            app.game_mutex.lockUncancelable(app.core.io);
            defer app.game_mutex.unlock(app.core.io);
            app.syncSettingsLocked();
        }
        try @import("windows/settings_window.zig").edit(host, app.core.allocator, rom, title, app.audio != null, pane == .audio_settings, pane == .configure_input, &app.launch, &app.config, &app.gamepad, app);
    }

    fn showGameDetails(app: *App, host: *DialogHost, entry: @import("../library/library.zig").Entry, rom: ?Source, patch: ?Source) !void {
        try GameDetails.show(app.core.allocator, app.core.io, host, app.storage.root, entry, rom, patch, app, App.editSettings);
    }

    fn toggleMovie(app: *App) !void {
        const io = app.core.io;
        app.game_mutex.lockUncancelable(io);
        const rom = app.settingsRom() orelse {
            app.game_mutex.unlock(io);
            return;
        };
        if (app.game.?.fault != null and app.game.?.movie == null) {
            app.game_mutex.unlock(io);
            return error.LoadStateFirst;
        }
        if (app.game.?.movie) |movie| {
            const game = &app.game.?;
            game.movie = null;
            game.movie_interrupted = false;
            app.menu.movieActive(false);
            app.game_mutex.unlock(io);
            const result = movie.stop();
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            if (app.game) |*current| {
                if (std.mem.eql(u8, &current.session.rom_hash, &rom)) current.video_indicator.set(if (result) .saved else |_| .failed);
            }
            return result;
        }
        app.game_mutex.unlock(io);
        const path = Menu.chooseCapturePath(.movie) orelse return;
        app.game_mutex.lockUncancelable(io);
        defer app.game_mutex.unlock(io);
        const game = if (app.game) |*g| g else return;
        if (game.fault != null or game.movie != null or !std.mem.eql(u8, &game.session.rom_hash, &rom)) return;
        errdefer game.video_indicator.set(.failed);
        game.movie = try Movie.start(io, app.core.allocator, path, game.files(app.storage));
        game.video_indicator.set(.active);
        app.menu.movieActive(true);
    }

    fn diagnosticContext(app: *App, game: *Game) Diagnostic.Context {
        const settings = Settings.load(game.session.rom_hash);
        return .{
            .fault = game.fault,
            .revision = @import("build_info").revision,
            .display = Replay.Display.from(settings),
            .audio = settings.playback(app.launch),
            .speed = game.session.speed.effective(app.fast_forward_key != null or app.controller_fast.load(.acquire), game.paused),
            .paused = game.paused,
        };
    }

    fn saveDiagnostic(app: *App) !void {
        const io = app.core.io;
        var scratch = std.heap.ArenaAllocator.init(app.core.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var manifest: Replay.Manifest = undefined;
        const snapshot = capture: {
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            const game = if (app.game) |*g| g else return error.NoCartridge;
            const context = app.diagnosticContext(game);
            manifest = .{
                .game = try a.dupe(u8, game.rom_name),
                .title = "Recent gameplay",
                .image = try std.fmt.allocPrint(a, "{x}", .{&game.session.rom_hash}),
                .source = try a.dupe(u8, &game.library_hash),
                .playable_sha1 = try a.dupe(u8, &game.playable_sha1),
                .base = if (game.base_sha1) |hex| try a.dupe(u8, &hex) else null,
                .display = context.display,
            };
            break :capture try Diagnostic.Snapshot.capture(a, &game.session.history, game.session.machine, game.session.cheats.active, context);
        };
        const path = Menu.chooseCapturePath(.diagnostic) orelse return;
        try Replay.writeBytes(a, io, path, manifest, snapshot.transcript, snapshot.state, snapshot.report);
        app.game_mutex.lockUncancelable(io);
        defer app.game_mutex.unlock(io);
        if (app.game) |*game| game.state_notice.show(.{ .kind = .diagnostic });
    }

    fn saveProcessedScreenshot(app: *App) !void {
        var frame: video.Frame = undefined;
        const viewport = blk: {
            app.core.windows.lockShared();
            defer app.core.windows.unlockShared();
            const window = app.core.windows.getValue(app.window_id);
            break :blk Viewport.fit(window.framebuffer_width, window.framebuffer_height, app.fractional_scaling.load(.monotonic));
        };
        const filter = app.filtering.load(.monotonic).atViewport(viewport.width, viewport.height);
        var affine: ?*video.AffineFrame = null;
        defer if (affine) |samples| app.core.allocator.destroy(samples);
        const io = app.core.io;
        const files = blk: {
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            const game = if (app.game) |*current| current else return error.NoCartridge;
            if (app.affine_2x.load(.monotonic) and filter != .mmpx and viewport.width >= 2 * video.width and viewport.height >= 2 * video.height) {
                // Copy the completed render snapshot before either buffer can be recycled.
                app.core.render_mu.lockUncancelable(io);
                defer app.core.render_mu.unlock(io);
                if (app.display_affine) |published| {
                    if (app.display_affine_generation == app.cartridge_generation and !game.refresh_frame) {
                        affine = try app.core.allocator.create(video.AffineFrame);
                        affine.?.* = published.*;
                        frame = app.frame;
                    }
                }
            }
            if (affine == null) try game.session.machine.snapshotFrame(&frame);
            break :blk game.files(app.storage);
        };
        const path = Menu.chooseCapturePath(.processed) orelse return;
        try ProcessedImage.write(app.core.allocator, io, path, &frame, affine, .{
            .width = viewport.width,
            .height = viewport.height,
            .filter = filter,
            .profile = app.display_profile.load(.monotonic),
            .pixel_grid = app.pixel_grid.load(.monotonic),
            .sharpness = app.sharpness.load(.monotonic),
        });
        files.rememberCapture(io, .screenshot, path);
    }

    fn captureScreenshot(app: *App, frame: *video.Frame) !GameFiles.Location {
        const io = app.core.io;
        app.game_mutex.lockUncancelable(io);
        defer app.game_mutex.unlock(io);
        const game = if (app.game) |*current| current else return error.NoCartridge;
        try game.session.machine.snapshotFrame(frame);
        return game.files(app.storage);
    }

    fn didLoadState(app: *App, game: *Game) void {
        game.session.noteAssist(.state_load);
        app.rumble_until.store(0, .release);
        app.syncSunlightLocked();
        game.fault = null;
        const was_rewinding = game.session.history.cursor != null;
        game.session.clearHistory();
        game.controller_rewind = false;
        if (was_rewinding) app.rewindTitle(game);
        game.rewind_strip = null;
        game.frames_to_advance = 0;
        if (app.audio) |audio| audio.buffer.discardQueued();
        game.refresh_frame = true;
    }

    fn achievements(app: *App) !void {
        const dialog = @import("windows/achievements.zig");
        const io = app.core.io;
        const generation = app.cartridge_generation;
        const signed_in = blk: {
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            const game = app.game orelse return;
            break :blk !game.session.needsLogin();
        };
        if (!signed_in) {
            const credentials = try dialog.prompt() orelse return;
            defer credentials.deinit();
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            if (app.cartridge_generation != generation or app.game == null) return error.CartridgeChanged;
            try dialog.signIn(app.game.?.session, io, credentials);
        }
        try app.achievement_panel.open(app.player_window);
    }

    fn editCheats(app: *App) !void {
        const core = app.core;
        const game = if (app.game) |*g| g else return;
        const identity = game.session.states.identity;
        // The modal can process Finder opens. The editor owns its draft before polling events.
        var edited = try @import("windows/cheat_window.zig").edit(core.allocator, game.title, game.session.cheats.entries, game.session.cheatGameId()) orelse return;
        errdefer edited.deinit();
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        if (app.game == null or !std.mem.eql(u8, &identity, &app.game.?.session.states.identity))
            return error.CartridgeChanged;
        if (game.fault != null) return error.LoadStateFirst;
        try game.session.replaceCheats(core.io, &edited);
        if (game.session.history.cursor != null) app.finishRewindLocked(game);
        game.session.clearHistory(); // Begin a new replayable interval under the edited cheats.
        if (game.recording) |*recording| recording.cheats_changed = true;
    }

    fn linkSession(app: *App, online: bool) !void {
        const io = app.core.io;
        app.game_mutex.lockUncancelable(io);
        if (app.managing_states) {
            app.game_mutex.unlock(io);
            return;
        }
        app.managing_states = true;
        app.game_mutex.unlock(io);
        defer {
            app.game_mutex.lockUncancelable(io);
            app.managing_states = false;
            app.bindings_changed = true;
            app.game_mutex.unlock(io);
        }
        try @import("windows/link_window.zig").open(app.core.allocator, io, app.storage.root, app.options, Settings.load(null).playback(app.launch), online, &app.gamepad);
    }

    fn manageStates(app: *App) !void {
        const Named = @import("../state/named_states.zig");
        const core = app.core;
        const identity = blk: {
            app.game_mutex.lockUncancelable(core.io);
            defer app.game_mutex.unlock(core.io);
            if (app.managing_states or app.game == null) return;
            app.managing_states = true;
            break :blk app.game.?.session.states.identity;
        };
        defer {
            app.game_mutex.lockUncancelable(core.io);
            app.managing_states = false;
            app.game_mutex.unlock(core.io);
        }
        while (true) {
            var arena = std.heap.ArenaAllocator.init(core.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            const game = if (app.game) |*current| current else return;
            if (!std.mem.eql(u8, &identity, &game.session.states.identity)) return;
            const entries = try Named.list(allocator, core.io, game.session.states);
            const choice = try @import("windows/state_manager.zig").choose(allocator, core.io, game.session.states, game.title, entries, game.fault != null) orelse return;
            app.game_mutex.lockUncancelable(core.io);
            defer app.game_mutex.unlock(core.io);
            if (app.game == null or !std.mem.eql(u8, &identity, &app.game.?.session.states.identity)) return;
            try game.session.validateChoice(entries, choice);
            if (game.fault != null and choice.action != .load and choice.action != .load_slot) return error.LoadStateFirst;
            if (choice.action == .load or choice.action == .load_slot) try game.stopRecording(core.io);
            try game.session.applyStateChoice(allocator, core.io, entries, choice);
            if (choice.action == .save_slot or choice.action == .delete_slot) app.menu.updateStates(game.session.states.occupied);
            switch (choice.action) {
                .load, .load_slot => {
                    app.didLoadState(game);
                    if (choice.action == .load_slot) game.state_notice.show(.{ .kind = .loaded, .slot = choice.row }) else game.state_notice.show(.{ .kind = .loaded });
                    return;
                },
                .save_slot => game.state_notice.show(.{ .kind = .saved, .slot = choice.row }),
                .delete_slot => game.state_notice.show(.{ .kind = .deleted, .slot = choice.row }),
                .create => game.state_notice.show(.{ .kind = .saved }),
                .delete => game.state_notice.show(.{ .kind = .deleted }),
                .rename => {},
            }
        }
    }

    fn importMgba(app: *App) !void {
        const core = app.core;
        const mgba = @import("../state/mgba_state.zig");
        const path = Menu.chooseFile(.mgba_state) orelse return;
        const data = try std.Io.Dir.cwd().readFileAlloc(core.io, path, core.allocator, .limited(mgba.max_file_size));
        defer core.allocator.free(data);
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        const game = if (app.game) |*g| g else return error.NoCartridge;
        if (!game.session.allowAssist()) return;
        const next = try mgba.decode(core.allocator, game.session.machine, data);
        defer core.allocator.destroy(next);
        try game.stopRecording(app.core.io);
        game.session.machine.* = next.*;
        if (game.session.achievements) |client| client.reset();
        app.didLoadState(game);
        game.state_notice.show(.{ .kind = .loaded });
    }

    fn stateCommand(app: *App, action: Menu.Action, slot: usize, replace: bool) !void {
        const core = app.core;
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        const game = &app.game.?;
        switch (action) {
            .save_state => {
                if (game.fault != null) return error.LoadStateFirst;
                try game.session.applyStateChoice(core.allocator, core.io, &.{}, .{ .action = .save_slot, .row = slot, .name = "", .replace = slot == 0 or replace });
                game.state_notice.show(.{ .kind = .saved, .slot = slot });
            },
            .load_state => {
                if (!game.session.allowAssist()) return;
                try game.stopRecording(app.core.io);
                try game.session.applyStateChoice(core.allocator, core.io, &.{}, .{ .action = .load_slot, .row = slot, .name = "" });
                app.didLoadState(game);
                game.state_notice.show(.{ .kind = .loaded, .slot = slot });
            },
            .delete_state => {
                try game.session.states.remove(core.io, slot);
                game.state_notice.show(.{ .kind = .deleted, .slot = slot });
            },
            else => unreachable,
        }
        app.menu.updateStates(game.session.states.occupied);
    }

    fn openCartridge(app: *App, source: Source, kind: Menu.FileKind) !void {
        const core = app.core;
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        const patch_base: ?Game.PatchBase = switch (kind) {
            .rom => null,
            .patch => if (app.game) |*current| .{
                .rom = current.session.machine.machine.bus.rom,
                .sources = current.cartridge_source.sources,
                .primary_hash = if (current.cartridge_source.sources.len > 1) current.library_hash else null,
            } else return error.NoCartridge,
        };
        try app.replaceCartridgeLocked(source, patch_base, app.options, null);
    }

    fn checkpoint(app: *App, game: *Game, reason: enum { stop, switch_game, quit }) !void {
        const meta: LastSession.Metadata = .{
            .cartridge = game.cartridge_source,
            .paused = game.paused,
            .stopped = reason == .stop,
            .speed = game.session.speed,
            .battery_digest = LastSession.batteryDigest(game.session.machine, if (game.session.save) |save| save.exists else false),
        };
        try LastSession.writeGame(app.core.allocator, app.core.io, app.storage.root, &game.library_hash, meta, game.session.states, game.session.machine, reason != .switch_game);
    }

    fn stopGame(app: *App, mode: LibraryMode) !bool {
        const core = app.core;
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        const game = if (app.game) |*g| g else return false;
        if (game.session.history.cursor != null) return error.RewindActive;
        try game.flush(core.io);
        if (game.fault == null) try app.checkpoint(game, .stop);
        try game.stopRecording(core.io);
        if (game.movie) |movie| {
            game.movie = null;
            game.movie_interrupted = false;
            app.menu.movieActive(false);
            try movie.stop();
        }
        app.flushPlaytimeLocked();
        app.achievement_panel.close();
        app.speedrun_panel.finishGame(app.core.io);
        const fade = Settings.load(game.session.rom_hash).effective(.power_off_fade) != 0 and
            app.window_visible.load(.acquire) and !core.graphics_failed.load(.acquire);
        app.idle_account = game.session.takeAccount(core.io);
        game.deinit(core.io);
        app.game = null;
        app.cartridge_generation +%= 1;
        app.releaseController();
        app.bindings_changed = true;
        app.clear_frame = !fade;
        app.rumble_until.store(0, .release);
        if (app.audio) |audio| audio.buffer.discardQueued();
        app.menu.updateStates(null);
        app.menu.updateGameControls(false, false, .normal);
        app.menu.enableResume(app.sessionAvailable());
        if (fade) {
            // Use the last presented image, including any run-ahead prediction.
            core.render_mu.lockUncancelable(core.io);
            defer core.render_mu.unlock(core.io);
            app.shutdown.start(&app.frame, std.Io.Clock.awake.now(core.io).nanoseconds);
            app.library_after_shutdown = mode;
        } else app.syncSettingsLocked();
        Players.publishTitle("Empty Player");
        core.windows.lock();
        defer core.windows.unlock();
        try core.fmtTitle(app.window_id, "Zaza — Open ROM (⌘O)", .{});
        return true;
    }

    fn restartGame(app: *App, retry: bool) !void {
        const game = if (app.game) |*g| g else return;
        var arena = std.heap.ArenaAllocator.init(app.core.allocator);
        defer arena.deinit();
        // The old cartridge arena is released when the replacement succeeds.
        const recipe = game.cartridge_source;
        const sources = recipe.sources;
        const last = sources.len - 1;
        const copy = try LastSession.Cartridge.capture(arena.allocator(), app.core.io, sources[0..last], sources[last], recipe.options);
        var reading: Source = undefined;
        try app.openRecipe(copy, null, &reading, retry);
    }

    fn resumeLast(app: *App, automatic: bool) !void {
        const core = app.core;
        var arena = std.heap.ArenaAllocator.init(core.allocator);
        defer arena.deinit();
        const session = try LastSession.read(arena.allocator(), core.io, app.storage.root);
        var reading: Source = undefined;
        if (automatic and session.meta.stopped) return;
        try app.openRecipe(session.meta.cartridge, session, &reading, false);
    }

    fn openRecipe(app: *App, saved: LastSession.Cartridge, session: ?LastSession, reading: *Source, retry: bool) !void {
        const core = app.core;
        const sources = saved.sources;
        const base = if (sources.len > 1) try saved.readPatchBase(core.allocator, core.io, reading) else null;
        defer if (base) |patched| core.allocator.free(patched.rom);
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        reading.* = sources[sources.len - 1];
        try app.replaceCartridgeLocked(reading.*, base, saved.options, session);
        if (retry) {
            app.fast_forward_key = null;
            app.rewind_key = null;
            app.speedrun_panel.didRetry(core.io);
        }
    }

    fn replaceCartridgeLocked(app: *App, source: Source, patch_base: ?Game.PatchBase, options: cartridge.Options, session: ?LastSession) !void {
        const core = app.core;
        const previous_save = if (app.game) |*current| previous: {
            try current.flush(core.io);
            break :previous current.session.save;
        } else null;
        const loaded = try Game.load(
            core.allocator,
            core.io,
            source,
            patch_base,
            options,
            app.audio,
            app.storage,
            app.config.rewind_seconds,
            previous_save,
            if (session == null) &Prefs.user else null,
        );
        var next = loaded.game;
        errdefer next.deinit(core.io);
        if (session) |saved| {
            const battery = loaded.reused_save orelse next.session.save;
            try saved.restore(core.allocator, next.session.states, next.session.machine, if (battery) |file| file.exists else false);
            next.paused = saved.meta.paused;
            next.session.speed = saved.meta.speed;
            next.refresh_frame = true;
        }
        if (app.game) |*current| {
            if (current.fault == null and current.session.history.cursor == null)
                try app.checkpoint(current, .switch_game);
        }
        {
            core.windows.lock();
            defer core.windows.unlock();
            try core.fmtTitle(app.window_id, "{s}", .{next.title});
        }
        if (app.game) |*current| {
            const had_input_recording = current.recording != null;
            try current.stopRecording(core.io);
            if (had_input_recording) next.input_indicator.set(.saved);
            if (current.movie) |movie| {
                current.movie = null;
                current.movie_interrupted = false;
                app.menu.movieActive(false);
                if (movie.stop()) {
                    next.video_indicator.set(.saved);
                } else |err| {
                    next.video_indicator.set(.failed);
                    std.log.err("finishing previous video recording: {s}", .{@errorName(err)});
                }
            }
        }
        if (loaded.reused_save) |battery| {
            // The active cartridge owns the lock until the replacement is ready.
            app.game.?.session.save = null;
            next.session.save = battery;
        }
        app.flushPlaytimeLocked();
        if (app.game) |*current| {
            if (!std.mem.eql(u8, &current.session.rom_hash, &next.session.rom_hash)) app.speedrun_panel.finishGame(app.core.io) else app.speedrun_panel.rebaseline(core.io);
            current.session.switchAchievements(core.io, next.session);
            if (next.session.achievements == null) app.achievement_panel.close();
            current.deinit(core.io);
        } else if (app.idle_account) |client| {
            app.idle_account = null;
            next.session.attachAccount(client);
        }
        app.cartridge_generation +%= 1;
        app.rumble_until.store(0, .release);
        app.library_after_shutdown = null;
        app.clear_frame = false;
        app.bindings_changed = true;
        app.game = next;
        next.session.bindRunMonitor(&app.speedrun_panel.monitor, session != null);
        if (next.paused) next.session.noteAssist(.emulator_pause);
        app.releaseController();
        Players.publishTitle(next.title["Zaza — ".len..]);
        next.indexGame(core.io, app.storage, next.session.states.identity);
        app.menu.movieActive(false);
        app.syncSettingsLocked();
        if (app.audio) |audio| audio.buffer.discardQueued();
        if (patch_base == null and source.member == null) app.menu.rememberRom(core.io, app.storage.root, source.path);
        LibraryPreferences.recordLaunch(core.io, &next.library_hash);
        app.menu.updateStates(next.session.states.occupied);
        app.menu.updateGameControls(true, next.paused, next.session.speed);
        // Explicit save options belong to the first successfully opened cartridge.
        app.options.save = .{};
    }

    fn toggleRecording(app: *App) !void {
        const core = app.core;
        app.game_mutex.lockUncancelable(core.io);
        defer app.game_mutex.unlock(core.io);
        const game = if (app.game) |*current| current else return;
        if (game.fault != null or game.session.history.cursor != null) return;
        errdefer game.input_indicator.set(.failed);
        if (game.recording != null) {
            try game.stopRecording(core.io);
        } else {
            const directory = try std.fmt.allocPrint(game.arena.allocator(), "{s}/{d}", .{
                app.storage.recordings, std.Io.Clock.real.now(core.io).nanoseconds,
            });
            if (game.session.clock_path != null) game.session.syncWallClock(core.io);
            game.recording = try Recording.start(core.allocator, core.io, directory, game.session.machine);
            game.recording.?.diagnostic = .{
                .context = app.diagnosticContext(game),
                .directory = directory,
                .first_log = @import("../cli/logging.zig").guestPosition(),
            };
            const id = game.recording.?.state_identity;
            if (!std.mem.eql(u8, &id, &game.session.states.identity)) game.indexGame(core.io, app.storage, id);
            if (game.session.machine.machine.bus.rtc) |*rtc| {
                if (rtc.host_driven) game.session.clearHistory();
                rtc.host_driven = false;
            }
            game.input_indicator.set(.active);
            std.log.info("recording session to {s}", .{directory});
        }
    }

    fn rewindTitle(app: *App, game: *Game) void {
        const core = app.core;
        core.windows.lock();
        defer core.windows.unlock();
        if (game.session.history.cursor) |cursor| {
            core.fmtTitle(app.window_id, "{s} · Rewind {d}/{d}", .{ game.title, cursor + 1, game.session.history.count + 1 }) catch {};
        } else {
            core.fmtTitle(app.window_id, "{s}", .{game.title}) catch {};
        }
    }

    fn startRewind(app: *App, key: mach.Core.KeyButtonID) !void {
        const io = app.core.io;
        app.game_mutex.lockUncancelable(io);
        defer app.game_mutex.unlock(io);
        const game = if (app.game) |*current| current else return;
        if (try app.beginRewindLocked(game, true)) app.rewind_key = key;
    }

    fn beginRewindLocked(app: *App, game: *Game, automatic: bool) !bool {
        const io = app.core.io;
        if (game.fault != null or !game.session.canRewind()) return false;
        try game.stopRecording(io);
        game.session.beginRewind(if (automatic) std.Io.Clock.awake.now(io).nanoseconds else null);
        game.frames_to_advance = 0;
        game.refresh_frame = true;
        if (app.audio) |audio| audio.buffer.discardQueued();
        app.rewindTitle(game);
        return true;
    }

    fn endRewind(app: *App) void {
        if (app.rewind_key == null) return;
        app.rewind_key = null;
        app.game_mutex.lockUncancelable(app.core.io);
        defer app.game_mutex.unlock(app.core.io);
        const game = if (app.game) |*current| current else return;
        if (game.session.history.cursor == null or game.controller_rewind) return;
        app.finishRewindLocked(game);
    }

    fn finishRewindLocked(app: *App, game: *Game) void {
        game.controller_rewind = false;
        game.session.finishRewind();
        app.syncSunlightLocked();
        game.rewind_strip = null;
        game.refresh_frame = true;
        app.rewindTitle(game);
    }

    fn browseRewind(app: *App, key: mach.Core.KeyButtonID) bool {
        if (app.rewind_key == null or (key != .left and key != .right)) return false;
        app.game_mutex.lockUncancelable(app.core.io);
        defer app.game_mutex.unlock(app.core.io);
        const game = if (app.game) |*current| current else return false;
        if (game.session.history.cursor == null or game.controller_rewind) return false;
        app.moveRewindLocked(game, if (key == .left) .older else .newer);
        return true;
    }

    fn moveRewindLocked(app: *App, game: *Game, direction: History.Direction) void {
        if (game.session.moveRewind(direction)) {
            game.refresh_frame = true;
            app.rewindTitle(game);
        }
    }

    fn clickRewind(app: *App, pos: mach.Core.Position) void {
        if (app.rewind_key == null) return;
        // Mach's macOS mouse-down event carries AppKit points measured from the bottom left.
        const window = blk: {
            app.core.windows.lockShared();
            defer app.core.windows.unlockShared();
            break :blk app.core.windows.getValue(app.window_id);
        };
        const viewport = Viewport.fit(window.framebuffer_width, window.framebuffer_height, app.fractional_scaling.load(.monotonic));
        const x = pos.x * window.pixel_density - viewport.x;
        const y = (@as(f64, @floatFromInt(window.height)) - pos.y) * window.pixel_density - viewport.y;
        if (x < 0 or y < 0 or x >= viewport.width or y >= viewport.height) return;
        app.game_mutex.lockUncancelable(app.core.io);
        defer app.game_mutex.unlock(app.core.io);
        const game = if (app.game) |*current| current else return;
        const strip = game.rewind_strip orelse return;
        const position = strip.hit(@intFromFloat(x * video.width / viewport.width), @intFromFloat(y * video.height / viewport.height)) orelse return;
        game.session.next_rewind_ns = null;
        if (game.session.history.select(game.session.machine, position)) {
            game.refresh_frame = true;
            app.rewindTitle(game);
        }
    }

    pub fn pollInput(app: *App, core: *mach.Core) void {
        const bindings, const idle, const generation = blk: {
            app.game_mutex.lockUncancelable(core.io);
            defer app.game_mutex.unlock(core.io);
            if (app.game) |*game| {
                game.session.pollAchievements(core.io);
            } else if (app.idle_account) |client| client.poll();
            if (app.bindings_changed) {
                app.keys = .{};
                app.bindings_changed = false;
            }
            const idle = if (core.graphics_failed.load(.acquire)) true else if (app.replay_path != null) app.replay_paused or app.replay_done else if (app.game) |*game|
                app.quick_open or (app.background and app.pause_unfocused and !app.speedrun_panel.monitor.enabled.load(.acquire)) or app.managing_states or game.fault != null or game.session.history.cursor != null or (game.paused and game.frames_to_advance == 0 and !game.refresh_frame)
            else
                app.library_after_shutdown == null;
            break :blk .{ app.bindings, idle, app.cartridge_generation };
        };
        // Native input and menu actions wake this wait. A bounded timeout also
        // services overlay expiry, controller rewind and background maintenance.
        if (idle) core.events_ready.waitTimeout(core.io, .{ .duration = .{
            .raw = .{ .nanoseconds = 100 * std.time.ns_per_ms },
            .clock = .awake,
        } }) catch {};
        var events = core.events(if (idle) .poll else .default);
        while (events.next()) |event| {
            switch (event) {
                .open, .resize, .display_scale_changed, .focus_gained => app.redraw_requested.store(true, .release),
                else => {},
            }
            if (app.replay_path != null) {
                switch (event) {
                    .close => core.exit(),
                    .key_press => |key| if (key.key == .space and !key.mods.super)
                        app.handleCommand(.toggle_pause, 0) catch |err| std.log.warn("pausing replay: {s}", .{@errorName(err)}),
                    else => {},
                }
                continue;
            }
            switch (event) {
                .close => core.exit(),
                .mouse_press => |mouse| if (mouse.button == .left) app.clickRewind(mouse.pos),
                .focus_gained => app.background = false,
                .focus_lost => {
                    app.background = true;
                    app.endRewind();
                    app.keys = .{};
                    app.fast_forward_key = null;
                },
                .key_repeat => |key| _ = app.browseRewind(key.key),
                .key_press => |key| {
                    if (app.browseRewind(key.key)) continue;
                    const speedrun = if (!key.mods.super and !key.mods.control and !key.mods.alt) bindings.speedrunAction(physicalKey(key.key)) else null;
                    if (shortcutAction(&app.config, key.key, key.mods)) |action| {
                        switch (action) {
                            .recordSession => app.toggleRecording() catch |err| {
                                std.log.err("session recording failed: {s}", .{@errorName(err)});
                            },
                            .rewind => app.startRewind(key.key) catch |err| std.log.err("rewind failed: {s}", .{@errorName(err)}),
                            .fastForward => app.fast_forward_key = key.key,
                            .quit => core.exit(),
                            .showFps => _ = app.fps_enabled.fetchXor(1, .monotonic),
                        }
                    } else if (speedrun) |control| {
                        app.enqueueSpeedrun(generation, control);
                    } else if (bindings.button(physicalKey(key.key))) |button| {
                        app.keys.buttons.press(button);
                    } else if (bindings.turboButton(physicalKey(key.key))) |button| {
                        app.keys.turbo_keys.press(button);
                    } else if (bindings.optional_keys[2] == physicalKey(key.key)) {
                        app.keys.cheat_held = true;
                        app.keys.cheat_pending = true;
                    } else if (!key.mods.super) {
                        if (key.key == .space and !key.mods.control and !key.mods.alt and !key.mods.shift) {
                            // A configured binding above takes precedence. Only AppKit updates the menu.
                            app.game_mutex.lockUncancelable(core.io);
                            defer app.game_mutex.unlock(core.io);
                            if (app.game) |*game| {
                                if (game.fault == null and game.session.history.cursor == null) {
                                    game.togglePause();
                                    app.pause_menu_dirty = true;
                                }
                            }
                        }
                        if (key.key == .left_bracket) app.keys.gyro_left = true;
                        if (key.key == .right_bracket) app.keys.gyro_right = true;
                    }
                },
                .key_release => |key| {
                    if (key.key == .left_bracket) app.keys.gyro_left = false;
                    if (key.key == .right_bracket) app.keys.gyro_right = false;
                    if (app.rewind_key == key.key) app.endRewind();
                    if (app.fast_forward_key == key.key) app.fast_forward_key = null;
                    if (bindings.button(physicalKey(key.key))) |button| app.keys.buttons.release(button);
                    if (bindings.turboButton(physicalKey(key.key))) |button| app.keys.turbo_keys.release(button);
                    if (bindings.optional_keys[2] == physicalKey(key.key)) app.keys.cheat_held = false;
                },
                else => {},
            }
        }
        if (core.outOfMemory()) {
            app.endRewind();
            app.keys = .{};
            app.fast_forward_key = null;
        }
    }

    fn affineCapture(app: *App, visible: bool) ?*video.AffineFrame {
        if (!visible or !app.affine_2x.load(.monotonic) or app.filtering.load(.monotonic) == .mmpx) return null;
        const buffers = app.affine_buffers orelse blk: {
            const pair = app.core.allocator.create([2]video.AffineFrame) catch return null;
            app.affine_buffers = pair;
            break :blk pair;
        };
        const out = &buffers[app.affine_write];
        out.rows = .initEmpty();
        return out;
    }

    pub fn emulate(app: *App, core: *mach.Core, io: std.Io) void {
        if (core.state.load(.acquire) != .running) return;
        const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
        const deadline_ns = app.next_frame_ns orelse now_ns;
        if (now_ns < deadline_ns) return;
        // Keep the cadence despite polling jitter, but avoid an unbounded backlog.
        app.next_frame_ns = @max(now_ns, deadline_ns + frame_period_ns);
        app.game_mutex.lockUncancelable(io);
        defer app.game_mutex.unlock(io);
        if (app.video_thread.worker) |worker| worker.bind();
        defer if (app.video_thread.worker) |worker| worker.unbind();
        var produced_audio = false;
        defer if (app.liveAudio()) |audio| audio.updateIdle(now_ns, produced_audio);
        if (core.graphics_failed.load(.acquire)) return;
        const visible = app.window_visible.load(.acquire);
        app.pending_period_ns = null;
        if (app.replay_path != null) {
            if (app.replay_paused or app.replay_done) return;
            const replay = if (app.replay) |*player| player else return;
            const speed = app.replay_speed;
            const period: i96 = if (speed == .half) 2 * frame_period_ns else frame_period_ns;
            app.next_frame_ns = @max(now_ns, deadline_ns + period);
            if (app.audio) |audio| audio.buffer.setSourceRate(speed.audioRate());
            const enhanced = app.affineCapture(visible);
            defer replay.machine.machine.affine_output = null;
            var advanced = false;
            for (0..speed.framesPerTick()) |index| {
                const live = if (speed.audioRate() == 0) null else app.liveAudio();
                replay.machine.setAudioCapture(if (live) |audio| &audio.capture else null);
                replay.machine.machine.affine_output = if (index + 1 == speed.framesPerTick()) enhanced else null;
                advanced = replay.next() catch |err| failed: {
                    if (app.audio) |audio| {
                        if (audio.capture.failure != null and audio.capture.failure.? == err) {
                            audio.buffer.discardQueued();
                            app.recovery_pending.store(true, .release);
                            // next() consumed the step and the core finished its frame.
                            replay.frame += 1;
                            break :failed true;
                        }
                    }
                    app.replay_done = true;
                    core.windows.lock();
                    defer core.windows.unlock();
                    core.fmtTitle(app.window_id, "Replay stopped · {s}", .{@errorName(err)}) catch {};
                    return;
                };
                if (!advanced) break;
            }
            app.pending_period_ns = period;
            if (app.liveAudio()) |audio| {
                produced_audio = audio.pcm.written().len != 0;
                audio.publish();
            }
            if (!advanced) {
                app.replay_done = true;
                core.windows.lock();
                defer core.windows.unlock();
                core.fmtTitle(app.window_id, "{s} · {s}", .{ app.replay_title, @as([]const u8, if (replay.hasEndpointDigest()) "Replay finished" else "BK2 playback finished") }) catch {};
            }
            if (!visible) {
                app.pending = null;
                app.skipped_snapshot = true;
                return;
            }
            var pixels: video.Frame = undefined;
            replay.machine.snapshotFrame(&pixels) catch {
                pixels = @splat(@splat(black));
            };
            app.pending_affine = advanced and enhanced != null and enhanced.?.rows.count() != 0;
            app.pending = pixels;
            return;
        }
        if (app.bindings_changed) app.keys = .{};
        app.pending_meters = null;
        if (app.audio) |audio| {
            audio.capture.peaks = if (app.show_meters) @splat(0) else null;
            if (app.show_meters and app.game != null)
                app.pending_meters = .{ .peaks = @splat(0), .muted = audio.capture.muted_channels };
        }
        app.pending_capture = .{};
        app.pending_state_notice = null;
        app.pending_achievement = null;
        if (app.library_after_shutdown != null) {
            app.pending = @as(video.Frame, undefined);
            app.shutdown.draw(&app.pending.?, now_ns);
            app.pending_affine = false;
            app.pending_speed_notice = null;
            return;
        }
        if (app.clear_frame) {
            app.pending = @splat(@splat(black));
            app.pending_affine = false;
            app.pending_speed_notice = null;
            app.clear_frame = false;
        }
        const game = if (app.game) |*current| current else return;
        if (game.session.achievements) |client| app.pending_achievement = client.overlay(now_ns);
        if (game.fault != null) {
            game.playtime.sample(now_ns, false);
            app.pending_state_notice = .{ .kind = .stopped };
            return;
        }
        if (app.quick_open or (app.background and app.pause_unfocused and !app.speedrun_panel.monitor.enabled.load(.acquire))) {
            game.session.noteAssist(.emulator_pause);
            game.playtime.sample(now_ns, false);
            return;
        }
        const counting = app.track_playtime and app.playtime_focused.load(.monotonic) and
            !app.managing_states and !game.paused and game.session.history.cursor == null;
        game.playtime.sample(now_ns, counting);
        if (game.controller_rewind) app.cancelControllerRewindLocked(game);
        if (app.managing_states) return;
        defer app.pending_capture = .{ .input = game.input_indicator.visible(now_ns), .video = game.video_indicator.visible(now_ns) };
        app.pending_state_notice = game.state_notice.visible(now_ns);
        app.pending_speed_notice = if (now_ns < game.speed_notice_until_ns) game.session.speed else null;
        const speed = game.session.speed.effective(app.fast_forward_key != null or app.controller_fast.load(.acquire), game.paused);
        if (speed == .half) app.next_frame_ns = @max(now_ns, deadline_ns + 2 * frame_period_ns);
        if (game.session.advanceRewind(now_ns)) {
            game.refresh_frame = true;
            app.rewindTitle(game);
        }
        if (game.refresh_frame) {
            game.refresh_frame = false;
            app.keys.discardPending();
            var restored: video.Frame = undefined;
            game.session.machine.snapshotFrame(&restored) catch {
                restored = @splat(@splat(black));
            };
            game.rewind_strip = game.session.history.drawStrip(&restored);
            app.pending_affine = false;
            app.pending = restored;
            return;
        }
        if (game.session.history.cursor != null) return;
        if (game.paused) {
            if (game.frames_to_advance == 0) return;
            game.frames_to_advance -= 1;
            game.session.noteAssist(.frame_advance);
        }
        if (game.first_frame) {
            app.keys = .{};
            game.first_frame = false;
        }
        const machine = game.session.machine;
        if (game.session.clock_path != null and game.recording == null) game.session.syncWallClock(io);
        if (!game.paused) app.pending_period_ns = if (speed == .half) 2 * frame_period_ns else frame_period_ns;
        const frames = speed.framesPerTick();
        if (speed != .normal) game.session.noteAssist(.speed);
        if (app.audio) |audio| audio.buffer.setSourceRate(speed.audioRate());

        defer machine.setAudioCapture(if (app.liveAudio()) |audio| &audio.capture else null);
        var next_frame: video.Frame = undefined;
        for (0..frames) |index| {
            var pcm_storage: [4096]u8 = undefined;
            var pcm: std.Io.Writer = .fixed(&pcm_storage);
            var capture: @import("libzaza").AudioCapture = .{
                .writer = &pcm,
                .muted_channels = if (app.audio) |audio| audio.capture.muted_channels else 0,
            };
            const live = if (speed != .fast) app.liveAudio() else null;
            const offset = if (live) |audio| audio.pcm.written().len else 0;
            if (live == null) machine.setAudioCapture(if (game.movie != null and !game.movie_interrupted) &capture else null);
            const pad: GameplayInput.Pad = @bitCast(app.controller_buttons.load(.acquire));
            if (app.keys.turboActive(pad)) game.session.noteAssist(.turbo);
            const buttons = app.keys.sample(pad);
            const cheat_button = app.keys.sampleCheatButton(pad);
            if (machine.machine.bus.gyro) |*gyro| {
                const rate: i8 = if (app.keys.gyro_left or app.keys.gyro_right)
                    @as(i8, @intFromBool(app.keys.gyro_right)) * 28 - @as(i8, @intFromBool(app.keys.gyro_left)) * 28
                else
                    app.gyro_input.load(.acquire);
                if (rate != gyro.rate) {
                    gyro.rate = rate;
                    if (game.recording) |*rec| rec.pending_gyro = rate;
                }
            }
            if (machine.machine.bus.tilt) |*tilt| {
                const axes: Axes = @bitCast(app.tilt_input.load(.acquire));
                if (tilt.input != axes) {
                    tilt.input = axes;
                    if (game.recording) |*rec| rec.pending_tilt = axes;
                }
            }
            const present = visible and index + 1 == frames;
            const predict = present and speed == .normal and !game.paused and game.session.run_ahead != null;
            if (predict) game.session.noteAssist(.run_ahead);
            const enhanced = app.affineCapture(present);
            machine.machine.affine_output = if (predict) null else enhanced;
            defer machine.machine.affine_output = null;
            const rumble_starts = if (machine.machine.bus.rumble) |r| r.starts else 0;
            game.session.runFrame(buttons, cheat_button) catch |err| {
                const sink = machine.machine.bus.audio.capture;
                if (sink == null or sink.?.failure == null or sink.?.failure.? != err) {
                    app.stopFaultedGame(game, err);
                    return;
                }
                // Capture failures are reported after the core completes the frame.
                if (live) |audio| {
                    audio.buffer.discardQueued();
                    app.recovery_pending.store(true, .release);
                }
                if (game.movie != null) {
                    game.movie_interrupted = true;
                    game.video_indicator.set(.failed);
                }
            };
            app.speedrun_panel.observe(io, machine, game.session.observation_epoch);
            if (machine.machine.bus.rumble) |r| {
                if (r.active() or r.starts != rumble_starts) app.rumble_until.store(@intCast(now_ns + 50 * std.time.ns_per_ms), .release);
            }
            const capture_movie = game.movie != null and !game.movie_interrupted;
            if (capture_movie or (present and !predict)) {
                machine.snapshotFrame(&next_frame) catch {
                    next_frame = @splat(@splat(black));
                };
            }
            if (capture_movie) {
                game.movie.?.submit(&next_frame, if (live) |audio| audio.pcm.written()[offset..] else pcm.buffered()) catch |err| {
                    game.movie_interrupted = true;
                    game.video_indicator.set(.failed);
                    std.log.err("video recording interrupted: {s}", .{@errorName(err)});
                };
            }
            if (game.recording) |*recording| {
                recording.frame(io, buttons, cheat_button, game.session.cheats.active, machine.machine.bus.serial.selection()) catch |err| {
                    std.log.err("recording input failed: {s}", .{@errorName(err)});
                    recording.close(io);
                    game.recording = null;
                    game.input_indicator.set(.failed);
                };
            }
            if (predict) {
                // Predict the next sample from held controls, including turbo's next phase.
                machine.machine.affine_output = enhanced; // The prediction copy renders the presentation frame.
                game.session.preview(app.keys, pad, &next_frame) catch {
                    if (enhanced) |buffer| buffer.rows = .initEmpty();
                    machine.snapshotFrame(&next_frame) catch {
                        next_frame = @splat(@splat(black));
                    };
                };
            }
            if (present) {
                app.pending_affine = enhanced != null and enhanced.?.rows.count() != 0;
                app.pending_affine_generation = app.cartridge_generation;
            }
        }
        if (app.liveAudio()) |audio| {
            if (app.pending_meters) |*meters| meters.peaks = audio.capture.peaks.?;
            produced_audio = audio.pcm.written().len != 0;
            audio.publish();
        }
        if (visible) {
            app.pending = next_frame;
        } else {
            app.pending = null;
            app.skipped_snapshot = true;
        }
    }

    fn liveAudio(app: *App) ?*Playback {
        const audio = app.audio orelse return null;
        return if (audio.capture.failure == null) audio else null;
    }

    fn finishFaultRecording(app: *App, game: *Game, recording: *Recording) !void {
        const before = try app.core.allocator.create(Machine);
        defer app.core.allocator.destroy(before);
        try Diagnostic.rebuildBeforeFault(&game.session.history, game.session.cheats.active, game.session.cheats.patches.image, before);
        try recording.finish(app.core.io, before);
    }

    fn stopFaultedGame(app: *App, game: *Game, err: anyerror) void {
        const pc = game.session.machine.instructionAddress();
        std.log.err("{s} stopped at 0x{x:0>8}: {s}", .{ game.title, pc, @errorName(err) });
        game.fault = .{ .reason = @errorName(err), .pc = pc, .cycles = game.session.machine.machine.elapsed_cycles, .input = game.session.history.sample(game.session.history.elapsed - 1).* };
        if (game.recording) |*recording| {
            defer {
                recording.close(app.core.io);
                game.recording = null;
            }
            if (app.finishFaultRecording(game, recording)) {
                game.input_indicator.set(.saved);
            } else |failure| {
                std.log.warn("finishing interrupted input recording: {s}", .{@errorName(failure)});
                game.input_indicator.set(.failed);
            }
        }
        if (app.audio) |audio| {
            audio.buffer.discardQueued();
            audio.pcm.clearRetainingCapacity();
            audio.capture.bytes = 0;
        }
        app.pending_state_notice = .{ .kind = .stopped };
        app.pending_period_ns = null;
        app.recovery_pending.store(true, .release);
    }

    pub fn publish(app: *App, core: *mach.Core, io: std.Io) !void {
        if (core.graphics_failed.load(.acquire)) return;
        const visible = app.window_visible.load(.acquire);
        // A game may have paused (or a replay ended) while minimized.
        if (visible and app.skipped_snapshot and app.pending == null) {
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            const machine = if (app.replay) |replay| replay.machine else if (app.game) |*game|
                if (game.fault == null) game.session.machine else null
            else
                null;
            if (machine) |m| {
                var pixels: video.Frame = undefined;
                m.snapshotFrame(&pixels) catch {
                    pixels = @splat(@splat(black));
                };
                app.pending_affine = false;
                app.pending = pixels;
            }
            app.skipped_snapshot = false;
        }
        if (app.pending != null) app.skipped_snapshot = false;
        const invalidated = app.redraw_requested.swap(false, .acq_rel);
        const show_fps = app.fps_enabled.load(.monotonic) != 0;
        const changed = invalidated or app.pending != null or app.display_fps != show_fps or
            app.display_period_ns != app.pending_period_ns or app.display_speed_notice != app.pending_speed_notice or
            !std.meta.eql(app.display_meters, app.pending_meters) or !std.meta.eql(app.display_capture, app.pending_capture) or
            !std.meta.eql(app.display_achievement, app.pending_achievement) or
            !std.meta.eql(app.display_state_notice, app.pending_state_notice);
        if (!app.redraw.needed(std.Io.Clock.awake.now(io).nanoseconds, visible, changed, show_fps and app.fps_needs_sample.load(.acquire))) return;
        const background = if (app.background_changed.swap(false, .acq_rel)) blk: {
            app.game_mutex.lockUncancelable(io);
            defer app.game_mutex.unlock(io);
            break :blk app.pending_background;
        } else null;
        try core.snapshotStart(io);
        defer core.snapshotEnd(io);
        if (background) |path| app.display_background = path;
        app.display_period_ns = app.pending_period_ns;
        app.display_meters = app.pending_meters;
        app.display_fps = show_fps;
        app.display_speed_notice = app.pending_speed_notice;
        app.display_capture = app.pending_capture;
        app.display_achievement = app.pending_achievement;
        app.display_state_notice = app.pending_state_notice;
        if (app.pending) |next_frame| {
            app.display_affine_generation = app.pending_affine_generation;
            app.display_affine = if (app.pending_affine) &app.affine_buffers.?[app.affine_write] else null;
            if (app.pending_affine) app.affine_write ^= 1;
            app.pending_affine = false;
            app.frame = next_frame;
            app.pending = null;
            app.frame_revision +%= 1;
        }
    }

    pub fn render(app: *App, core: *mach.Core, io: std.Io) void {
        app.drawFrame(core, io) catch |err| {
            if (!core.graphics_failed.swap(true, .acq_rel)) std.log.err("GPU frame failed: {s}", .{@errorName(err)});
        };
    }

    fn drawFrame(app: *App, core: *mach.Core, io: std.Io) !void {
        const window = core.windows.getValue(core.window);
        const device: *mach.Core.Metal.Device = @ptrCast(@alignCast(window.device));
        const queue: *mach.Core.Metal.Queue = @ptrCast(@alignCast(window.queue));
        const swap_chain: *mach.Core.Metal.SwapChain = @ptrCast(@alignCast(window.swap_chain));
        if (app.renderer == null) {
            app.renderer = try Renderer.init(window.device, window.framebuffer_format);
        }
        const renderer = &app.renderer.?;
        renderer.background.update(window, renderer.bind_layout, io, &app.display_background);
        const target = try swap_chain.getCurrentTextureView() orelse {
            app.redraw_requested.store(true, .release);
            return;
        };
        defer target.manager.release();
        const new_frame = renderer.uploaded_revision != app.frame_revision;
        const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
        if (app.reset_visible_fps.swap(false, .acq_rel)) renderer.fps = .{};
        renderer.fps.tick(now_ns, new_frame and app.frame_revision != 0);
        app.fps_needs_sample.store(renderer.fps.tenths != 0, .release);
        renderer.fps.observePacing(now_ns, app.frame_revision, if (app.display_fps) app.display_period_ns else null);
        const sharpness = app.sharpness.load(.monotonic);
        const viewport = Viewport.fit(window.framebuffer_width, window.framebuffer_height, app.fractional_scaling.load(.monotonic));
        const filter = app.filtering.load(.monotonic).atViewport(viewport.width, viewport.height);
        const want_affine = app.display_affine != null and app.affine_2x.load(.monotonic) and filter != .mmpx and
            viewport.width >= video.width * 2 and viewport.height >= video.height * 2;
        if (want_affine and renderer.affine_texture == null and !renderer.affine_unavailable) {
            renderer.affine_texture = @import("affine_texture.zig").init(window.device, renderer.bind_layout, core.allocator) catch |err| blk: {
                renderer.affine_unavailable = true;
                std.log.warn("2× affine texture unavailable: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        const use_affine = want_affine and renderer.affine_texture != null;
        if (new_frame or use_affine != renderer.uploaded_affine or sharpness != renderer.uploaded_sharpness or !std.meta.eql(renderer.uploaded_meters, app.display_meters) or renderer.uploaded_speed != app.display_speed_notice or renderer.overlay_enabled != app.display_fps or
            !std.meta.eql(renderer.uploaded_achievement, app.display_achievement) or
            !std.meta.eql(renderer.uploaded_capture, app.display_capture) or !std.meta.eql(renderer.uploaded_state_notice, app.display_state_notice) or (app.display_fps and (renderer.uploaded_fps != renderer.fps.tenths or renderer.uploaded_hitch != renderer.fps.hitch)))
        {
            try renderer.upload(queue, &app.frame, if (use_affine) app.display_affine else null, sharpness, app.display_fps, app.display_speed_notice, app.display_meters, app.display_state_notice, app.display_capture, app.display_achievement);
            if (renderer.mmpx) |*pass| pass.valid = false;
            renderer.uploaded_affine = use_affine;
            renderer.uploaded_sharpness = sharpness;
            renderer.uploaded_meters = app.display_meters;
            renderer.uploaded_speed = app.display_speed_notice;
            renderer.uploaded_capture = app.display_capture;
            renderer.uploaded_achievement = app.display_achievement;
            renderer.uploaded_state_notice = app.display_state_notice;
            renderer.uploaded_revision = app.frame_revision;
            renderer.overlay_enabled = app.display_fps;
            renderer.uploaded_fps = renderer.fps.tenths;
            renderer.uploaded_hitch = renderer.fps.hitch;
        }
        const encoder = try device.createCommandEncoder(&.{});
        defer encoder.manager.release();
        const group = if (filter == .mmpx) blk: {
            if (renderer.mmpx_unavailable) break :blk renderer.bind_group;
            if (renderer.mmpx == null) {
                renderer.mmpx = MmpxPass.init(window.device, renderer.texture, renderer.bind_layout) catch |err| {
                    renderer.mmpx_unavailable = true;
                    app.mmpx_warning_pending.store(true, .release);
                    std.log.warn("MMPX unavailable, using nearest filtering: {s}", .{@errorName(err)});
                    break :blk renderer.bind_group;
                };
            }
            break :blk try renderer.mmpx.?.prepare(encoder);
        } else if (use_affine) renderer.affine_texture.?.group else renderer.bind_group;
        const pass: *gpu.RenderPassEncoder = @ptrCast(try encoder.beginRenderPass(&gpu.RenderPassDescriptor.init(.{
            .color_attachments = &.{.{
                .view = @ptrCast(target),
                .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
                .load_op = .clear,
                .store_op = .store,
            }},
        })));
        defer pass.release();
        if (viewport.width > 0 and viewport.height > 0) {
            pass.setPipeline(renderer.pipeline);
            renderer.background.draw(pass, window, viewport);
            pass.setViewport(viewport.x, viewport.y, viewport.width, viewport.height, 0, 1);
            pass.setBindGroup(0, group, &.{});
            // Profile in bits 0–1, bicubic in bit 2, LCD grid strength in bits 3–4.
            const filter_bit: u32 = @intFromBool(filter == .bicubic);
            const grid = @import("../media/processed_screenshot.zig").gridStrength(viewport.width, viewport.height, app.pixel_grid.load(.monotonic));
            pass.draw(3, 1, 0, app.display_profile.load(.monotonic) | (filter_bit << 2) | (grid << 3));
        }
        pass.end();
        const command = try encoder.finish(&.{});
        try queue.submit(&.{command});
    }

    pub fn deinit(app: *App, io: std.Io) !void {
        app.speedrun_closing.store(true, .release);
        app.rumble.close();
        app.motion.stop();
        app.achievement_panel.close();
        app.speedrun_panel.finish(app.core.io);
        if (app.tilt_pad) |*panel| panel.close();
        objc.objc.msgSend(app.controller_timer, "invalidate", void, .{});
        defer Players.forgetTitle();
        app.gamepad.hid.stop();
        app.app_thread.join();
        app.video_thread.deinit();
        defer if (app.affine_buffers) |buffers| app.core.allocator.destroy(buffers);
        if (app.replay_arena) |*arena| arena.deinit();
        defer app.closeAudio();
        app.flushPlaytimeLocked();
        if (app.idle_account) |client| client.destroy();
        // Mach exits the process after this callback, so publish SRAM here.
        if (app.game) |*game| {
            game.stopRecording(io) catch |err|
                std.log.err("finishing session recording failed: {s}", .{@errorName(err)});
            defer {
                game.deinit(io);
                app.game = null;
            }
            try game.flush(io);
            if (game.fault == null) {
                app.checkpoint(game, .quit) catch |err| Menu.showError("Couldn’t save the last session", LastSession.filename, err);
            }
        }
        if (app.renderer) |renderer| {
            if (renderer.mmpx) |mmpx| mmpx.deinit();
            if (renderer.affine_texture) |texture| texture.deinit();
            renderer.background.deinit();
            renderer.bind_layout.release();
            renderer.bind_group.release();
            renderer.pipeline.release();
            renderer.texture.release();
        }
    }
};

const Viewport = @import("viewport.zig");

fn shortcutAction(config: *const Config, key: mach.Core.KeyButtonID, mods: mach.Core.KeyMods) ?Config.Action {
    return config.action(physicalKey(key), .{ .ctrl = mods.control, .shift = mods.shift, .alt = mods.alt, .meta = mods.super });
}

fn physicalKey(key: mach.Core.KeyButtonID) Config.Key {
    return switch (key) {
        inline else => |button| @field(Config.Key, @tagName(button)),
    };
}

const Renderer = struct {
    background: @import("background.zig") = .{},
    bind_layout: *gpu.BindGroupLayout,
    mmpx: ?MmpxPass = null,
    mmpx_unavailable: bool = false,
    affine_texture: ?@import("affine_texture.zig") = null,
    affine_unavailable: bool = false,
    uploaded_affine: bool = false,
    pipeline: *gpu.RenderPipeline,
    bind_group: *gpu.BindGroup,
    texture: *gpu.Texture,
    fps: Fps = .{},
    overlay_enabled: bool = false,
    uploaded_fps: ?u16 = null,
    uploaded_hitch: bool = false,
    uploaded_sharpness: u8 = 0,
    uploaded_revision: ?u64 = null,
    uploaded_meters: ?Fps.Meters = null,
    uploaded_speed: ?Config.Speed = null,
    uploaded_capture: Fps.Capture = .{},
    uploaded_achievement: ?Fps.Achievement = null,
    uploaded_state_notice: ?Fps.StateNotice = null,

    const size = gpu.Extent3D{ .width = video.width, .height = video.height };

    fn init(device: *gpu.Device, format: gpu.Texture.Format) !Renderer {
        const metal: *mach.Core.Metal.Device = @ptrCast(@alignCast(device));
        const texture = try metal.createTexture(&.{
            .size = size,
            .format = .rgba8_unorm,
            .usage = .{ .copy_dst = true, .texture_binding = true },
        });
        errdefer texture.manager.release();
        const view = try texture.createView(&.{});
        defer view.manager.release();
        const bind_layout = device.createBindGroupLayout(&gpu.BindGroupLayout.Descriptor.init(.{
            .entries = &.{gpu.BindGroupLayout.Entry.initTexture(
                0,
                .{ .fragment = true },
                .float,
                .dimension_2d,
                false,
            )},
        }));
        errdefer bind_layout.release();
        const bind_group = device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
            .layout = bind_layout,
            .entries = &.{gpu.BindGroup.Entry.initTextureView(0, @ptrCast(view))},
        }));
        errdefer bind_group.release();
        const layout = device.createPipelineLayout(&gpu.PipelineLayout.Descriptor.init(.{
            .bind_group_layouts = &.{bind_layout},
        }));
        defer layout.release();
        const shader = device.createShaderModuleWGSL("framebuffer.wgsl", @embedFile("framebuffer.wgsl"));
        defer shader.release();
        const fragment = gpu.FragmentState.init(.{
            .module = shader,
            .entry_point = "fragment_main",
            .targets = &.{.{ .format = format }},
        });
        const pipeline = try metal.createRenderPipeline(&.{
            .layout = layout,
            .vertex = .{ .module = shader, .entry_point = "vertex_main" },
            .fragment = &fragment,
        });
        return .{ .pipeline = @ptrCast(pipeline), .bind_layout = bind_layout, .bind_group = bind_group, .texture = @ptrCast(texture) };
    }

    fn upload(self: *const Renderer, queue: *mach.Core.Metal.Queue, pixels_rgb: *const video.Frame, enhanced: ?*const video.AffineFrame, sharpness: u8, show_fps: bool, speed: ?Config.Speed, meters: ?Fps.Meters, state_notice: ?Fps.StateNotice, capture: Fps.Capture, achievement: ?Fps.Achievement) !void {
        var pixels: [video.height][video.width][4]u8 = undefined;
        var sharpened: video.Frame = undefined;
        for (&pixels, Sharpness.apply(pixels_rgb, sharpness, &sharpened)) |*target_row, *source_row| {
            for (target_row, source_row) |*target, source| {
                target.* = .{ source.red, source.green, source.blue, if (enhanced != null) 0 else 255 };
            }
        }
        if (show_fps) self.fps.draw(&pixels);
        if (speed) |value| Fps.drawLabel(&pixels, value.label(), 3);
        if (state_notice) |notice| notice.draw(&pixels, if (speed != null) 11 else 2);
        if (meters) |levels| levels.draw(&pixels);
        capture.draw(&pixels, show_fps);
        if (achievement) |popup| popup.draw(&pixels, speed != null, state_notice != null, show_fps, capture);
        if (enhanced) |samples| return self.affine_texture.?.upload(queue, pixels_rgb, samples, &pixels);
        try queue.writeTexture(&.{ .texture = self.texture }, std.mem.asBytes(&pixels).ptr, @sizeOf(@TypeOf(pixels)), &.{
            .bytes_per_row = video.width * 4,
            .rows_per_image = video.height,
        }, &size);
    }
};
