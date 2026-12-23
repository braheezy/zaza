const std = @import("std");
const gba = @import("libzaza");
const Store = @import("states");
const s = @cImport({
    // TargetConditionals.h checks this compiler macro in the macOS SDK.
    if (@import("builtin").os.tag == .macos) @cDefine("__APPLE_CC__", "6000");
    @cInclude("SDL3/SDL.h");
});

const width = gba.video.width;
const height = gba.video.height;
const cwd = std.Io.Dir.cwd;

fn check(ok: bool) !void {
    if (!ok) {
        std.log.err("{s}", .{s.SDL_GetError()});
        return error.SDL;
    }
}

fn buttons(pad: ?*s.SDL_Gamepad, suppress_start: bool) gba.input.Buttons {
    const keys = s.SDL_GetKeyboardState(null);
    const Binding = struct { gba.input.Button, s.SDL_Scancode, s.SDL_GamepadButton };
    var mask: gba.input.Buttons = 0;
    for ([_]Binding{
        .{ .a, s.SDL_SCANCODE_X, s.SDL_GAMEPAD_BUTTON_EAST },
        .{ .b, s.SDL_SCANCODE_Z, s.SDL_GAMEPAD_BUTTON_SOUTH },
        .{ .start, s.SDL_SCANCODE_RETURN, s.SDL_GAMEPAD_BUTTON_START },
        .{ .select, s.SDL_SCANCODE_BACKSPACE, s.SDL_GAMEPAD_BUTTON_BACK },
        .{ .l, s.SDL_SCANCODE_A, s.SDL_GAMEPAD_BUTTON_LEFT_SHOULDER },
        .{ .r, s.SDL_SCANCODE_S, s.SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER },
        .{ .left, s.SDL_SCANCODE_LEFT, s.SDL_GAMEPAD_BUTTON_DPAD_LEFT },
        .{ .right, s.SDL_SCANCODE_RIGHT, s.SDL_GAMEPAD_BUTTON_DPAD_RIGHT },
        .{ .up, s.SDL_SCANCODE_UP, s.SDL_GAMEPAD_BUTTON_DPAD_UP },
        .{ .down, s.SDL_SCANCODE_DOWN, s.SDL_GAMEPAD_BUTTON_DPAD_DOWN },
    }) |binding| {
        const held = keys[binding[1]] and !(binding[0] == .start and suppress_start);
        if (held or (pad != null and s.SDL_GetGamepadButton(pad, binding[2])))
            mask |= binding[0].mask();
    }
    return mask;
}

fn flushBattery(io: std.Io, dir: std.Io.Dir, save: *gba.SaveMemory) !void {
    if (!save.dirty) return;
    var file = try dir.createFileAtomic(io, "battery.sav", .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, save.bytes());
    try file.file.sync(io);
    try file.replace(io);
    save.dirty = false;
}

