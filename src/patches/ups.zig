//! UPS1 changes are XOR runs over the longer image, with missing bytes treated as zero.
const std = @import("std");
const Info = @import("bps.zig").Info;
const crc = std.hash.Crc32.hash;
const Header = struct { original: Info, modified: Info, runs: []const u8 };

fn number(bytes: *[]const u8) !usize {
    return @import("patch_number.zig").read(bytes) catch error.InvalidUpsPatch;
}

fn header(patch: []const u8) !Header {
    if (patch.len < 18 or !std.mem.eql(u8, patch[0..4], "UPS1")) return error.InvalidUpsPatch;
    const footer = patch[patch.len - 12 ..];
    if (crc(patch[0 .. patch.len - 4]) != std.mem.readInt(u32, footer[8..12], .little))
        return error.DamagedUpsPatch;
    var runs = patch[4 .. patch.len - 12];
    const original_size = try number(&runs);
    const modified_size = try number(&runs);
    if (@max(original_size, modified_size) > @import("libzaza").max_rom_size)
        return error.RomTooLarge;
    return .{
        .original = .{ .size = original_size, .crc32 = std.mem.readInt(u32, footer[0..4], .little) },
        .modified = .{ .size = modified_size, .crc32 = std.mem.readInt(u32, footer[4..8], .little) },
        .runs = runs,
    };
}

pub fn source(patch: []const u8) !Info {
    return (try header(patch)).original;
}

pub fn apply(allocator: std.mem.Allocator, base: []const u8, patch: []const u8) ![]u8 {
    const h = try header(patch);
    const input: Info = .{ .size = base.len, .crc32 = crc(base) };
    const target = if (std.meta.eql(input, h.original)) h.modified else if (std.meta.eql(input, h.modified)) h.original else return error.WrongBaseRom;
    const out = try allocator.alloc(u8, target.size);
    errdefer allocator.free(out);
    const common = @min(base.len, out.len);
    @memcpy(out[0..common], base[0..common]);
    @memset(out[common..], 0);

    const limit = @max(base.len, out.len);
    var runs = h.runs;
    var pos: usize = 0;
    while (runs.len > 0) {
        const skip = try number(&runs);
        if (pos >= limit or skip >= limit - pos) return error.InvalidUpsPatch;
        pos += skip;
        const count = std.mem.indexOfScalar(u8, runs, 0) orelse return error.InvalidUpsPatch;
        if (count > limit - pos) return error.InvalidUpsPatch;
        for (runs[0..count], pos..) |delta, i| {
            if (i < out.len) out[i] ^= delta;
        }
        // The zero terminator advances past one unchanged byte, even at EOF.
        pos += count + 1;
        runs = runs[count + 1 ..];
    }
    if (crc(out) != target.crc32) return error.DamagedUpsPatch;
    return out;
}

test "library UPS applies and reverses sparse growth, rejects corruption and wrong revisions" {
    const commands = "UPS1\x83\x85\x80\x20\x00\x81de\x00";
    var bytes = commands.* ++ ([_]u8{0} ** 12);
    const footer = bytes[commands.len..];
    std.mem.writeInt(u32, footer[0..4], crc("abc"), .little);
    std.mem.writeInt(u32, footer[4..8], crc("Abcde"), .little);
    std.mem.writeInt(u32, footer[8..12], crc(bytes[0 .. bytes.len - 4]), .little);
    const allocator = std.testing.allocator;
    const forward = try apply(allocator, "abc", &bytes);
    defer allocator.free(forward);
    try std.testing.expectEqualStrings("Abcde", forward);
    const reverse = try apply(allocator, forward, &bytes);
    defer allocator.free(reverse);
    try std.testing.expectEqualStrings("abc", reverse);
    try std.testing.expectError(error.WrongBaseRom, apply(allocator, "xyz", &bytes));
    bytes[6] = 0xff;
    try std.testing.expectError(error.DamagedUpsPatch, apply(allocator, "abc", &bytes));
    std.mem.writeInt(u32, footer[8..12], crc(bytes[0 .. bytes.len - 4]), .little);
    try std.testing.expectError(error.InvalidUpsPatch, apply(allocator, "abc", &bytes));
}
