// Roll a marble through three lanterns using the cartridge accelerometer.
const std = @import("std");
const gba = @import("gba");
export var header linksection(".gbaheader") = gba.Header.init("TILTGARDEN", "KYGZ", "00", 0);

fn reg(comptime offset: u32) *volatile u8 {
    return @ptrFromInt(0x0e008000 + offset);
}

fn sample() [2]i32 {
    reg(0).* = 0x55;
    reg(0x100).* = 0xaa;
    const high = reg(0x300).*;
    if (high & 0x80 == 0) return .{ 0, 0 };
    const x = @as(i32, high & 15) * 256 + reg(0x200).*;
    const y = @as(i32, reg(0x500).* & 15) * 256 + reg(0x400).*;
    return .{ 0x3a0 - x, 0x3a0 - y };
}

pub export fn main() void {
    const waitcnt: *volatile u16 = @ptrFromInt(0x04000204);
    waitcnt.* = (waitcnt.* & ~@as(u16, 3 << 11)) | (1 << 11);
    gba.display.ctrl.* = .initMode3(.{});
    const draw = gba.display.getMode3Surface().draw();
    const moss = gba.ColorRgb555.rgb(4, 11, 9);
    const lantern = gba.ColorRgb555.rgb(31, 23, 8);
    const targets = [_][2]u32{ .{ 181, 80 }, .{ 62, 119 }, .{ 119, 47 } };
    draw.fill(.rgb(2, 5, 5));
    draw.text("Tilt Garden", .init(.white), .{ .x = 11, .y = 5 });
    draw.text("Roll to the lanterns   A: reset", .init(.white), .{ .x = 11, .y = 141 });
    draw.fillRect(9, 29, 222, 105, moss);
    gba.interrupt.master.enable = true;
    gba.interrupt.enable.vblank = true;
    gba.display.status.vblank_interrupt = true;
    const keys: *volatile u16 = @ptrFromInt(0x04000130);
    var pos = [2]i32{ 120 * 256, 80 * 256 };
    var speed = [2]i32{ 0, 0 };
    var target: usize = 0;
    while (true) {
        gba.bios.vblankIntrWait();
        draw.fillRect(@intCast(@divTrunc(pos[0], 256) - 3), @intCast(@divTrunc(pos[1], 256) - 3), 7, 7, moss);
        const acceleration = sample();
        if (keys.* & 1 == 0) {
            pos = .{ 120 * 256, 80 * 256 };
            speed = .{ 0, 0 };
            target = 0;
            draw.fillRect(9, 29, 222, 105, moss);
        } else for (0..2) |i| {
            speed[i] = @divTrunc(speed[i] * 7 + acceleration[i] * 4, 8);
            pos[i] = std.math.clamp(pos[i] + speed[i], if (i == 0) @as(i32, 13 * 256) else 33 * 256, if (i == 0) @as(i32, 226 * 256) else 129 * 256);
        }
        const x: u32 = @intCast(@divTrunc(pos[0], 256));
        const y: u32 = @intCast(@divTrunc(pos[1], 256));
        if (target < targets.len) {
            const goal = targets[target];
            draw.fillRect(goal[0] - 4, goal[1] - 4, 9, 9, lantern);
            if (x + 6 >= goal[0] and x <= goal[0] + 6 and y + 6 >= goal[1] and y <= goal[1] + 6) {
                draw.fillRect(goal[0] - 4, goal[1] - 4, 9, 9, moss);
                target += 1;
            }
        } else draw.text("Garden lit!", .init(lantern), .{ .x = 83, .y = 57 });
        draw.fillRect(x - 3, y - 2, 7, 5, .white);
        draw.fillRect(x - 2, y - 3, 5, 7, .white);
    }
}
