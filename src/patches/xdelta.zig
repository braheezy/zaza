//! VCDIFF (RFC 3284) with the default instruction table and xdelta3 window checksums.
const std = @import("std");

const Reader = struct {
    bytes: []const u8,

    fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.bytes.len) return error.InvalidXdelta;
        const result = r.bytes[0..n];
        r.bytes = r.bytes[n..];
        return result;
    }

    fn byte(r: *Reader) !u8 {
        return (try r.take(1))[0];
    }

    fn number(r: *Reader) !usize {
        var n: usize = 0;
        while (true) {
            const b = try r.byte();
            if (n > std.math.maxInt(usize) >> 7) return error.InvalidXdelta;
            n = (n << 7) | (b & 127);
            if (b < 128) return n;
        }
    }
};

const Op = struct {
    kind: enum { noop, add, run, copy } = .noop,
    size: usize = 0,
    mode: usize = 0,
};

const table = build: {
    @setEvalBranchQuota(6000);
    var codes = [_][2]Op{.{ .{}, .{} }} ** 256;
    codes[0][0] = .{ .kind = .run };
    var i = 1;
    for (0..18) |size| {
        codes[i][0] = .{ .kind = .add, .size = size };
        i += 1;
    }
    for (0..9) |mode| {
        for (0..16) |s| {
            codes[i][0] = .{ .kind = .copy, .mode = mode, .size = if (s == 0) 0 else s + 3 };
            i += 1;
        }
    }
    for (0..9) |mode| {
        for (1..5) |added| {
            for (4..if (mode < 6) 7 else 5) |copied| {
                codes[i] = .{ .{ .kind = .add, .size = added }, .{ .kind = .copy, .size = copied, .mode = mode } };
                i += 1;
            }
        }
    }
    for (0..9) |mode| {
        codes[i] = .{ .{ .kind = .copy, .size = 4, .mode = mode }, .{ .kind = .add, .size = 1 } };
        i += 1;
    }
    std.debug.assert(i == codes.len);
    break :build codes;
};

const Addresses = struct {
    near: [4]usize = @splat(0),
    same: [768]usize = @splat(0),
    slot: u2 = 0,

    fn read(cache: *Addresses, r: *Reader, mode: usize, here: usize) !usize {
        const addr = switch (mode) {
            0 => try r.number(),
            1 => std.math.sub(usize, here, try r.number()) catch return error.InvalidXdelta,
            2...5 => std.math.add(usize, cache.near[mode - 2], try r.number()) catch return error.InvalidXdelta,
            6...8 => cache.same[(mode - 6) * 256 + try r.byte()],
            else => unreachable,
        };
        if (addr >= here) return error.InvalidXdelta;
        cache.near[cache.slot] = addr;
        cache.slot +%= 1;
        cache.same[addr % cache.same.len] = addr;
        return addr;
    }
};

fn decodeWindow(delta: *Reader, source: []const u8, target: []u8, checksummed: bool) !void {
    if (try delta.byte() != 0) return error.UnsupportedXdeltaCompression;
    const data_len = try delta.number();
    const inst_len = try delta.number();
    const addr_len = try delta.number();
    const checksum = if (checksummed) std.mem.readInt(u32, (try delta.take(4))[0..4], .big) else null;
    var data: Reader = .{ .bytes = try delta.take(data_len) };
    var inst: Reader = .{ .bytes = try delta.take(inst_len) };
    var addr: Reader = .{ .bytes = try delta.take(addr_len) };
    if (delta.bytes.len != 0) return error.InvalidXdelta;
    var cache: Addresses = .{};
    var pos: usize = 0;
    while (inst.bytes.len != 0) {
        for (table[try inst.byte()]) |op| {
            if (op.kind == .noop) continue;
            const n = if (op.size == 0) try inst.number() else op.size;
            if (n > target.len - pos) return error.InvalidXdelta;
            const dest = target[pos..][0..n];
            switch (op.kind) {
                .noop => unreachable,
                .add => @memcpy(dest, try data.take(n)),
                .run => @memset(dest, try data.byte()),
                .copy => {
                    const from = try cache.read(&addr, op.mode, source.len + pos);
                    if (from < source.len) {
                        if (n > source.len - from) return error.InvalidXdelta;
                        @memcpy(dest, source[from..][0..n]);
                    } else {
                        // A target COPY can expand a short prefix by reading its own output.
                        const offset = from - source.len;
                        for (dest, 0..) |*b, j| b.* = target[offset + j];
                    }
                },
            }
            pos += n;
        }
    }
    if (pos != target.len or data.bytes.len != 0 or addr.bytes.len != 0) return error.InvalidXdelta;
    if (checksum) |expected| {
        if (std.hash.Adler32.hash(target) != expected) return error.XdeltaChecksumMismatch;
    }
}

pub fn apply(allocator: std.mem.Allocator, base: []const u8, patch: []const u8) ![]u8 {
    var r: Reader = .{ .bytes = patch };
    if (!std.mem.eql(u8, try r.take(4), "\xd6\xc3\xc4\x00")) return error.InvalidXdelta;
    const header = try r.byte();
    if (header & ~@as(u8, 7) != 0) return error.InvalidXdelta;
    if (header & 1 != 0) _ = try r.byte(); // Compressor ID; only compressed sections require it.
    if (header & 2 != 0) return error.UnsupportedXdeltaCodeTable;
    if (header & 4 != 0) _ = try r.take(try r.number());
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (r.bytes.len != 0) {
        const flags = try r.byte();
        if (flags > 7 or flags & 3 == 3) return error.InvalidXdelta;
        const length = if (flags & 3 != 0) try r.number() else 0;
        const start = if (flags & 3 != 0) try r.number() else 0;
        var delta: Reader = .{ .bytes = try r.take(try r.number()) };
        const size = try delta.number();
        const pos = out.items.len;
        if (size > @import("libzaza").max_rom_size - pos) return error.RomTooLarge;
        const source_len = if (flags & 2 != 0) pos else base.len;
        if (start > source_len or length > source_len - start) return error.InvalidXdeltaSource;
        try out.resize(allocator, pos + size);
        const dictionary = if (flags & 2 != 0) out.items[0..pos] else base;
        try decodeWindow(&delta, dictionary[start..][0..length], out.items[pos..], flags & 4 != 0);
    }
    return out.toOwnedSlice(allocator);
}

test "xdelta source, current target and previous target windows with Adler32" {
    const patch = "\xd6\xc3\xc4\x00\x04\x01x" ++
        "\x05\x04\x00\x10\x0b\x00\x01\x04\x02\x17\xdd\x03\x78!\x14\x14\x00\x03\x00\x04" ++
        "\x02\x04\x00\x07\x04\x00\x00\x01\x01\x14\x00";
    const result = try apply(std.testing.allocator, "abcd", patch);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("abcdabcd!!!abcd", result);
    try std.testing.expectError(error.XdeltaChecksumMismatch, apply(std.testing.allocator, "ABCD", patch));
    try std.testing.expectError(error.InvalidXdelta, apply(std.testing.allocator, "abcd", patch[0 .. patch.len - 1]));
}
