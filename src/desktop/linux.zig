const std = @import("std");
const mach = @import("mach");
const gba = @import("libzaza");
const cartridge = @import("../cartridge/cartridge.zig");
const Renderer = @import("linux_renderer.zig");
const Playback = @import("desktop_audio.zig");
const Bindings = @import("windows/keyboard_window.zig").Bindings;
const Modules = mach.Modules(.{ mach.Core, App });

fn openAudio(playback: *Playback, allocator: std.mem.Allocator, volume: u8) ?*Playback {
    playback.init(allocator, .{ .volume = volume }) catch |err| {
        std.log.warn("Playing without audio because the output failed to open ({s})", .{@errorName(err)});
        return null;
    };
    return playback;
}

pub fn play(init: std.process.Init, options: cartridge.Options, path: []const u8, volume: ?u8, audio_stats: bool) !void {
    const arena = init.arena.allocator();
    const rom = try cartridge.loadRom(init.io, arena, path);
    // Open the sound device while the main thread prepares the cartridge and save file.
    // Playback must stay at a stable address for the entire callback lifetime.
    var playback: Playback = undefined;
    var opening = if (volume != 0) init.io.async(openAudio, .{ &playback, init.gpa, volume orelse 30 }) else null;
    errdefer if (opening) |*task| {
        if (task.await(init.io)) |audio| audio.deinit();
    };
    const emu = try arena.create(gba.Emulator);
    try emu.init(rom, try options.emulatorOptions(init.io, arena));
    var storage = options.save;
    if (storage.path == null and (storage.kind orelse emu.saveMemory().kind) != .none) {
        const data = init.environ_map.get("XDG_DATA_HOME") orelse "";
        const base = if (std.fs.path.isAbsolute(data)) data else try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse return error.MissingHomeDirectory, ".local/share" });
        const dir = try std.fs.path.join(arena, &.{ base, "zaza", "saves" });
        try std.Io.Dir.cwd().createDirPath(init.io, dir);
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(rom, &digest, .{});
        storage.path = try std.fmt.allocPrint(arena, "{s}/{x}.sav", .{ dir, &digest });
    }
    var save = try storage.open(init.io, arena, emu.saveMemory());
    defer if (save) |s| s.close(init.io);
    var modules: Modules = undefined;
    try modules.init(arena, init.io);
    defer modules.deinit(arena);
    const app = &modules.mods.app;
    app.* = .{ .emu = emu, .title = try std.fmt.allocPrintSentinel(arena, "Zaza - {s}", .{std.fs.path.basename(path)}, 0) };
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
    if (app.failure) |err| return err;
}

const App = struct {
    pub const mach_module = .app;
    pub const mach_systems = .{ .main, .render };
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
        _ = try core.windows.new(.{ .title = app.title, .width = 960, .height = 640, .on_render = mod.id.render });
        defer if (app.renderer) |r| r.deinit();
        const bindings: Bindings = .{};
        var keys: gba.input.LiveKeys = .{};
        var pad: @import("linux_gamepad.zig").Listener = .{};
        pad.start() catch |err| std.log.warn("Gamepad unavailable ({s})", .{@errorName(err)});
        defer pad.close();
        var focused = true;
        // The first tick also creates the window and Vulkan pipeline. Allow one
        // extra frame of catch-up so audio can prime without a sleep between
        // the second and third frames. Keep normal stall recovery after that.
        var starting = app.audio != null;
        var deadline = std.Io.Clock.awake.now(io).nanoseconds;
        while (true) {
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
                        if (pressed) keys.press(button) else keys.release(button);
                    }
                },
                else => {},
            };
            const buttons = pad.sample();
            try app.emu.runFrame(keys.sample() | if (focused) buttons else 0);
            if (app.audio) |audio| audio.publish();
            try app.emu.snapshotFrame(&app.frame);
            try core.tick(cm, io);
            deadline += gba.frame_period_ns;
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            if (deadline > now) try io.sleep(.fromNanoseconds(deadline - now), .awake) else if (now - deadline > gba.frame_period_ns) {
                deadline = if (starting) now - gba.frame_period_ns else now;
            }
            starting = false;
        }
    }
    pub fn render(app: *App, core: *mach.Core) void {
        const window = core.windows.getValue(core.window);
        if (app.renderer == null) app.renderer = Renderer.init(window.device, window.framebuffer_format);
        app.renderer.?.draw(window, &app.frame);
    }
};
