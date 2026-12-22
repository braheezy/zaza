const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("KEYIRQ", "ZKYE", "00", 0);
pub export fn main() void {
    ui.start("Hold A for 1 second");
    const flags = ui.reg(u16, 0x4000202);
    const keys = ui.reg(u16, 0x4000130);
    const control = ui.reg(u16, 0x4000132);
    ui.reg(u16, 0x4000200).* = 0x1000;
    control.* = 0;
    while (keys.* & 1 == 0) {}
    flags.* = 0x3fff;
    control.* = 0x4001;
    while (flags.* & 0x1000 == 0) {}
    flags.* = 0x1000;
    const immediate = flags.*;
    var held = true;
    for (0..30) |_| {
        gba.display.naiveVSync();
        if (keys.* & 1 != 0) held = false;
    }
    const later = flags.*;
    control.* = 0;
    ui.line(2, "IF after ACK  {X:0>4}", .{immediate});
    ui.line(3, "IF 30 frames  {X:0>4}", .{later});
    ui.line(4, "{s}", .{if (held) "Held" else "Released early - retry"});
    if (!held) ui.finish();
    ui.line(5, "Release A. Results stay.", .{});
    ui.line(6, "START: sleep (blank screen)", .{});
    ui.line(7, "Wake L + R + Select", .{});
    while (keys.* & 1 == 0) {}
    // Require a fresh Start press and release before blanking the LCD.
    while (keys.* & 8 == 0) {}
    while (keys.* & 8 != 0) {}
    while (keys.* & 0x30c != 0x30c) {}
    gba.display.ctrl.force_blank = true;
    flags.* = 0x3fff;
    control.* = 0xc304;
    gba.bios.stop();
    const wake = flags.*;
    control.* = 0;
    gba.display.ctrl.force_blank = false;
    ui.line(9, "Awake IF {X:0>4}", .{wake});
    ui.finish();
}
