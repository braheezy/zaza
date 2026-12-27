const gba = @import("gba");
const songs = @import("songs");
export var header linksection(".gbaheader") = gba.Header.init("ZAZASUNSET", "ZMSE", "00", 0);

const data align(2) = @embedFile("scene").*;
var music: gba.audio.Runtime(.{ .module_channels = 8, .mix_channels = 8 }) = .{};

fn vBlank(_: gba.interrupt.InterruptFlags) callconv(.c) void {
    gba.audio.vBlank();
}

export fn main() void {
    const words: [*]const u16 = @ptrCast(&data);
    const palette: [*]volatile u16 = @ptrFromInt(0x05000000);
    const colors: usize = words[0];
    const frames = words[1];
    for (0..colors) |i| palette[i] = words[2 + i];
    const screen: *volatile [240 * 160 / 2]u16 = @ptrFromInt(0x06000000);
    for (0..screen.len) |i| screen[i] = words[2 + colors + i];
    gba.display.ctrl.* = .initMode4(.{});
    gba.interrupt.init();
    music.init(&songs.soundbank) catch unreachable;
    gba.interrupt.isr_default_redirect = vBlank;
    gba.audio.playMusic(songs.sunset);

    // Mix every VBlank, update only the changed pixels every fifth refresh.
    while (true) {
        var cursor: usize = 2 + colors + screen.len;
        for (0..frames) |_| {
            for (0..5) |_| {
                gba.audio.frame();
                gba.bios.vblankIntrWait();
            }
            for (0..colors) |i| palette[i] = words[cursor + i];
            cursor += colors;
            while (words[cursor] != 0xffff) : (cursor += 2)
                screen[words[cursor]] = words[cursor + 1];
            cursor += 1;
        }
    }
}
