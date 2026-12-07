//! GBA GameShark Advance v1/v2 and Pro Action Replay v3.
const std = @import("std");
const Op = @import("cheat_operation.zig");
const tables = @import("gameshark_tables.zig");
const Key = [4]u32;
pub const default_keys = [2]Key{
    .{ 0x09f4fbbd, 0x9681884a, 0x352027e9, 0xf3dee5a7 },
    .{ 0x7aa9648f, 0x7fae6994, 0xc0efaad5, 0x42712c57 },
};
const Pair = [2]u32;

fn decode(line: []const u8, key: ?Key) !Pair {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const first = words.next().?;
    const joined = first.len == 16;
    const left = if (joined) first[0..8] else first;
    const right = if (joined) first[8..] else words.next() orelse return error.ExpectedTwoHexWords;
    if (left.len != 8 or right.len != 8 or words.next() != null) return error.ExpectedTwoHexWords;
    var pair: Pair = undefined;
    for ([2][]const u8{ left, right }, &pair) |s, *v| {
        for (s) |c| if (!std.ascii.isHex(c)) return error.ExpectedTwoHexWords;
        v.* = try std.fmt.parseInt(u32, s, 16);
    }
    if (key) |k| {
        var sum: u32 = 0xc6ef3720;
        for (0..32) |_| {
            pair[1] -%= ((pair[0] << 4) +% k[2]) ^ (pair[0] +% sum) ^ ((pair[0] >> 5) +% k[3]);
            pair[0] -%= ((pair[1] << 4) +% k[0]) ^ (pair[1] +% sum) ^ ((pair[1] >> 5) +% k[1]);
            sum -%= 0x9e3779b9;
        }
    }
    return pair;
}

fn reseed(key: *Key, seed: u16, v3: bool) void {
    const first = if (v3) &tables.v3_0 else &tables.v1_0;
    const second = if (v3) &tables.v3_1 else &tables.v1_1;
    for (key, 0..) |*word, i| {
        word.* = 0;
        for (0..4) |j| {
            const x = first[((seed >> 8) + j) & 255];
            const y = second[(@as(usize, seed) + i) & 255];
            word.* = (word.* << 8) | (x +% y);
        }
    }
}

fn romPatch(index: u32, value: u32) Op {
    return .{ .kind = .rom_patch, .address = 0x08000000 + (index & 0xffffff) * 2, .value = value & 0xffff };
}

fn legacy(cmd: u32, value: u32) !Op {
    var op: Op = .{ .address = cmd & 0x0fffffff, .value = value };
    switch (cmd >> 28) {
        0 => op.width = .byte,
        1 => {},
        2 => op.width = .word,
        6 => {
            if (cmd >> 24 != 0x60 or value & 0xefff0000 != 0) return error.InvalidRomPatch;
            return romPatch(cmd, value);
        },
        8 => {
            op.kind = .device_write;
            op.address = cmd & 0x0f0fffff;
            op.width = switch ((cmd >> 20) & 15) {
                1 => .byte,
                2 => .halfword,
                else => return error.UnsupportedGameSharkCode,
            };
        },
        0xd => {
            op.kind = switch (value >> 20) {
                0 => .equal,
                1 => .unequal,
                2 => .at_most,
                3 => .at_least,
                else => return error.UnsupportedGameSharkCode,
            };
            op.value &= 0xffff;
        },
        0xe => {
            op.kind = .equal;
            op.condition_targets = @truncate(cmd >> 16);
            op.address = value;
            op.value = cmd & 0xffff;
            if (op.condition_targets == 0) return error.MissingConditionalTarget;
        },
        0xf => {
            if (value & 0xf == 3) return error.UnsupportedGameSharkHook;
            op = .{ .kind = .hook, .address = 0x08000000 | (cmd & 0x01fffffe), .value = 0 };
        },
        else => return error.UnsupportedGameSharkCode,
    }
    return op;
}

fn arAddress(cmd: u32) u32 {
    return ((cmd << 4) & 0x0f000000) | (cmd & 0xfffff);
}

const widths = [_]Op.Width{ .byte, .halfword, .word };
const masks = [_]u32{ 0xff, 0xffff, 0xffffffff };

fn actionReplay(cmd: u32, value: u32) !Op {
    const tag = cmd >> 24;
    if (tag == 0xc4 or tag == 0xc5) return .{ .kind = .hook, .address = 0x08000000 | (cmd & 0x01fffffe), .value = 0 };
    if (tag == 0xc6 or tag == 0xc7) return .{ .width = if (tag == 0xc6) .halfword else .word, .address = 0x04000000 | (cmd & 0xffffff), .value = value };
    const size: u2 = @truncate(tag >> 1);
    if (cmd == 0 or tag & 1 != 0) return error.UnsupportedActionReplayCode;

    const condition = (tag >> 3) & 7;
    const action = tag >> 6;
    if (size == 3) {
        if (condition == 0 or action == 3) return error.UnsupportedActionReplayCode;
        return .{ .kind = .never, .address = 0, .value = 0, .condition_targets = if (action == 1) 2 else 1, .block_skip = if (action == 2) 0 else null };
    }
    var op: Op = .{ .width = widths[size], .address = arAddress(cmd), .value = value & masks[size] };
    if (condition != 0) {
        if (action == 3) return error.UnsupportedActionReplayBlock;
        const conditions = [_]Op.Kind{ .equal, .unequal, .less, .greater, .unsigned_less, .unsigned_greater, .bits_set };
        op.kind = conditions[condition - 1];
        if (action == 2) op.block_skip = 0 else op.condition_targets = @intCast(action + 1);
        return op;
    }
    const extra = switch (size) {
        0 => value >> 8,
        1 => value >> 16,
        else => 0,
    };
    const bytes = @as(u32, 1) << size;
    switch (action) {
        0 => {
            op.repeat = extra + 1;
            op.stride = bytes;
        },
        1 => {
            op.kind = .indirect;
            op.stride = extra * bytes;
        },
        2 => op.kind = .add,
        else => return error.UnsupportedActionReplayCode,
    }
    return op;
}

