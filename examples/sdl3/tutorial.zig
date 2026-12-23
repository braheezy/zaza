const std = @import("std");
const gba = @import("libzaza");
const s = @cImport({
    // TargetConditionals.h in the macOS SDK checks this macro.
    if (@import("builtin").os.tag == .macos) @cDefine("__APPLE_CC__", "6000");
    @cInclude("SDL3/SDL.h");
});

fn check(ok: bool) !void {
    if (!ok) {
        std.log.err("{s}", .{s.SDL_GetError()});
        return error.SDL;
    }
}

fn buttons() gba.input.Buttons {
    const keys = s.SDL_GetKeyboardState(null);
    const Binding = struct { gba.input.Button, s.SDL_Scancode };
    var held: gba.input.Buttons = 0;
    for ([_]Binding{
        .{ .a, s.SDL_SCANCODE_X },
        .{ .b, s.SDL_SCANCODE_Z },
        .{ .l, s.SDL_SCANCODE_A },
        .{ .r, s.SDL_SCANCODE_S },
        .{ .start, s.SDL_SCANCODE_RETURN },
        .{ .select, s.SDL_SCANCODE_BACKSPACE },
        .{ .up, s.SDL_SCANCODE_UP },
        .{ .down, s.SDL_SCANCODE_DOWN },
        .{ .left, s.SDL_SCANCODE_LEFT },
        .{ .right, s.SDL_SCANCODE_RIGHT },
    }) |binding| {
        if (keys[binding[1]]) held |= binding[0].mask();
    }
    return held;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedRomPath;
    const cwd = std.Io.Dir.cwd();
    const rom = try cwd.readFileAlloc(io, args[1], arena, .limited(gba.max_rom_size));
    const emu = try arena.create(gba.Emulator);
    try emu.init(rom, .{});

    const states = gba.StateCodec.init(emu);
    const path = try std.fmt.allocPrint(arena, ".tutorial/{x}", .{&states.identity});
    const dir = try cwd.createDirPathOpen(io, path, .{});
    defer dir.close(io);
    var battery = try gba.BatteryFile.open(init.gpa, io, dir, "battery.sav", emu.saveMemory());
    defer battery.close(io);
    defer battery.flush(io) catch |err| std.log.err("Save failed: {t}", .{err});

    try check(s.SDL_Init(s.SDL_INIT_VIDEO | s.SDL_INIT_AUDIO));
    defer s.SDL_Quit();
    const w = gba.video.width;
    const h = gba.video.height;
    var window: ?*s.SDL_Window = null;
    var renderer: ?*s.SDL_Renderer = null;
    try check(s.SDL_CreateWindowAndRenderer("GBA", w * 3, h * 3, 0, &window, &renderer));
    defer s.SDL_DestroyWindow(window);
    defer s.SDL_DestroyRenderer(renderer);
    const texture = s.SDL_CreateTexture(renderer, s.SDL_PIXELFORMAT_RGB24, s.SDL_TEXTUREACCESS_STREAMING, w, h) orelse return error.Texture;
    defer s.SDL_DestroyTexture(texture);
    try check(s.SDL_SetTextureScaleMode(texture, s.SDL_SCALEMODE_NEAREST));

    const spec = s.SDL_AudioSpec{
        .format = s.SDL_AUDIO_S16LE,
        .channels = 2,
        .freq = gba.sample_rate,
    };
    const audio = s.SDL_OpenAudioDeviceStream(s.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null) orelse return error.Audio;
    defer s.SDL_DestroyAudioStream(audio);
    try check(s.SDL_ResumeAudioStreamDevice(audio));

    var pixels: gba.video.Frame = undefined;
    var buffer: gba.AudioBuffer = undefined;
    var next = s.SDL_GetTicksNS();
    var paused = false;
    while (true) {
        var event: s.SDL_Event = undefined;
        while (s.SDL_PollEvent(&event)) {
            if (event.type == s.SDL_EVENT_QUIT) return;
            if (event.type != s.SDL_EVENT_KEY_DOWN or event.key.repeat) continue;
            switch (event.key.key) {
                s.SDLK_ESCAPE => return,
                s.SDLK_SPACE => paused = !paused,
                s.SDLK_F5 => try states.writeFile(init.gpa, io, dir, "Quick.state", .replace),
                s.SDLK_F9 => {
                    states.readFile(init.gpa, io, dir, "Quick.state") catch |err| {
                        std.log.warn("Load failed: {t}", .{err});
                        continue;
                    };
                    try check(s.SDL_ClearAudioStream(audio));
                },
                else => {},
            }
        }

        if (!paused) {
            const pcm = try emu.runFrameWithAudio(buttons(), &buffer);
            if (pcm.len != 0 and s.SDL_GetAudioStreamQueued(audio) < gba.sample_rate * 4 / 20)
                try check(s.SDL_PutAudioStreamData(audio, pcm.ptr, @intCast(pcm.len)));
        }
        try emu.snapshotFrame(&pixels);
        try check(s.SDL_UpdateTexture(texture, null, &pixels, @sizeOf(@TypeOf(pixels[0]))));
        try check(s.SDL_RenderTexture(renderer, texture, null, null));
        try check(s.SDL_RenderPresent(renderer));

        next += gba.frame_period_ns;
        const now = s.SDL_GetTicksNS();
        if (next > now) s.SDL_DelayPrecise(next - now) else next = now;
    }
}
