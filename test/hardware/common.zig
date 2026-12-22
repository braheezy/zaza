const gba = @import("gba");
const std = @import("std");
pub fn reg(comptime T: type, address: usize) *volatile T {
    return @ptrFromInt(address);
}
pub fn start(title: []const u8) void {
    reg(u16, 0x4000208).* = 0;
    gba.display.ctrl.* = .initMode3(.{});
    gba.display.getMode3Surface().draw().fill(.black);
    line(0, "{s}", .{title});
}
pub fn line(row: u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch unreachable;
    gba.display.getMode3Surface().draw().text(msg, .init(.white), .{ .x = 5, .y = 4 + row * 15 });
}
pub fn finish() noreturn {
    while (true) gba.display.naiveVSync();
}
