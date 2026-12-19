const std = @import("std");
const mach = @import("mach");
const gba = @import("libzaza");
const cartridge = @import("../cartridge/cartridge.zig");
const Renderer = @import("linux_renderer.zig");
const Playback = @import("desktop_audio.zig");
const Keyboard = @import("windows/keyboard_window.zig");
const Prefs = @import("preferences.zig");
const Settings = @import("scoped_settings.zig");
const Library = @import("../library/linux_library.zig");
const Menu = @import("linux_settings.zig");
const AudioSettings = @import("audio_settings.zig");
const Store = @import("../state/state_file.zig");
const Cheats = @import("../cheats/cheats.zig");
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
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &digest, .{});
    const settings = Settings.load(digest);
    // Open the sound device while the main thread prepares the cartridge and save file.
    // Playback must stay at a stable address for the entire callback lifetime.
    var playback: Playback = undefined;
    var opening = if (volume != 0) init.io.async(openAudio, .{ &playback, init.gpa, settings.playback(.fromFlag(volume)) }) else null;
    errdefer if (opening) |*task| {
        if (task.await(init.io)) |audio| audio.deinit();
    };
    const emu = try arena.create(gba.Emulator);
    const boot = try options.emulatorOptions(init.io, arena);
    try emu.init(rom, boot);
    var storage = options.save;
    if (storage.path == null and (storage.kind orelse emu.saveMemory().kind) != .none) {
        const dir = try std.fs.path.join(arena, &.{ root, "saves" });
        try std.Io.Dir.cwd().createDirPath(init.io, dir);
        storage.path = try std.fmt.allocPrint(arena, "{s}/{x}.sav", .{ dir, &digest });
    }
    var save = try storage.open(init.io, arena, emu.saveMemory());
    defer if (save) |s| s.close(init.io);
    const states = try Store.init(arena, init.io, try std.fs.path.join(arena, &.{ root, "states" }), emu, emu.saveMemory().kind);
    const cheat_path = try std.fmt.allocPrint(arena, "{s}/cheats/{x}.json", .{ root, &digest });
    var cheats = if (std.Io.Dir.cwd().access(init.io, cheat_path, .{})) |_| try loadCheats(init.io, rom, cheat_path) else |err| switch (err) {
        error.FileNotFound => Cheats.empty(std.heap.page_allocator),
        else => return err,
    };
    defer cheats.deinit();
    try cheats.patches.rebuild(cheats.arena.allocator(), rom, cheats.active);
    var modules: Modules = undefined;
    try modules.init(arena, init.io);
    defer modules.deinit(arena);
    const app = &modules.mods.app;
    app.* = .{
        .run_ahead = if (settings.effective(.run_ahead) == 1) try arena.create(gba.Emulator) else null,
        .boot = boot,
        .rom = rom,
        .states = states,
        .cheats = &cheats,
        .cheat_path = cheat_path,
        .settings = settings,
        .digest = digest,
        .emu = emu,
        .title = try std.fmt.allocPrintSentinel(arena, "Zaza - {s}", .{std.fs.path.basename(path)}, 0),
    };
    if (opening) |*task| {
        app.audio = task.await(init.io);
        opening = null;
        if (app.audio) |audio| emu.setAudioCapture(&audio.capture);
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
    if (save) |*s| try s.flush(init.io, emu.saveMemory());
    if (game.hash.len == 40 and Prefs.user.trackPlaytime()) try app.playtime.flush(init.io, root, game.hash[0..40]);
    if (app.failure) |err| return err;
    return app.back;
}

fn loadCheats(io: std.Io, rom: []const u8, path: []const u8) !Cheats {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const catalog = try @import("../library/catalog.zig").open(io);
    defer catalog.close();
    var hash: [40]u8 = undefined;
    const available = try catalog.available(pool.allocator(), @import("../library/library.zig").fingerprint(rom, &hash));
    return Cheats.open(std.heap.page_allocator, io, path, .fromRom(rom), available);
}

