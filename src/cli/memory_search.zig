//! Session-local observations survive restores so alternative routes can be compared.
const std = @import("std");
const Emulator = @import("libzaza").Emulator;
const Search = @This();

const Candidate = struct { address: u32, before: u32, after: u32 };
const Width = enum(u8) { u8 = 1, u16 = 2, u32 = 4 };
const Filter = enum { changed, unchanged, increased, decreased };

items: std.ArrayList(Candidate) = .empty,
width: ?Width = null,

pub const Request = union(enum) {
    start: Width,
    filter: Filter,
    equal: u32,
    list: usize,

    pub fn parse(words: *std.mem.TokenIterator(u8, .any)) !Request {
        const name = words.next() orelse return error.MissingSearchOperation;
        const request: Request = if (std.mem.eql(u8, name, "start"))
            .{ .start = std.meta.stringToEnum(Width, words.next() orelse "u8") orelse return error.InvalidSearchWidth }
        else if (std.mem.eql(u8, name, "list"))
            .{ .list = try std.fmt.parseInt(usize, words.next() orelse "0", 10) }
        else if (std.mem.eql(u8, name, "equal"))
            .{ .equal = try std.fmt.parseInt(u32, words.next() orelse return error.MissingValue, 0) }
        else
            .{ .filter = std.meta.stringToEnum(Filter, name) orelse return error.UnknownSearchOperation };
        if (words.next() != null) return error.UnexpectedArgument;
        return request;
    }
};

pub fn deinit(self: *Search, allocator: std.mem.Allocator) void {
    self.items.deinit(allocator);
}

fn read(width: Width, bytes: []const u8) u32 {
    return switch (width) {
        .u8 => bytes[0],
        .u16 => std.mem.readInt(u16, bytes[0..2], .little),
        .u32 => std.mem.readInt(u32, bytes[0..4], .little),
    };
}

pub fn apply(self: *Search, allocator: std.mem.Allocator, machine: *const Emulator, request: Request) !void {
    const ewram = machine.workRam(.ewram);
    const iwram = machine.workRam(.iwram);
    if (request == .start) {
        const stride = @intFromEnum(request.start);
        try self.items.ensureTotalCapacityPrecise(allocator, (ewram.len + iwram.len) / stride);
        self.items.clearRetainingCapacity();
        self.width = request.start;
        for ([_][]const u8{ ewram, iwram }, [_]u32{ 0x02000000, 0x03000000 }) |region, base| {
            var offset: usize = 0;
            while (offset < region.len) : (offset += stride) {
                const value = read(request.start, region[offset..]);
                self.items.appendAssumeCapacity(.{ .address = base + @as(u32, @intCast(offset)), .before = value, .after = value });
            }
        }
        return;
    }
    const width = self.width orelse return error.NoMemorySearch;
    if (request == .list) return;
    if (request == .equal and request.equal > switch (width) {
        .u8 => @as(u32, 0xff),
        .u16 => @as(u32, 0xffff),
        .u32 => std.math.maxInt(u32),
    }) return error.ValueOutOfRange;

    // Compact in address order. Only retained values become the next baseline.
    var kept: usize = 0;
    for (self.items.items) |item| {
        const region = if (item.address < 0x03000000) ewram else iwram;
        const value = read(width, region[item.address & 0x00ffffff ..]);
        const matches = switch (request) {
            .filter => |filter| switch (filter) {
                .changed => value != item.after,
                .unchanged => value == item.after,
                .increased => value > item.after,
                .decreased => value < item.after,
            },
            .equal => |target| value == target,
            else => unreachable,
        };
        if (!matches) continue;
        self.items.items[kept] = .{ .address = item.address, .before = item.after, .after = value };
        kept += 1;
    }
    self.items.shrinkRetainingCapacity(kept);
}

pub fn reply(self: *const Search, writer: *std.Io.Writer, frame: u64, request: Request) !void {
    const items = self.items.items;
    try writer.print("ok {d} count={d}", .{ frame, items.len });
    if (request != .start) {
        const offset = if (request == .list) @min(request.list, items.len) else 0;
        const page = items[offset..][0..@min(16, items.len - offset)];
        for (page) |item| try writer.print(" 0x{x:0>8}={d}->{d}", .{ item.address, item.before, item.after });
        if (offset + page.len < items.len) try writer.print(" next={d}", .{offset + page.len});
    }
    try writer.writeByte('\n');
    try writer.flush();
}
