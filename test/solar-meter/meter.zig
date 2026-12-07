// A fast visual probe of the same cartridge pins used by Boktai.
const gba = @import("gba");
export var header linksection(".gbaheader") = gba.Header.init("SOLARMETER", "U3IZ", "00", 0);

const data: *volatile u16 = @ptrFromInt(0x080000c4);
const direction: *volatile u16 = @ptrFromInt(0x080000c6);
const control: *volatile u16 = @ptrFromInt(0x080000c8);

fn measure() u32 {
    data.* = 2;
    data.* = 0;
    var clocks: u32 = 0;
    while (clocks < 255 and data.* & 8 == 0) : (clocks += 1) {
        data.* = 1;
        data.* = 0;
    }
    return clocks;
}

pub export fn main() void {
    gba.display.ctrl.* = .initMode3(.{});
    const screen = gba.display.getMode3Surface().draw();
    screen.fill(.rgb(2, 4, 7));
    screen.text("Solar meter", .init(.white), .{ .x = 20, .y = 34 });
    screen.text("Shade", .init(.white), .{ .x = 20, .y = 98 });
    screen.text("Full sun", .init(.white), .{ .x = 166, .y = 98 });
    direction.* = 7;
    control.* = 1;
    gba.interrupt.master.enable = true;
    gba.interrupt.enable.vblank = true;
    gba.display.status.vblank_interrupt = true;
    var last: ?u32 = null;
    while (true) {
        gba.bios.vblankIntrWait();
        const clocks = measure();
        if (last == clocks) continue;
        last = clocks;
        const width = (233 -| @max(clocks, 50)) * 200 / 183;
        screen.fillRect(20, 68, 200, 20, .rgb(6, 8, 11));
        if (width > 0) screen.fillRect(20, 68, width, 20, .rgb(31, 23, 5));
    }
}
