const std = @import("std");
pub const Operation = @import("cheat_operation.zig");
const Set = @This();
const max_bytes = 512 * 1024;

pub const Format = enum {
    codebreaker,
    gameshark,
    gameshark_raw,
    action_replay,
    action_replay_raw,
};

pub const Entry = struct { catalog_id: ?[]const u8 = null, name: []const u8 = "", format: Format = .codebreaker, code: []const u8 = "", enabled: bool };
pub const GameId = struct {
    rom_size: ?usize = null,
    crc: ?u16 = null,
    header_code: ?u32 = null,

    pub fn fromRom(rom: []const u8) GameId {
        return .{
            .rom_size = rom.len,
            .crc = @import("codebreaker.zig").gameId(rom),
            .header_code = if (rom.len >= 0xb0) std.mem.readInt(u32, rom[0xac..0xb0], .little) else null,
        };
    }
};

pub const Problem = struct { entry: usize = 0, line: usize = 0 };

arena: std.heap.ArenaAllocator,
entries: []const Entry = &.{},
active: []const Operation = &.{},
patches: Operation.RomPatches = .{},

pub fn empty(gpa: std.mem.Allocator) Set {
    return .{ .arena = .init(gpa) };
}

pub fn parse(gpa: std.mem.Allocator, json: []const u8, problem: *Problem, game: GameId) !Set {
    if (json.len > max_bytes) return error.CheatListTooLarge;
    var result = empty(gpa);
    errdefer result.deinit();
    const a = result.arena.allocator();
    result.entries = try std.json.parseFromSliceLeaky([]Entry, a, json, .{ .allocate = .alloc_always });
    try result.compile(problem, game);
    return result;
}

fn compile(result: *Set, problem: *Problem, game: GameId) !void {
    const a = result.arena.allocator();
    var cipher: ?@import("codebreaker_cipher.zig") = null;
    const gs = @import("gameshark.zig");
    var keys = gs.default_keys;
    var ops: std.ArrayList(Operation) = .empty;
    for (result.entries, 1..) |entry, n| {
        problem.* = .{ .entry = n };
        if (std.mem.trim(u8, entry.name, " \t\r\n").len == 0) return error.MissingCheatName;
        const start = ops.items.len;
        var catalog_cipher: @TypeOf(cipher) = null;
        switch (entry.format) {
            .gameshark, .gameshark_raw, .action_replay, .action_replay_raw => {
                const v3 = entry.format == .action_replay or entry.format == .action_replay_raw;
                const encrypted = entry.format == .action_replay or entry.format == .gameshark;
                var local_keys = gs.default_keys;
                const active_keys = if (entry.catalog_id != null) &local_keys else &keys;
                try gs.compile(a, entry.code, &problem.line, v3, encrypted, game.header_code, game.rom_size, &active_keys[@intFromBool(v3)], &ops);
            },
            .codebreaker => try @import("codebreaker.zig").compile(a, entry.code, &problem.line, if (entry.catalog_id != null) &catalog_cipher else &cipher, game.crc, &ops),
        }
        if (!entry.enabled) ops.shrinkRetainingCapacity(start);
    }
    var hook: ?Operation = null;
    var count: usize = 0;
    for (ops.items) |op| {
        if (op.kind == .hook) {
            if (hook != null and hook.?.address != op.address) return error.ConflictingHooks;
            hook = op;
        } else {
            ops.items[count] = op;
            count += 1;
        }
    }
    ops.shrinkRetainingCapacity(count);
    if (hook) |op| try ops.insert(a, 0, op);
    result.active = ops.items;
}

// Resolve selections by stable ID against the currently bundled revision.
pub fn restore(gpa: std.mem.Allocator, json: []const u8, game: GameId, available: []const Entry) !Set {
    var result = empty(gpa);
    errdefer result.deinit();
    const a = result.arena.allocator();
    const saved = try std.json.parseFromSliceLeaky([]Entry, a, json, .{ .allocate = .alloc_always });
    var entries: std.ArrayList(Entry) = .empty;
    var enabled: std.StringHashMapUnmanaged(void) = .empty;
    for (saved) |entry| if (entry.catalog_id) |id| {
        if (entry.enabled) try enabled.put(a, id, {});
    };
    for (available) |item| {
        var entry = item;
        entry.catalog_id = try a.dupe(u8, item.catalog_id.?);
        entry.name = try a.dupe(u8, item.name);
        entry.code = try a.dupe(u8, item.code);
        entry.enabled = enabled.contains(item.catalog_id.?);
        try entries.append(a, entry);
    }
    for (saved) |entry| if (entry.catalog_id == null) {
        try entries.append(a, entry);
    };
    result.entries = entries.items;
    var problem: Problem = .{};
    try result.compile(&problem, game);
    return result;
}

pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, game: GameId, available: []const Entry) !Set {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return restore(gpa, "[]", game, available),
        else => return err,
    };
    defer gpa.free(bytes);
    return restore(gpa, bytes, game, available);
}

pub fn save(set: Set, io: std.Io, path: []const u8) !void {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(path).?, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, std.fs.path.basename(path), .{ .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    const w = &writer.interface;
    try w.writeByte('[');
    var first = true;
    for (set.entries) |entry| {
        if (entry.catalog_id != null and !entry.enabled) continue;
        if (!first) try w.writeByte(',');
        first = false;
        if (entry.catalog_id) |id| {
            try std.json.Stringify.value(.{ .catalog_id = id, .enabled = true }, .{}, w);
        } else try std.json.Stringify.value(entry, .{}, w);
    }
    try w.writeByte(']');
    try writer.interface.flush();
    try file.file.sync(io);
    try file.replace(io);
}

pub fn deinit(set: *Set) void {
    set.arena.deinit();
}

test "cheats compile groups atomically and freeze work RAM in order without advancing the bus" {
    const machine = try std.testing.allocator.create(@import("libzaza").Emulator);
    defer std.testing.allocator.destroy(machine);
    try machine.init(&([_]u8{0} ** 8), .{});
    const json =
        \\[{"name":"Group","format":"codebreaker","enabled":true,"code":"82000000 abcd\r\n32000001 0012\n33000003 00ef"},{"name":"Off","format":"codebreaker","enabled":false,"code":"32000000 0000"}]
    ;
    var problem: Problem = .{};
    var set = try parse(std.testing.allocator, json, &problem, .{});
    defer set.deinit();
    const cycles = machine.machine.bus.bus_cycles;
    for (0..2) |_| {
        machine.machine.bus.ewram[0] = 0;
        Operation.run(set.active, machine, 0, false);
        try std.testing.expectEqualSlices(u8, &.{ 0xcd, 0x12 }, machine.machine.bus.ewram[0..2]);
        try std.testing.expectEqual(0xef, machine.machine.bus.iwram[3]);
    }
    try std.testing.expectEqual(cycles, machine.machine.bus.bus_cycles);
    const invalid = try std.mem.replaceOwned(u8, std.testing.allocator, json, "32000001", "82000001");
    defer std.testing.allocator.free(invalid);
    try std.testing.expectError(error.UnalignedHalfword, parse(std.testing.allocator, invalid, &problem, .{}));
    try std.testing.expectEqual(2, problem.line);
}

test "cheat conditions guard logical commands, including block and slide operands" {
    const machine = try std.testing.allocator.create(@import("libzaza").Emulator);
    defer std.testing.allocator.destroy(machine);
    try machine.init(&([_]u8{0} ** 8), .{});
    const code =
        \\82000000 FFFF
        \\C2000000 0000
        \\42000002 FFFF
        \\00010003 0002
        \\B2000000 0000
        \\52000002 0004
        \\AAAAAAAA AAAA
        \\BBBB0000 0000
        \\72000000 FFFF
        \\52000008 0004
        \\12345678 9ABC
        \\DEF00000 0000
        \\A2000000 0000
        \\62000000 000F
        \\F2000000 0001
        \\22000000 0010
        \\D0000020 0003
        \\E2000000 FFFF
        \\E2000011 0002
    ;
    const entries = [_]Entry{.{ .name = "Test", .enabled = true, .format = .codebreaker, .code = code }};
    const a = std.testing.allocator;
    const json = try std.json.Stringify.valueAlloc(a, entries, .{});
    defer a.free(json);
    var problem: Problem = .{};
    var set = try parse(a, json, &problem, .{});
    defer set.deinit();
    Operation.run(set.active, machine, 3, false);
    try std.testing.expectEqualSlices(u8, &.{ 30, 0, 255, 255, 0, 0, 1, 0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 2, 0 }, machine.machine.bus.ewram[0..18]);
    Operation.run(set.active, machine, 1, false);
    try std.testing.expectEqual(31, machine.machine.bus.ewram[0]);
}

test "cheat encryption matches mGBA reference vector" {
    const Cipher = @import("codebreaker_cipher.zig");
    const c = Cipher.init(.{ .word = 0x9abc1234, .value = 0xbeef });
    const decoded = c.decrypt(.{ .word = 0x12345678, .value = 0x9abc });
    try std.testing.expectEqual(@as(u32, 0x8dd6009c), decoded.word);
    try std.testing.expectEqual(@as(u16, 0x1ba2), decoded.value);
}

test "cheat encrypted slide with master in a separate group validates cartridge and continuation" {
    const json =
        \\[{"name":"Master","format":"codebreaker","enabled":true,"code":"00000000 000A\n10000018 0007\n9ABC1234 BEEF"},{"name":"Slide","format":"codebreaker","enabled":true,"code":"0934DCC175C5\nF6CB33BE 4A96"}]
    ;
    var problem: Problem = .{};
    const crc = @import("codebreaker.zig").gameId("");
    try std.testing.expectEqual(@as(u16, 0), crc);
    var set = try parse(std.testing.allocator, json, &problem, .{ .crc = crc });
    defer set.deinit();
    try std.testing.expectEqual(2, set.active.len);
    try std.testing.expectEqual(Operation.Kind.hook, set.active[0].kind);
    try std.testing.expectEqual(@as(u32, 0x08000018), set.active[0].address);
    try std.testing.expectEqualDeep(Operation{ .address = 0x02000000, .value = 255, .repeat = 3, .stride = 2, .increment = 1 }, set.active[1]);
    try std.testing.expectError(error.WrongGameId, parse(std.testing.allocator, json, &problem, .{ .crc = 1 }));
    const clipped = try std.mem.replaceOwned(u8, std.testing.allocator, json, "\\nF6CB33BE 4A96", "");
    defer std.testing.allocator.free(clipped);
    try std.testing.expectError(error.MissingContinuation, parse(std.testing.allocator, clipped, &problem, .{ .crc = crc }));
    try std.testing.expectEqual(2, problem.entry);
}

test "cheat GameShark and Action Replay keys compile independently and survive save and restore" {
    const allocator = std.testing.allocator;
    const entries = [_]Entry{
        .{ .name = "GS stock", .enabled = true, .format = .gameshark, .code = "97A17DD4 E5491FDA" },
        .{ .name = "AR stock", .enabled = true, .format = .action_replay, .code = "540995ECCAE4E79A" },
        .{ .name = "GS seed", .enabled = false, .format = .gameshark_raw, .code = "DEADFACE 00001234" },
        .{ .name = "AR seed", .enabled = false, .format = .action_replay_raw, .code = "DEADFACE 00001234" },
        .{ .name = "GS custom key", .enabled = true, .format = .gameshark, .code = "16B3B1E3 5952CC88" },
        .{ .name = "AR custom key", .enabled = true, .format = .action_replay, .code = "D22F1835 C507A2F0" },
    };
    const json = try std.json.Stringify.valueAlloc(allocator, entries, .{});
    defer allocator.free(json);
    var problem: Problem = .{};
    var set = try parse(allocator, json, &problem, .{});
    defer set.deinit();
    try std.testing.expectEqual(4, set.active.len);
    for (set.active, [_]u32{ 0x89abcdef, 0x89abcdef, 0x12345678, 0x12345678 }) |op, expected| {
        try std.testing.expectEqual(Operation.Width.word, op.width);
        try std.testing.expectEqual(0x02000000, op.address);
        try std.testing.expectEqual(expected, op.value);
    }
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", &dir.sub_path, "cheats.json" });
    defer allocator.free(path);
    try set.save(std.testing.io, path);
    var restored = try open(allocator, std.testing.io, path, .{}, &.{});
    defer restored.deinit();
    try std.testing.expectEqualDeep(set.active, restored.active);
}

test "cheat GameShark lists and Action Replay branches slides pointers and replay operate on RAM" {
    const allocator = std.testing.allocator;
    const machine = try allocator.create(@import("libzaza").Emulator);
    defer allocator.destroy(machine);
    try machine.init(&([_]u8{0} ** 8), .{});
    const entries = [_]Entry{
        .{ .name = "GS", .enabled = true, .format = .gameshark_raw, .code = "D2000000 00000000\n30000003 DEADBEEF\n02000004 02000008" },
        .{ .name = "AR", .enabled = true, .format = .action_replay_raw, .code = "8C200004 DEADBEEF\n00000000 8220000C\n00001234 01030001\n00000000 60000000\n0020000C 000000FF\n00000000 40000000\n04200014 02000018\n40200014 00000142" },
    };
    const json = try std.json.Stringify.valueAlloc(allocator, entries, .{});
    defer allocator.free(json);
    var problem: Problem = .{};
    var set = try parse(allocator, json, &problem, .{});
    defer set.deinit();
    var replay: std.ArrayList(Operation) = .empty;
    defer replay.deinit(allocator);
    for (set.active) |op| {
        var buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "cheat-op {f}", .{std.json.fmt(op, .{})});
        try std.testing.expect(try @import("../cli/session.zig").recordedCheats(allocator, &replay, line));
    }
    const ram = &machine.machine.bus.ewram;
    Operation.run(replay.items, machine, 0, false);
    try std.testing.expectEqual(0xdeadbeef, std.mem.readInt(u32, ram[8..12], .little));
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12, 0x35, 0x12, 0x36, 0x12 }, ram[12..18]);
    try std.testing.expectEqual(0x42, ram[25]);
    ram[0] = 1;
    @memset(ram[4..18], 0);
    Operation.run(replay.items, machine, 0, false);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 255, 0 }, ram[4..14]);
}

