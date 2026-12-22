const gba = @import("gba");
const ui = @import("common.zig");
export var header linksection(".gbaheader") = gba.Header.init("DMASOURCE", "ZDME", "00", 0);
const source align(4) = [_]u16{ 0x1234, 0xabcd };
pub export fn main() void {
    ui.start("DMA3   SRC   FIRST SECOND");
    const ram = ui.reg([2]u16, 0x03001000);
    ram.* = source;
    const dest = ui.reg([2]u16, 0x02020000);
    var row: u8 = 2;
    for ([_]usize{ @intFromPtr(ram), @intFromPtr(&source) }) |address| {
        for ([_]u32{ 0, 2, 3 }) |mode| {
            dest.* = .{ 0, 0 };
            ui.reg(u32, 0x40000d4).* = address;
            ui.reg(u32, 0x40000d8).* = @intFromPtr(dest);
            ui.reg(u32, 0x40000dc).* = 0x80000002 | (mode << 23);
            asm volatile ("nop\nnop");
            ui.line(row, "{s}    {d}    {X:0>4}  {X:0>4}", .{ if (address < 0x08000000) "RAM" else "ROM", mode, dest[0], dest[1] });
            row += 1;
        }
        row += 1;
    }
    ui.finish();
}
