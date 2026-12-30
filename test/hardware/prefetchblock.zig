const gba = @import("gba");
const ui = @import("common.zig");

export var header linksection(".gbaheader") = gba.Header.init("PREFETCHBLK", "ZPBK", "00", 0);

extern fn blockControl() u32;
extern fn blockCopyRom() u32;
extern fn blockLoadRom() u32;
extern fn blockStoreRam() u32;
extern fn blockCopyRam() u32;
extern fn blockPushPop() u32;
extern fn blockCopyIram() u32;

const Case = struct {
    label: []const u8,
    run: *const fn () callconv(.c) u32,
};

const cases = [_]Case{
    .{ .label = "BASE", .run = &blockControl },
    .{ .label = "COPY ROM", .run = &blockCopyRom },
    .{ .label = "LDM ROM", .run = &blockLoadRom },
    .{ .label = "STM RAM", .run = &blockStoreRam },
    .{ .label = "COPY RAM", .run = &blockCopyRam },
    .{ .label = "PUSH/POP", .run = &blockPushPop },
    .{ .label = "IWRAM CODE", .run = &blockCopyIram },
};

// Retain a machine-readable copy of the completed results in guest EWRAM.
export var prefetch_block_results: [2 + 2 * cases.len]u32 = @splat(0);

pub export fn main() void {
    ui.start("PREFETCH BLOCK RUN");
    const wait = ui.reg(u16, 0x0400_0204);
    const original = wait.*;
    ui.reg(u16, 0x0400_0084).* = 0;
    var values: [cases.len][2]u32 = undefined;
    var unstable: u32 = 0;
    for (0..3) |repeat| {
        for (cases, 0..) |case, row| {
            for ([_]u16{ 0x0014, 0x4014 }, 0..) |setting, mode| {
                wait.* = setting;
                const elapsed = case.run();
                if (repeat == 0) {
                    values[row][mode] = elapsed;
                } else if (values[row][mode] != elapsed) {
                    unstable += 1;
                }
            }
        }
    }
    wait.* = original;
    const results: *volatile [prefetch_block_results.len]u32 = &prefetch_block_results;
    ui.start("PREFETCH BLOCK DONE");
    ui.line(1, "64 LOOPS     OFF     ON", .{});
    for (cases, values, 0..) |case, row, i| {
        results[1 + i * 2] = row[0];
        results[2 + i * 2] = row[1];
        ui.line(@intCast(i + 2), "{s:<10} {d:>6} {d:>6}", .{ case.label, row[0], row[1] });
    }
    results[results.len - 1] = unstable;
    results[0] = 0x4b4c4250; // PBLK
    ui.line(9, "Inconsistent repeats {d}", .{unstable});
    ui.finish();
}
