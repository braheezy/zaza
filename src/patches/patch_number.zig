//! Biased base-128 integer used by BPS and UPS.
const std = @import("std");
pub fn read(data: *[]const u8) !usize {
    var value: usize = 0;
    var shift: usize = 1;
    while (true) {
        if (data.*.len == 0) return error.TruncatedNumber;
        const byte = data.*[0];
        data.* = data.*[1..];
        value = try std.math.add(usize, value, try std.math.mul(usize, byte & 127, shift));
        if (byte & 128 != 0) return value;
        shift = try std.math.mul(usize, shift, 128);
        value = try std.math.add(usize, value, shift);
    }
}
