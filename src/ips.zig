//! Classic IPS records are applied in file order, so later writes may overlap earlier ones.
const std = @import("std");

pub fn apply(allocator: std.mem.Allocator, base: []const u8, patch: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, patch, "PATCH")) return error.InvalidIpsHeader;
    var reader = std.Io.Reader.fixed(patch[5..]);
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(allocator);
    try image.appendSlice(allocator, base);
    while (true) {
        const address = reader.takeArray(3) catch return error.IncompleteIpsPatch;
        if (std.mem.eql(u8, address, "EOF")) break;
        const offset: usize = std.mem.readInt(u24, address, .big);
        const size = std.mem.readInt(u16, reader.takeArray(2) catch return error.IncompleteIpsPatch, .big);
        if (size == 0) {
            const count = std.mem.readInt(u16, reader.takeArray(2) catch return error.IncompleteIpsPatch, .big);
            if (count == 0) return error.EmptyIpsRun;
            const value = reader.takeByte() catch return error.IncompleteIpsPatch;
            try extend(&image, allocator, offset + count);
            @memset(image.items[offset..][0..count], value);
        } else {
            const bytes = reader.take(size) catch return error.IncompleteIpsPatch;
            try extend(&image, allocator, offset + size);
            @memcpy(image.items[offset..][0..size], bytes);
        }
    }
    switch (reader.buffered().len) {
        0 => {},
        3 => {
            const limit = std.mem.readInt(u24, reader.buffered()[0..3], .big);
            image.shrinkRetainingCapacity(@min(limit, image.items.len));
        },
        else => return error.InvalidIpsTrailer,
    }
    return image.toOwnedSlice(allocator);
}

fn extend(image: *std.ArrayList(u8), allocator: std.mem.Allocator, end: usize) !void {
    if (end > image.items.len) try image.appendNTimes(allocator, 0, end - image.items.len);
}

test "IPS literal and repeated records restart a cartridge with the patched program" {
    const Emulator = @import("libzaza").Emulator;
    // Branch to self. Patch the first instruction to MOV r0, #42 and loop on the second.
    const base = "\xfe\xff\xff\xea" ** 2;
    const patch = "PATCH\x00\x00\x00\x00\x04\x2a\x00\xa0\xe3" ++
        "\x00\x00\x0a\x00\x00\x00\x04\x7f" ++
        "\x00\x00\x0b\x00\x01\x03EOF\x00\x00\x0d";
    const image = try apply(std.testing.allocator, base, patch);
    defer std.testing.allocator.free(image);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x7f\x03\x7f", image[8..]);
    const machine = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(machine);
    try machine.init(image, .{});
    try machine.runFrame(0);
    try std.testing.expectEqual(@as(u32, 42), machine.machine.cpu.registers[0]);
}

test "IPS rejects truncated or malformed input without editing the base" {
    for ([_][]const u8{ "IPS32EOF", "PATCH", "PATCH\x00\x00\x00\x00\x01", "PATCH\x00\x00\x00\x00\x00\x00\x01", "PATCH\x00\x00\x00\x00\x00\x00\x00\xfeEOF", "PATCHEOF!" }) |patch| {
        if (apply(std.testing.allocator, "original", patch)) |unexpected| {
            std.testing.allocator.free(unexpected);
            return error.AcceptedInvalidPatch;
        } else |_| {}
    }
}
