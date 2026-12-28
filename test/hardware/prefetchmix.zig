const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("PREFETCHMIX", "ZPMX", "00", 0);

extern fn mixBefore() u32;
extern fn mixHeadArm() u32;
extern fn mixHeadThumb() u32;
extern fn mixAheadArm() u32;
extern fn mixAheadThumb() u32;
extern fn mixFarArm() u32;
extern fn mixFarThumb() u32;
extern fn mixAheadArmZero() u32;
extern fn mixAheadThumbZero() u32;
extern fn mixHistoryArm() u32;
extern fn mixHistoryThumb() u32;

const Case = struct {
    label: []const u8,
    arm: *const fn () callconv(.c) u32,
    thumb: *const fn () callconv(.c) u32,
};

const cases = [_]Case{
    .{ .label = "Before", .arm = &mixBefore, .thumb = &mixBefore },
    .{ .label = "Head", .arm = &mixHeadArm, .thumb = &mixHeadThumb },
    .{ .label = "Ahead4", .arm = &mixAheadArm, .thumb = &mixAheadThumb },
    .{ .label = "Ahead20", .arm = &mixFarArm, .thumb = &mixFarThumb },
    .{ .label = "Ahead4 0", .arm = &mixAheadArmZero, .thumb = &mixAheadThumbZero },
    .{ .label = "History", .arm = &mixHistoryArm, .thumb = &mixHistoryThumb },
};

pub export fn main() void {
    ui.start("PREFETCH MIX RUN");
    const wait = ui.reg(u16, 0x0400_0204);
    const timer = ui.reg(u32, 0x0400_0100);
    const original = wait.*;
    ui.reg(u16, 0x0400_0084).* = 0;
    var values: [cases.len][4]u32 = undefined;
    var unstable: usize = 0;
    for (0..3) |repeat| {
        for (cases, 0..) |case, row| {
            for ([_]u16{ 0x0014, 0x4014 }, 0..) |setting, mode| {
                wait.* = setting;
                const arm = case.arm();
                timer.* = 0;
                const thumb = case.thumb();
                timer.* = 0;
                if (repeat == 0) {
                    values[row][mode * 2 ..][0..2].* = .{ arm, thumb };
                } else if (values[row][mode * 2] != arm or values[row][mode * 2 + 1] != thumb) {
                    unstable += 1;
                }
            }
        }
    }
    wait.* = original;
    ui.start("PREFETCH MIX DONE");
    ui.line(1, "         OFF       ON", .{});
    ui.line(2, "        ARM THB   ARM THB", .{});
    for (cases, values, 0..) |case, row, i| {
        ui.line(@intCast(i + 3), "{s:<8}{d:>3} {d:>3}   {d:>3} {d:>3}", .{ case.label, row[0], row[1], row[2], row[3] });
    }
    ui.line(9, "Inconsistent repeats {d}", .{unstable});
    ui.finish();
}
