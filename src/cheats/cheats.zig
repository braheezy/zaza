const std = @import("std");
pub const Operation = @import("cheat_operation.zig");
const Set = @This();
const max_bytes = 512 * 1024;

pub const Format = enum {
    codebreaker,
};

pub const Entry = struct { catalog_id: ?[]const u8 = null, name: []const u8 = "", format: Format = .codebreaker, code: []const u8 = "", enabled: bool };
pub const Problem = struct { entry: usize = 0, line: usize = 0 };

arena: std.heap.ArenaAllocator,
entries: []const Entry = &.{},
active: []const Operation = &.{},

pub fn empty(gpa: std.mem.Allocator) Set {
    return .{ .arena = .init(gpa) };
}

pub fn parse(gpa: std.mem.Allocator, json: []const u8, problem: *Problem, crc: ?u16) !Set {
    if (json.len > max_bytes) return error.CheatListTooLarge;
    var result = empty(gpa);
    errdefer result.deinit();
    const a = result.arena.allocator();
    result.entries = try std.json.parseFromSliceLeaky([]Entry, a, json, .{ .allocate = .alloc_always });
    try result.compile(problem, crc);
    return result;
}

fn compile(result: *Set, problem: *Problem, crc: ?u16) !void {
    const a = result.arena.allocator();
    var cipher: ?@import("codebreaker_cipher.zig") = null;
    var ops: std.ArrayList(Operation) = .empty;
    for (result.entries, 1..) |entry, n| {
        problem.* = .{ .entry = n };
        if (std.mem.trim(u8, entry.name, " \t\r\n").len == 0) return error.MissingCheatName;
        const start = ops.items.len;
        var catalog_cipher: @TypeOf(cipher) = null;
        switch (entry.format) {
            .codebreaker => try @import("codebreaker.zig").compile(a, entry.code, &problem.line, if (entry.catalog_id != null) &catalog_cipher else &cipher, crc, &ops),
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
pub fn restore(gpa: std.mem.Allocator, json: []const u8, crc: u16, available: []const Entry) !Set {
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
    try result.compile(&problem, crc);
    return result;
}

pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, crc: u16, available: []const Entry) !Set {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return restore(gpa, "[]", crc, available),
        else => return err,
    };
    defer gpa.free(bytes);
    return restore(gpa, bytes, crc, available);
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
    var set = try parse(std.testing.allocator, json, &problem, null);
    defer set.deinit();
    const cycles = machine.machine.bus.bus_cycles;
    for (0..2) |_| {
        machine.machine.bus.ewram[0] = 0;
        Operation.run(set.active, machine, 0);
        try std.testing.expectEqualSlices(u8, &.{ 0xcd, 0x12 }, machine.machine.bus.ewram[0..2]);
        try std.testing.expectEqual(0xef, machine.machine.bus.iwram[3]);
    }
    try std.testing.expectEqual(cycles, machine.machine.bus.bus_cycles);
    const invalid = try std.mem.replaceOwned(u8, std.testing.allocator, json, "32000001", "82000001");
    defer std.testing.allocator.free(invalid);
    try std.testing.expectError(error.UnalignedHalfword, parse(std.testing.allocator, invalid, &problem, null));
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
    var set = try parse(a, json, &problem, null);
    defer set.deinit();
    Operation.run(set.active, machine, 3);
    try std.testing.expectEqualSlices(u8, &.{ 30, 0, 255, 255, 0, 0, 1, 0, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 2, 0 }, machine.machine.bus.ewram[0..18]);
    Operation.run(set.active, machine, 1);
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
    var set = try parse(std.testing.allocator, json, &problem, crc);
    defer set.deinit();
    try std.testing.expectEqual(2, set.active.len);
    try std.testing.expectEqual(Operation.Kind.hook, set.active[0].kind);
    try std.testing.expectEqual(@as(u32, 0x08000018), set.active[0].address);
    try std.testing.expectEqualDeep(Operation{ .address = 0x02000000, .value = 255, .repeat = 3, .stride = 2, .increment = 1 }, set.active[1]);
    try std.testing.expectError(error.WrongGameId, parse(std.testing.allocator, json, &problem, 1));
    const clipped = try std.mem.replaceOwned(u8, std.testing.allocator, json, "\\nF6CB33BE 4A96", "");
    defer std.testing.allocator.free(clipped);
    try std.testing.expectError(error.MissingContinuation, parse(std.testing.allocator, clipped, &problem, crc));
    try std.testing.expectEqual(2, problem.entry);
}
