//! Compile one named CodeBreaker group. Multiline operands are consumed here,
//! so the runtime can skip one logical command independently of its encoding.
const std = @import("std");
const Op = @import("cheat_operation.zig");
const Cipher = @import("codebreaker_cipher.zig");
const Line = Cipher.Line;

pub fn gameId(rom: []const u8) u16 {
    var crc: u16 = 0xffff;
    for (0..65536) |i| {
        var x: u16 = (if (i < rom.len) rom[i] else @as(u8, 255)) ^ (crc >> 8);
        x ^= x >> 4;
        crc = (crc << 8) ^ (x *% 0x1001) ^ (x << 5);
    }
    return crc;
}

const Reader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    number: *usize,
    cipher: *?Cipher,

    fn next(r: *Reader) !?Line {
        while (r.lines.next()) |line| {
            r.number.* += 1;
            const s = std.mem.trim(u8, line, " \r\t");
            if (s.len == 0) continue;
            var words = std.mem.tokenizeAny(u8, s, " \t");
            const token = words.next().?;
            const compact = token.len == 12;
            const first = if (compact) token[0..8] else token;
            const second = if (compact) token[8..] else words.next() orelse return error.ExpectedEightAndFourHexDigits;
            if (first.len != 8 or second.len != 4 or words.next() != null) return error.ExpectedEightAndFourHexDigits;
            for (first) |c| if (!std.ascii.isHex(c)) return error.ExpectedEightAndFourHexDigits;
            for (second) |c| if (!std.ascii.isHex(c)) return error.ExpectedEightAndFourHexDigits;
            const raw: Line = .{ .word = try std.fmt.parseInt(u32, first, 16), .value = try std.fmt.parseInt(u16, second, 16) };
            return if (r.cipher.*) |cipher| cipher.decrypt(raw) else raw;
        }
        return null;
    }
};

pub fn compile(a: std.mem.Allocator, code: []const u8, number: *usize, cipher: *?Cipher, crc: ?u16, ops: *std.ArrayList(Op)) !void {
    var r: Reader = .{ .lines = std.mem.splitScalar(u8, code, '\n'), .number = number, .cipher = cipher };
    var nonempty = false;
    var pending_condition = false;
    while (try r.next()) |line| {
        nonempty = true;
        const kind = line.word >> 28;
        const address = line.word & 0x0fffffff;
        var op: Op = .{ .address = address, .value = line.value };
        switch (kind) {
            0 => {
                if (address > 0xffff) return error.InvalidAddress;
                if (line.value & 8 != 0 and crc != null and address != crc.?) return error.WrongGameId;
                continue;
            },
            1 => {
                if (pending_condition) return error.MissingConditionalTarget;
                op.kind = .hook;
                op.address = 0x08000000 | (address & 0x01fffffe);
            },
            2 => op.kind = .bit_or,
            3 => op.width = .byte,
            4 => {
                const params = try r.next() orelse return error.MissingContinuation;
                op.increment = @truncate(params.word >> 16);
                op.repeat = params.word & 0xffff;
                if (op.repeat == 0) op.repeat = 65536;
                op.stride = params.value;
            },
            5 => {
                var remaining = line.value;
                if (remaining == 0) return error.EmptyBlock;
                while (remaining > 0) {
                    const payload = try r.next() orelse return error.MissingContinuation;
                    for ([_]u16{ @truncate(payload.word >> 16), @truncate(payload.word), payload.value }) |word| {
                        op.value = @byteSwap(word);
                        try op.validate();
                        try ops.append(a, op);
                        remaining -= 1;
                        if (remaining == 0) break;
                        op.address += 2;
                        op.continuation = true;
                    }
                }
                pending_condition = false;
                continue;
            },
            6 => op.kind = .bit_and,
            7 => op.kind = .equal,
            8 => {},
            9 => {
                cipher.* = Cipher.init(line);
                continue;
            },
            10 => op.kind = .unequal,
            11 => op.kind = .greater,
            12 => op.kind = .less,
            13 => {
                op.kind = switch (address) {
                    0 => .keys_exact,
                    0x10 => .keys_absent,
                    0x20 => .keys_held,
                    else => return error.InvalidButtonCode,
                };
                if (line.value > 0x3ff) return error.InvalidButtonCode;
            },
            14 => {
                op.kind = if (address & 1 != 0) .add_word else .add;
                op.address &= ~@as(u32, 1);
            },
            15 => op.kind = .bits_set,
            else => unreachable,
        }
        try op.validate();
        try ops.append(a, op);
        pending_condition = switch (op.kind) {
            .equal, .unequal, .greater, .less, .bits_set, .keys_exact, .keys_absent, .keys_held => true,
            else => false,
        };
    }
    if (!nonempty) return error.MissingCheatCode;
    if (pending_condition) return error.MissingConditionalTarget;
}