const Action = enum { save, load };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return std.debug.print("Usage: zaza-sdl3 ROM.gba\n", .{});
    const rom = try cwd().readFileAlloc(io, args[1], arena, .limited(gba.max_rom_size));
    const emu = try arena.create(gba.Emulator);
    const now_seconds = @divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s);
    try emu.init(rom, .{ .rtc_start = @intCast(now_seconds) });
    const save = emu.saveMemory();
    const store = try Store.init(arena, io, ".zaza-sdl3", emu, save.kind);
    const dir = try cwd().createDirPathOpen(io, store.directory, .{});
    defer dir.close(io);
    if (dir.readFileAlloc(io, "battery.sav", arena, .limited(128 * 1024))) |data| {
        try save.load(data);
    } else |err| if (err != error.FileNotFound) return err;
    defer flushBattery(io, dir, save) catch |err| std.log.err("Battery save failed: {t}", .{err});

    try check(s.SDL_Init(s.SDL_INIT_VIDEO | s.SDL_INIT_GAMEPAD));
    defer s.SDL_Quit();
    var window: ?*s.SDL_Window = null;
    var renderer: ?*s.SDL_Renderer = null;
    try check(s.SDL_CreateWindowAndRenderer("Zaza", width * 3, height * 3, s.SDL_WINDOW_RESIZABLE, &window, &renderer));
    defer s.SDL_DestroyWindow(window);
    defer s.SDL_DestroyRenderer(renderer);
    try check(s.SDL_SetRenderLogicalPresentation(renderer, width, height, s.SDL_LOGICAL_PRESENTATION_LETTERBOX));
    const texture = s.SDL_CreateTexture(renderer, s.SDL_PIXELFORMAT_RGB24, s.SDL_TEXTUREACCESS_STREAMING, width, height) orelse return error.Texture;
    defer s.SDL_DestroyTexture(texture);
    try check(s.SDL_SetTextureScaleMode(texture, s.SDL_SCALEMODE_NEAREST));

    const spec = s.SDL_AudioSpec{ .format = s.SDL_AUDIO_S16LE, .channels = 2, .freq = gba.sample_rate };
    const audio = if (s.SDL_InitSubSystem(s.SDL_INIT_AUDIO))
        s.SDL_OpenAudioDeviceStream(s.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null)
    else
        null;
    defer if (audio != null) s.SDL_DestroyAudioStream(audio);
    if (audio != null) try check(s.SDL_ResumeAudioStreamDevice(audio)) else std.log.warn("No audio: {s}", .{s.SDL_GetError()});
    var pad: ?*s.SDL_Gamepad = null;
    defer if (pad != null) s.SDL_CloseGamepad(pad);

    var frame: gba.video.Frame = undefined;
    var paused = false;
    var muted = false;
    var prompt: ?Action = null;
    var name: std.ArrayList(u8) = .empty;
    var next = s.SDL_GetTicksNS();
    var last_save = next;
    var focused = true;
    var suppress_start = false;
    var redraw = true;
    while (true) {
        var step = false;
        var action: ?Action = null;
        var event: s.SDL_Event = undefined;
        while (s.SDL_PollEvent(&event)) switch (event.type) {
            s.SDL_EVENT_QUIT => return,
            s.SDL_EVENT_GAMEPAD_ADDED => if (pad == null) {
                pad = s.SDL_OpenGamepad(event.gdevice.which);
            },
            s.SDL_EVENT_GAMEPAD_REMOVED => if (pad != null and !s.SDL_GamepadConnected(pad)) {
                s.SDL_CloseGamepad(pad);
                pad = null;
            },
            s.SDL_EVENT_WINDOW_FOCUS_LOST => focused = false,
            s.SDL_EVENT_WINDOW_FOCUS_GAINED => focused = true,
            s.SDL_EVENT_WINDOW_EXPOSED => redraw = true,
            s.SDL_EVENT_TEXT_INPUT => if (prompt != null) {
                for (std.mem.span(event.text.text)) |c| {
                    if (name.items.len < 48 and (std.ascii.isAlphanumeric(c) or c == '-' or c == '_'))
                        try name.append(arena, c);
                }
            },
            s.SDL_EVENT_KEY_DOWN => {
                if (event.key.repeat) continue;
                const key = event.key.key;
                if (prompt != null) {
                    if (key == s.SDLK_BACKSPACE) _ = name.pop();
                    if (key == s.SDLK_RETURN and name.items.len != 0) action = prompt;
                    if (key == s.SDLK_ESCAPE or action != null) {
                        try check(s.SDL_StopTextInput(window));
                        prompt = null;
                        suppress_start = key == s.SDLK_RETURN;
                    }
                } else switch (key) {
                    s.SDLK_ESCAPE => return,
                    s.SDLK_SPACE => paused = !paused,
                    s.SDLK_PERIOD => {
                        paused = true;
                        step = true;
                    },
                    s.SDLK_M => muted = !muted,
                    s.SDLK_F11 => try check(s.SDL_SetWindowFullscreen(window, s.SDL_GetWindowFlags(window) & s.SDL_WINDOW_FULLSCREEN == 0)),
                    s.SDLK_F5, s.SDLK_F9 => {
                        name.clearRetainingCapacity();
                        action = if (key == s.SDLK_F5) .save else .load;
                    },
                    s.SDLK_F6, s.SDLK_F10 => {
                        name.clearRetainingCapacity();
                        prompt = if (key == s.SDLK_F6) .save else .load;
                        try check(s.SDL_StartTextInput(window));
                    },
                    else => {},
                }
                if (step or action != null) break;
            },
            else => {},
        };
        if (action) |op| {
            var buf: [80]u8 = undefined;
            const file = if (name.items.len == 0) "Quick.state" else try std.fmt.bufPrint(&buf, "named-{s}.state", .{name.items});
            const result = switch (op) {
                .save => store.writeState(dir, file, init.gpa, io, emu),
                .load => store.readState(dir, file, init.gpa, io, emu),
            };
            if (result) |_| {
                std.debug.print("{t} {s}\n", .{ op, file });
                redraw = true;
                if (audio != null) _ = s.SDL_ClearAudioStream(audio);
            } else |err| std.log.err("{t} {s}: {t}", .{ op, file, err });
        }

        const stopped = paused or !focused or prompt != null;
        const fast = !stopped and s.SDL_GetKeyboardState(null)[s.SDL_SCANCODE_TAB];
        var title_buf: [100]u8 = undefined;
        const title = if (prompt) |op|
            try std.fmt.bufPrintZ(&title_buf, "Zaza - {t}: {s}_", .{ op, name.items })
        else if (stopped)
            "Zaza - paused"
        else if (fast)
            "Zaza - fast"
        else
            "Zaza";
        if (!std.mem.eql(u8, std.mem.span(s.SDL_GetWindowTitle(window)), title))
            try check(s.SDL_SetWindowTitle(window, title));
        // SDL converts the native stereo stream to the device format.
        if (!stopped or step) {
            var pcm: [4096]u8 = undefined;
            var writer = std.Io.Writer.fixed(&pcm);
            var capture = gba.AudioCapture{ .writer = &writer };
            const audible = audio != null and !muted and !fast and !stopped;
            if (audible) emu.setAudioCapture(&capture);
            defer emu.setAudioCapture(null);
            // Confirming a name with Return should not press Start in-game.
            if (!s.SDL_GetKeyboardState(null)[s.SDL_SCANCODE_RETURN]) suppress_start = false;
            try emu.runFrame(buttons(pad, suppress_start));
            // Bound the queue to about 50 ms if the device falls behind.
            if (audible and s.SDL_GetAudioStreamQueued(audio) < gba.sample_rate * 4 / 20)
                try check(s.SDL_PutAudioStreamData(audio, &pcm, @intCast(capture.bytes)));
            redraw = true;
        }
        if (redraw) {
            try emu.snapshotFrame(&frame);
            try check(s.SDL_UpdateTexture(texture, null, &frame, @sizeOf(@TypeOf(frame[0]))));
            try check(s.SDL_RenderClear(renderer));
            try check(s.SDL_RenderTexture(renderer, texture, null, null));
            try check(s.SDL_RenderPresent(renderer));
            redraw = false;
        }
        const now = s.SDL_GetTicksNS();
        if (now - last_save >= std.time.ns_per_s) {
            try flushBattery(io, dir, save);
            last_save = now;
        }
        next += if (fast) gba.frame_period_ns / 4 else @as(u64, gba.frame_period_ns);
        if (next > now) s.SDL_DelayPrecise(next - now) else next = now;
    }
}
