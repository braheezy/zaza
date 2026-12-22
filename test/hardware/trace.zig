const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("DE01TRACE", "ZTRE", "00", 0);

const Result = extern struct {
    path: u32,
    expected_lr: u32,
    und_lr: u32,
    und_spsr: u32,
};
extern fn trace(reserved: u32, result: *Result) void;

fn run(row: u8, reserved: bool) void {
    var result: Result = undefined;
    ui.line(row, "{s}   RUN", .{if (reserved) "DE01" else "E001"});
    gba.display.naiveVSync();
    trace(@intFromBool(reserved), &result);
    const path: []const u8 = switch (result.path) {
        1 => "EARLY",
        2 => "NEXT",
        3 => "MID",
        4 => "JUMP",
        else => "UNKNOWN",
    };
    ui.line(row + 1, "PATH {s}   UND {s}", .{ path, if (result.und_lr == result.expected_lr) "MATCH" else if (result.und_lr == 0) "ZERO" else "OTHER" });
    ui.line(row + 2, "LR {X:0>8} EXP {X:0>8}", .{ result.und_lr, result.expected_lr });
    ui.line(row + 3, "UND SPSR {X:0>8}", .{result.und_spsr});
}

pub export fn main() void {
    ui.start("THUMB TRACE   AUTO");
    run(1, false);
    run(6, true);
    ui.finish();
}
