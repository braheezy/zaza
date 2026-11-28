const std = @import("std");
pub const Operation = @import("cheat_operation.zig");
const Set = @This();
const max_bytes = 512 * 1024;

pub const Format = enum {
    codebreaker,
    fn decode(format: Format, line: []const u8) !Operation {
        return switch (format) {
            .codebreaker => @import("codebreaker.zig").decode(line),
        };
    }
};

pub const Entry = struct { name: []const u8, format: Format, code: []const u8, enabled: bool };
pub const Problem = struct { entry: usize = 0, line: usize = 0 };

arena: std.heap.ArenaAllocator,
entries: []const Entry = &.{},
active: []const Operation = &.{},

pub fn empty(gpa: std.mem.Allocator) Set {
    return .{ .arena = .init(gpa) };
}

pub fn parse(gpa: std.mem.Allocator, json: []const u8, problem: *Problem) !Set {
    if (json.len > max_bytes) return error.CheatListTooLarge;
    var result = empty(gpa);
    errdefer result.deinit();
    const a = result.arena.allocator();
    result.entries = try std.json.parseFromSliceLeaky([]Entry, a, json, .{ .allocate = .alloc_always });
    var ops: std.ArrayList(Operation) = .empty;
    for (result.entries, 1..) |entry, n| {
        problem.* = .{ .entry = n };
        if (std.mem.trim(u8, entry.name, " \t\r\n").len == 0) return error.MissingCheatName;
        var lines = std.mem.splitScalar(u8, entry.code, '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            problem.line += 1;
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            const op = try entry.format.decode(trimmed);
            if (entry.enabled) try ops.append(a, op);
            count += 1;
        }
        if (count == 0) return error.MissingCheatCode;
    }
    result.active = ops.items;
    return result;
}

pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Set {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return empty(gpa),
        else => return err,
    };
    defer gpa.free(bytes);
    var problem: Problem = .{};
    return parse(gpa, bytes, &problem);
}

pub fn save(set: Set, io: std.Io, path: []const u8) !void {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(path).?, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, std.fs.path.basename(path), .{ .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    try std.json.Stringify.value(set.entries, .{}, &writer.interface);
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
    var set = try parse(std.testing.allocator, json, &problem);
    defer set.deinit();
    const cycles = machine.machine.bus.bus_cycles;
    for (0..2) |_| {
        machine.machine.bus.ewram[0] = 0;
        for (set.active) |op| op.apply(machine);
        try std.testing.expectEqualSlices(u8, &.{ 0xcd, 0x12 }, machine.machine.bus.ewram[0..2]);
        try std.testing.expectEqual(0xef, machine.machine.bus.iwram[3]);
    }
    try std.testing.expectEqual(cycles, machine.machine.bus.bus_cycles);
    const invalid = try std.mem.replaceOwned(u8, std.testing.allocator, json, "32000001", "72000001");
    defer std.testing.allocator.free(invalid);
    try std.testing.expectError(error.UnsupportedCodeBreakerType, parse(std.testing.allocator, invalid, &problem));
    try std.testing.expectEqual(2, problem.line);
    try std.testing.expectError(error.WorkRamOnly, Format.codebreaker.decode("84000000 0001"));
    try std.testing.expectError(error.UnalignedHalfword, Format.codebreaker.decode("82000001 0001"));
}
