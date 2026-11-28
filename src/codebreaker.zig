//! Unencrypted GBA CodeBreaker 3 (8-bit) and 8 (16-bit) constant writes.
const std = @import("std");
const Operation = @import("cheat_operation.zig");

pub fn decode(line: []const u8) !Operation {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const first = words.next() orelse return error.ExpectedEightAndFourHexDigits;
    const second = words.next() orelse return error.ExpectedEightAndFourHexDigits;
    if (first.len != 8 or second.len != 4 or words.next() != null)
        return error.ExpectedEightAndFourHexDigits;
    for (first) |c| if (!std.ascii.isHex(c)) return error.ExpectedEightAndFourHexDigits;
    for (second) |c| if (!std.ascii.isHex(c)) return error.ExpectedEightAndFourHexDigits;
    const width: Operation.Width = switch (first[0]) {
        '3' => .byte,
        '8' => .halfword,
        else => return error.UnsupportedCodeBreakerType,
    };
    return Operation.init(width, try std.fmt.parseInt(u32, first[1..], 16), try std.fmt.parseInt(u16, second, 16));
}
