const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("DESWEEP", "ZSWP", "00", 0);

const Result = extern struct {
    early: u32,
    lr: u32,
    saved: u32,
    status: u32,
};
extern const samples: [514][261]u16;
extern fn measureBranch(address: usize, flags: u32, result: *Result) void;

pub export fn main() void {
    ui.start("DE SWEEP 1    AUTO");
    const screen = gba.display.getMode3Surface().draw();
    var controls: u32 = 0;
    var matches: u32 = 0;
    var failures: u32 = 0;
    var early: u32 = 0;
    var flags_ok: u32 = 0;
    for (&samples, 0..) |*slot, i| {
        const address = @intFromPtr(&slot[128]);
        screen.fillRect(0, 19, 240, 15, .black);
        ui.line(1, "RUN {X:0>4} +{d} NZCV", .{ slot[128], address & 2 });
        for (0..16) |n| {
            const flags = @as(u32, @intCast(n)) << 28;
            screen.fillRect(110, 19, 10, 15, .black);
            screen.text("0123456789ABCDEF"[n..][0..1], .init(.white), .{ .x = 110, .y = 19 });
            var result: Result = undefined;
            measureBranch(address, flags, &result);
            const restored = result.status >> 28 == n;
            if (i < 2) {
                if (result.lr == 0 and result.early == 0 and restored) controls += 1;
                continue;
            }
            const exception = result.lr == address + 2 and result.saved == (flags | 0xff);
            if (exception) matches += 1;
            if (result.early == 1) early += 1;
            if (restored) flags_ok += 1;
            if (!exception or result.early != 1 or !restored) {
                if (failures == 0) {
                    ui.line(7, "FIRST {X:0>4} +{d} NZCV {X}", .{ slot[128], address & 2, n });
                    ui.line(8, "LR {X:0>8} EXP {X:0>8}", .{ result.lr, address + 2 });
                    ui.line(9, "SPSR {X:0>8} OUT {X}", .{ result.saved, result.status >> 28 });
                }
                failures += 1;
            }
        }
    }
    screen.fillRect(0, 19, 240, 15, .black);
    ui.line(2, "CONTROL {d}/32", .{controls});
    ui.line(3, "UND LR+SPSR {d}/8192", .{matches});
    ui.line(4, "EARLY {d}/8192", .{early});
    ui.line(5, "NZCV OK {d}/8192", .{flags_ok});
    ui.line(6, "DONE   DE FAIL {d}", .{failures});
    ui.finish();
}