test "cheat Action Replay errors identify their group and physical line" {
    var problem: Problem = .{};
    const json =
        \\[{"name":"Master","format":"action_replay_raw","enabled":true,"code":"45455242 001DC0DE"},{"name":"Broken","format":"action_replay_raw","enabled":true,"code":"\n00000000 82200000"}]
    ;
    try std.testing.expectError(error.WrongGameId, parse(std.testing.allocator, json, &problem, .{ .header_code = 0 }));
    try std.testing.expectError(error.MissingContinuation, parse(std.testing.allocator, json, &problem, .{ .header_code = 0x45455242 }));
    try std.testing.expectEqualDeep(Problem{ .entry = 2, .line = 2 }, problem);
}

test "cheat ROM patches decode encrypted master groups, preserve source, and report invalid operands" {
    const a = std.testing.allocator;
    const rom = [_]u8{0xff} ** 8;
    const game = GameId.fromRom(&rom);
    const json =
        \\[{"name":"GS","format":"gameshark","enabled":true,"code":"954A795E 1615DBB7"},{"name":"AR master","format":"action_replay","enabled":true,"code":"9AD8283B E4C3C321\n079EF591 9D369806"}]
    ;
    var problem: Problem = .{};
    var set = try parse(a, json, &problem, game);
    defer set.deinit();
    try std.testing.expectEqual(2, set.active.len);
    try std.testing.expectEqual(@as(u32, 0x1234), set.active[0].value);
    try set.patches.rebuild(set.arena.allocator(), &rom, set.active);
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 0x56 }, set.patches.image.?[6..]);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff }, rom[6..]);
    const incomplete =
        \\[{"name":"Master","format":"action_replay_raw","enabled":true,"code":"C4000000 00008401\n00000000 18000000"}]
    ;
    try std.testing.expectError(error.MissingContinuation, parse(a, incomplete, &problem, game));
    try std.testing.expectEqual(2, problem.line);
    const outside =
        \\[{"name":"Patch","format":"gameshark_raw","enabled":true,"code":"60000004 0000FFFF"}]
    ;
    try std.testing.expectError(error.RomPatchOutsideGame, parse(a, outside, &problem, game));
}

