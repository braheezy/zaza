const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("THUMBDE01", "ZBRE", "00", 0);
extern fn probe(flags: u32) u32;
pub export fn main() void {
    ui.start("DE01  NZCV IN  PATH  OUT");
    for ([_]u32{ 0, 1, 2, 4, 8, 5, 10, 15 }, 0..) |flags, i| {
        const result = probe(flags << 28);
        ui.line(@intCast(i + 1), "          {X}    {s}    {X}", .{ flags, if (result & 1 == 1) "JUMP" else "FALL", result >> 4 });
    }
    ui.finish();
}