pub fn compile(a: std.mem.Allocator, code: []const u8, number: *usize, v3: bool, encrypted: bool, header_code: ?u32, rom_size: ?usize, key: *Key, ops: *std.ArrayList(Op)) !void {
    var lines = std.mem.splitScalar(u8, code, '\n');
    var nonempty = false;
    var targets: u8 = 0;
    var block: ?usize = null;
    var has_else = false;
    var patch: ?u32 = null;
    var button_write: ?u32 = null;
    var slide: ?u32 = null;
    var addresses: u16 = 0;
    var list_value: u32 = 0;
    var first_address = false;
    while (lines.next()) |row| {
        number.* += 1;
        const line = std.mem.trim(u8, row, " \r\t");
        if (line.len == 0) continue;
        const pair = try decode(line, if (encrypted) key.* else null);
        const cmd, const value = pair;
        nonempty = true;
        if (addresses > 0) {
            for (pair) |address| {
                const op: Op = .{ .address = address, .value = list_value, .width = .word, .continuation = !first_address };
                try op.validate();
                try ops.append(a, op);
                first_address = false;
                addresses -= 1;
                if (addresses == 0) break;
            }
            continue;
        }
        var op: Op = undefined;
        if (button_write) |header| {
            if (value != 0) return error.InvalidDeviceButtonOperand;
            const size: u2 = @truncate(header >> 25);
            op = .{ .kind = .device_write, .width = widths[size], .address = arAddress(header), .value = cmd };
            button_write = null;
        } else if (patch) |header| {
            if (cmd > 0xffff or value != 0) return error.InvalidRomPatch;
            op = romPatch(header, cmd);
            patch = null;
        } else if (slide) |header| {
            const size: u2 = @truncate(header >> 25);
            op = .{ .width = widths[size], .address = arAddress(header), .value = cmd & masks[size], .repeat = (value >> 16) & 255, .stride = (value & 65535) << size, .increment = @intCast(value >> 24) };
            slide = null;
        } else if (cmd == 0xdeadface and value <= 65535) {
            reseed(key, @intCast(value), v3);
            continue;
        } else if (value == 0x001dc0de) {
            if (header_code) |id| if (cmd != id) return error.WrongGameId;
            continue;
        } else if (v3 and cmd == 0 and (value == 0x40000000 or value == 0x60000000)) {
            const index = block orelse return error.UnmatchedActionReplayBlock;
            if (targets != 0) return error.MissingConditionalTarget;
            if (value == 0x60000000) {
                if (has_else) return error.UnmatchedActionReplayBlock;
                has_else = true;
                block = ops.items.len;
                try ops.append(a, .{ .kind = .never, .address = 0, .value = 0, .block_skip = 0 });
            } else block = null;
            ops.items[index].block_skip = @intCast(ops.items.len - index - 1);
            continue;
        } else if (v3 and cmd == 0 and value == 0) {
            if (targets != 0 or block != null) return error.MissingConditionalTarget;
            // The device terminator must be the last instruction in this group.
            while (lines.next()) |tail| {
                number.* += 1;
                if (std.mem.trim(u8, tail, " \r\t").len != 0) return error.CodeAfterTerminator;
            }
            break;
        } else if (v3 and cmd == 0 and (value >> 24 == 0x10 or value >> 24 == 0x12 or value >> 24 == 0x14)) {
            button_write = value;
            continue;
        } else if (v3 and cmd == 0 and (value >> 24) & 0xf9 == 0x18) {
            // The four hardware slots use tags 18, 1A, 1C, and 1E.
            patch = value;
            continue;
        } else if (v3 and cmd == 0 and (value >> 24 == 0x80 or value >> 24 == 0x82 or value >> 24 == 0x84)) {
            slide = value;
            continue;
        } else if (!v3 and cmd >> 16 == 0x3000) {
            const count: u16 = @truncate(cmd);
            if (count < 2) return error.InvalidAddressList;
            addresses = count - 1;
            list_value = value;
            first_address = true;
            targets -|= 1;
            continue;
        } else {
            op = if (v3) try actionReplay(cmd, value) else try legacy(cmd, value);
        }
        if (op.kind == .rom_patch) {
            if (targets != 0 or block != null) return error.ConditionalRomPatch;
            if (rom_size) |size| if (op.address - 0x08000000 + 2 > size) return error.RomPatchOutsideGame;
        }
        if (op.kind == .hook and (targets > 0 or block != null)) return error.InvalidConditionalTarget;
        targets -|= 1;
        if (op.block_skip != null) {
            if (block != null) return error.UnsupportedActionReplayBlock;
            block = ops.items.len;
            has_else = false;
        } else switch (op.kind) {
            .never, .equal, .unequal, .less, .greater, .unsigned_less, .unsigned_greater, .bits_set, .at_most, .at_least => targets = @max(targets, op.condition_targets),
            else => {},
        }
        try op.validate();
        try ops.append(a, op);
    }
    if (block != null) return error.UnmatchedActionReplayBlock;
    if (!nonempty) return error.MissingCheatCode;
    if (button_write != null or patch != null or slide != null or addresses != 0) return error.MissingContinuation;
    if (targets != 0) return error.MissingConditionalTarget;
}