test "cheat device button controls only its GameShark and Action Replay writes" {
    const a = std.testing.allocator;
    const machine = try a.create(@import("libzaza").Emulator);
    defer a.destroy(machine);
    try machine.init(&([_]u8{0} ** 8), .{});
    const json =
        \\[{"name":"GS","format":"gameshark_raw","enabled":true,"code":"82100000 00000011\n82200002 00003322"},{"name":"AR","format":"action_replay_raw","enabled":true,"code":"00000000 10200004\n00000044 00000000\n00000000 12200006\n00006655 00000000\n00000000 14200008\nAABBCCDD 00000000\n0020000C 00000077"}]
    ;
    var problem: Problem = .{};
    var set = try parse(a, json, &problem, .{});
    defer set.deinit();
    const ram = machine.machine.bus.ewram[0..13];
    for ([_]bool{ false, true, true, false }) |held| {
        @memset(ram, 0);
        Operation.run(set.active, machine, 0x3ff, held);
        try std.testing.expectEqualSlices(u8, if (held) &.{ 0x11, 0, 0x22, 0x33, 0x44, 0, 0x55, 0x66, 0xdd, 0xcc, 0xbb, 0xaa } else &([_]u8{0} ** 12), ram[0..12]);
        try std.testing.expectEqual(0x77, ram[12]);
    }
    const incomplete =
        \\[{"name":"AR","format":"action_replay_raw","enabled":true,"code":"00000000 14200000"}]
    ;
    try std.testing.expectError(error.MissingContinuation, parse(a, incomplete, &problem, .{}));
}