const Command = enum { menu, cancel, toggle_pause, save_state, load_state, states, cheats, toggle_mute, library, restart_game, stop_game };
const App = struct {
    pub const mach_module = .app;
    pub const mach_systems = .{ .main, .render };
    back: bool = false,
    playtime: Playtime.Timer = .{},
    run_ahead: ?*gba.Emulator,
    boot: gba.Options,
    rom: []const u8,
    states: Store,
    cheats: *Cheats,
    cheat_path: []const u8,
    paused: bool = false,
    digest: [32]u8,
    settings: Settings,
    emu: *gba.Emulator,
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
        _ = try core.windows.new(.{ .title = app.title, .vsync_mode = if (app.settings.effective(.vsync) == 1) .triple else .none_max_throughput, .width = 960, .height = 640, .on_render = mod.id.render });
        defer if (app.renderer) |r| r.deinit();
        const bindings = Keyboard.effective(app.digest);
        var keys: GameplayInput = .{};
        var pad: @import("linux_gamepad.zig").Listener = .{};
        pad.start() catch |err| std.log.warn("Gamepad unavailable ({s})", .{@errorName(err)});
        defer pad.close();
        LinuxWeb.gamepad = &pad;
        defer LinuxWeb.gamepad = null;
        var focused = true;
        // The first tick also creates the window and Vulkan pipeline. Allow one
        // extra frame of catch-up so audio can prime without a sleep between
        // the second and third frames. Keep normal stall recovery after that.
        var starting = app.audio != null;
        var deadline = std.Io.Clock.awake.now(io).nanoseconds;
        while (true) {
            var cmd: ?Command = null;
            var step = false;
            var events = core.events(.poll);
            while (events.next()) |event| switch (event) {
                .close => return,
                .focus_gained => focused = true,
                .focus_lost => {
                    focused = false;
                    keys = .{};
                },
                .key_press, .key_release => |key| {
                    const pressed = event == .key_press;
                    if (pressed and key.key == .escape) return;
                    const physical: @import("desktop_config.zig").Key = switch (key.key) {
                        inline else => |k| @field(@import("desktop_config.zig").Key, @tagName(k)),
                    };
                    if (bindings.button(physical)) |button| {
                        if (pressed) keys.buttons.press(button) else keys.buttons.release(button);
                    } else if (bindings.turboButton(physical)) |button| {
                        if (pressed) keys.turbo_keys.press(button) else keys.turbo_keys.release(button);
                    } else if (bindings.optional_keys[2] == physical) {
                        keys.cheat_held = pressed;
                        if (pressed) keys.cheat_pending = true;
                    } else if (pressed) switch (physical) {
                        .f1 => cmd = .menu,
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
            const controller: GameplayInput.Pad = .{ .buttons = if (focused) pad.sample() else 0 };
            if (!app.paused or step) {
                try Cheats.Operation.runFrame(app.cheats.active, app.cheats.patches.image, app.emu, keys.sample(controller), keys.sampleCheatButton(controller));
                if (app.audio) |audio| audio.publish();
            }
            if (!app.paused and app.run_ahead != null) {
                var predicted = keys;
                @import("run_ahead.zig").preview(app.run_ahead.?, app.emu, app.cheats.active, app.cheats.patches.image, predicted.sample(controller), predicted.sampleCheatButton(controller), &app.frame) catch {
                    try app.emu.snapshotFrame(&app.frame);
                };
            } else try app.emu.snapshotFrame(&app.frame);
            try core.tick(cm, io);
            app.playtime.sample(std.Io.Clock.awake.now(io).nanoseconds, focused and !app.paused);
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
                if (app.states.occupied[0]) @as([]const u8, "") else "disabled",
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
            .save_state => try app.states.save(a, io, 0, app.emu),
            .load_state => try app.states.load(a, io, 0, app.emu),
            .toggle_mute => if (app.audio) |audio| {
                audio.buffer.muted.store(!muted, .monotonic);
            } else return error.AudioDisabledAtLaunch,
            .states => try app.manageStates(io),
            .cheats => {
                var original = try loadCheats(io, app.rom, app.cheat_path);
                defer original.deinit();
                var edited = try @import("windows/cheat_window.zig").edit(a, app.title, original.entries, .fromRom(app.rom)) orelse return false;
                errdefer edited.deinit();
                try edited.patches.rebuild(edited.arena.allocator(), app.rom, edited.active);
                try edited.save(io, app.cheat_path);
                app.cheats.deinit();
                app.cheats.* = edited;
            },
            .library, .stop_game => {
                app.back = choice == .library;
                return true;
            },
            .restart_game => {
                const battery = try a.create(gba.SaveMemory);
                defer a.destroy(battery);
                battery.* = app.emu.saveMemory().*;
                try app.emu.init(app.rom, app.boot);
                app.emu.saveMemory().* = battery.*;
                if (app.audio) |audio| app.emu.setAudioCapture(&audio.capture);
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
            const entries = try Named.list(a, io, app.states);
            const choice = try @import("windows/state_manager.zig").choose(a, io, app.states, app.title, entries, false) orelse return;
            if (choice.action != .create and choice.row >= entries.len) return error.InvalidStateSelection;
            switch (choice.action) {
                .create => try Named.create(a, io, app.states, app.emu, choice.name),
                .rename => try Named.rename(a, io, app.states, entries[choice.row], choice.name),
                .delete => try Named.remove(a, io, app.states, entries[choice.row]),
                .load => return Named.load(a, io, app.states, entries[choice.row], app.emu),
                .load_slot => return error.InvalidStateSelection,
            }
        }
    }
    pub fn render(app: *App, core: *mach.Core) void {
        const window = core.windows.getValue(core.window);
        if (app.renderer == null) app.renderer = Renderer.init(window.device, window.framebuffer_format);
        app.renderer.?.draw(window, &app.frame, app.settings.effective(.scaling) != 0);
    }
};
