//! BPS1 decoding. Copy cursors are relative and TargetCopy may overlap its output.
const std = @import("std");
const crc = std.hash.Crc32.hash;

const Reader = struct {
    data: []const u8,

    fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.data.len) return error.InvalidBpsPatch;
        const slice = r.data[0..n];
        r.data = r.data[n..];
        return slice;
    }

    fn number(r: *Reader) !usize {
        var value: usize = 0;
        var shift: usize = 1;
        while (true) {
            const byte = (try r.take(1))[0];
            value = try std.math.add(usize, value, try std.math.mul(usize, byte & 127, shift));
            if (byte & 128 != 0) return value;
            shift = try std.math.mul(usize, shift, 128);
            value = try std.math.add(usize, value, shift);
        }
    }

    fn relative(r: *Reader, cursor: usize) !usize {
        const offset = try r.number();
        return if (offset & 1 != 0) std.math.sub(usize, cursor, offset >> 1) else std.math.add(usize, cursor, offset >> 1);
    }
};

pub const Info = struct { size: usize, crc32: u32 };

fn checksum(patch: []const u8, from_end: usize) u32 {
    return std.mem.readInt(u32, patch[patch.len - from_end ..][0..4], .little);
}

pub fn source(patch: []const u8) !Info {
    if (patch.len < 19 or !std.mem.startsWith(u8, patch, "BPS1")) return error.InvalidBpsPatch;
    if (crc(patch[0 .. patch.len - 4]) != checksum(patch, 4)) return error.DamagedBpsPatch;
    var r: Reader = .{ .data = patch[4 .. patch.len - 12] };
    return .{ .size = try r.number(), .crc32 = checksum(patch, 12) };
}

pub fn apply(allocator: std.mem.Allocator, base: []const u8, patch: []const u8) ![]u8 {
    const info = try source(patch);
    if (base.len != info.size or crc(base) != info.crc32) return error.WrongBaseRom;
    var r: Reader = .{ .data = patch[4 .. patch.len - 12] };
    _ = try r.number();
    const size = try r.number();
    if (size > @import("libzaza").max_rom_size) return error.RomTooLarge;
    _ = try r.take(try r.number());
    const out = try allocator.alloc(u8, size);
    errdefer allocator.free(out);
    var pos: usize = 0;
    var src: usize = 0;
    var dst: usize = 0;
    while (r.data.len != 0) {
        const action = try r.number();
        const count = (action >> 2) + 1;
        if (count > size - pos) return error.InvalidBpsPatch;
        const segment = out[pos..][0..count];
        switch (action & 3) {
            0, 2 => {
                const start = if (action & 3 == 0) pos else try r.relative(src);
                if (start > base.len or count > base.len - start) return error.InvalidBpsPatch;
                @memcpy(segment, base[start..][0..count]);
                if (action & 3 == 2) src = start + count;
            },
            1 => @memcpy(segment, try r.take(count)),
            3 => {
                dst = try r.relative(dst);
                if (dst >= pos) return error.InvalidBpsPatch;
                for (segment) |*byte| {
                    byte.* = out[dst];
                    dst += 1;
                }
            },
            else => unreachable,
        }
        pos += count;
    }
    if (pos != size or crc(out) != checksum(patch, 8)) return error.DamagedBpsPatch;
    return out;
}

test "library BPS operations, overlapping target copy, checksums and incompatible bases" {
    const base = "abcd";
    // SourceRead ab, SourceCopy d, TargetRead !, TargetCopy !!!, SourceCopy a.
    const commands = "BPS1\x84\x88\x81m\x84\x82\x86\x81!\x8b\x86\x82\x89";
    var bytes = commands.* ++ ([_]u8{0} ** 12);
    const tail = bytes[commands.len..];
    std.mem.writeInt(u32, tail[0..4], crc(base), .little);
    std.mem.writeInt(u32, tail[4..8], crc("abd!!!!a"), .little);
    std.mem.writeInt(u32, tail[8..12], crc(bytes[0 .. bytes.len - 4]), .little);
    const result = try apply(std.testing.allocator, base, &bytes);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("abd!!!!a", result);
    try std.testing.expectError(error.WrongBaseRom, apply(std.testing.allocator, "abce", &bytes));
    bytes[8] ^= 1;
    try std.testing.expectError(error.DamagedBpsPatch, apply(std.testing.allocator, base, &bytes));
}
