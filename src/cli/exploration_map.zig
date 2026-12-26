//! Agent annotations live outside the emulator, including across checkpoint restores.
const std = @import("std");
const Map = @This();
const Words = std.mem.TokenIterator(u8, .any);
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

const Kind = enum { mark, note, north, east, south, west };
const directions = [_]Kind{ .north, .east, .south, .west };

const Point = struct {
    x: i32,
    y: i32,

    fn parse(words: *Words) !Point {
        return .{ .x = try coordinate(words), .y = try coordinate(words) };
    }

    fn coordinate(words: *Words) !i32 {
        return std.fmt.parseInt(i32, words.next() orelse return error.MissingCoordinate, 10) catch return error.InvalidCoordinate;
    }

    fn neighbor(p: Point, direction: Kind) ?Point {
        var q = p;
        switch (direction) {
            .north => q.y = std.math.sub(i32, p.y, 1) catch return null,
            .east => q.x = std.math.add(i32, p.x, 1) catch return null,
            .south => q.y = std.math.add(i32, p.y, 1) catch return null,
            .west => q.x = std.math.sub(i32, p.x, 1) catch return null,
            else => unreachable,
        }
        return q;
    }
};

pub const Origin = struct {
    frame: u64,
    candidate: ?usize = null,
    screen: ?[]const u8 = null,
};

const Entry = struct {
    area: []const u8,
    point: Point,
    kind: Kind,
    value: []const u8,
    origin: Origin,

    fn validate(entry: Entry) !void {
        try checkArea(entry.area);
        if (entry.value.len == 0 or !std.unicode.utf8ValidateSlice(entry.value)) return error.InvalidAnnotation;
        if (entry.kind != .mark and entry.kind != .note) {
            if (!std.mem.eql(u8, entry.value, "open") and !std.mem.eql(u8, entry.value, "blocked")) return error.InvalidPathStatus;
            if (entry.point.neighbor(entry.kind) == null) return error.InvalidCoordinate;
        }
    }

    fn free(entry: Entry, allocator: Allocator) void {
        allocator.free(entry.area);
        allocator.free(entry.value);
        if (entry.origin.screen) |screen| allocator.free(screen);
    }
};

const File = struct { version: u32, rom_blake3: []const u8, entries: []const Entry };

fn checkArea(area: []const u8) !void {
    if (area.len == 0 or area.len > 64) return error.InvalidArea;
    for (area) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidArea;
}

fn key(buffer: *[112]u8, area: []const u8, point: Point, kind: Kind) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}:{d}:{d}:{s}", .{ area, point.x, point.y, @tagName(kind) }) catch unreachable;
}

entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,

pub fn deinit(self: *Map, allocator: Allocator) void {
    for (self.entries.keys(), self.entries.values()) |name, entry| {
        allocator.free(name);
        entry.free(allocator);
    }
    self.entries.deinit(allocator);
}

fn put(self: *Map, allocator: Allocator, entry: Entry, replace: bool) !void {
    try entry.validate();
    var buffer: [112]u8 = undefined;
    const name = key(&buffer, entry.area, entry.point, entry.kind);
    var copy = entry;
    copy.area = try allocator.dupe(u8, entry.area);
    errdefer allocator.free(copy.area);
    copy.value = try allocator.dupe(u8, entry.value);
    errdefer allocator.free(copy.value);
    if (entry.origin.screen) |screen| copy.origin.screen = try allocator.dupe(u8, screen);
    errdefer if (copy.origin.screen) |screen| allocator.free(screen);
    if (self.entries.getPtr(name)) |old| {
        if (!replace) return error.DuplicateMapEntry;
        old.free(allocator);
        old.* = copy;
    } else {
        const owned = try allocator.dupe(u8, name);
        errdefer allocator.free(owned);
        try self.entries.put(allocator, owned, copy);
    }
}

fn save(self: *const Map, io: std.Io, path: []const u8, rom: []const u8) !void {
    var output = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = false });
    defer output.deinit(io);
    var buffer: [4096]u8 = undefined;
    var file = output.file.writer(io, &buffer);
    try std.json.Stringify.value(File{ .version = 1, .rom_blake3 = rom, .entries = self.entries.values() }, .{}, &file.interface);
    try file.interface.flush();
    try output.link(io);
}

fn load(self: *Map, init: std.process.Init, scratch: Allocator, path: []const u8, rom: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, scratch, .limited(64 * 1024 * 1024));
    const file = try std.json.parseFromSliceLeaky(File, scratch, bytes, .{});
    if (file.version != 1) return error.UnsupportedMapVersion;
    if (!std.mem.eql(u8, file.rom_blake3, rom)) return error.MapRomMismatch;
    var next: Map = .{};
    errdefer next.deinit(init.gpa);
    for (file.entries) |entry| try next.put(init.gpa, entry, false);
    self.deinit(init.gpa);
    self.* = next;
}

// A breadth-first search over known outgoing edges. Never assume a reverse edge.
fn route(self: *const Map, scratch: Allocator, area: []const u8, start: Point, goal: Point) ![]const Kind {
    const Node = struct { point: Point, parent: usize, via: Kind };
    var queue: std.ArrayList(Node) = .empty;
    var seen: std.AutoHashMapUnmanaged(Point, void) = .empty;
    try queue.append(scratch, .{ .point = start, .parent = 0, .via = undefined });
    try seen.put(scratch, start, {});
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const point = queue.items[i].point;
        if (std.meta.eql(point, goal)) {
            var result: std.ArrayList(Kind) = .empty;
            while (i != 0) : (i = queue.items[i].parent) try result.append(scratch, queue.items[i].via);
            std.mem.reverse(Kind, result.items);
            return result.items;
        }
        for (directions) |dir| {
            var buffer: [112]u8 = undefined;
            const edge = self.entries.get(key(&buffer, area, point, dir)) orelse continue;
            if (!std.mem.eql(u8, edge.value, "open")) continue;
            const dest = point.neighbor(dir).?;
            if ((try seen.getOrPut(scratch, dest)).found_existing) continue;
            try queue.append(scratch, .{ .point = dest, .parent = i, .via = dir });
        }
    }
    return error.NoKnownRoute;
}

fn reply(out: *Writer, frame: u64, data: anytype) !void {
    try out.print("ok {d} ", .{frame});
    try std.json.Stringify.value(data, .{ .emit_null_optional_fields = false }, out);
    try out.writeByte('\n');
    try out.flush();
}

const Command = enum { mark, note, path, forget, show, route, save, load };

pub fn run(self: *Map, init: std.process.Init, args: []const u8, rom: []const u8, origin: Origin, out: *Writer) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var words = std.mem.tokenizeAny(u8, args, " \t\r");
    const cmd = std.meta.stringToEnum(Command, words.next() orelse "") orelse return error.InvalidMapCommand;
    if (origin.candidate != null and cmd != .mark and cmd != .note and cmd != .path) return error.InvalidCandidateQuery;
    if (cmd == .save or cmd == .load) {
        const path = std.mem.trim(u8, words.rest(), " \t\r");
        if (path.len == 0) return error.MissingMapPath;
        if (cmd == .save) try self.save(init.io, path, rom) else try self.load(init, scratch, path, rom);
        return reply(out, origin.frame, .{ .count = self.entries.count() });
    }

    const area = words.next() orelse return error.MissingArea;
    try checkArea(area);
    if (cmd == .show) {
        const center = if (words.peek() != null) try Point.parse(&words) else null;
        const radius = if (center != null) try std.fmt.parseInt(u32, words.next() orelse "0", 10) else 0;
        if (words.next() != null) return error.UnexpectedArgument;
        var matches: std.ArrayList(Entry) = .empty;
        for (self.entries.values()) |entry| {
            if (!std.mem.eql(u8, area, entry.area)) continue;
            if (center) |p| {
                if (@abs(@as(i64, entry.point.x) - p.x) > radius or @abs(@as(i64, entry.point.y) - p.y) > radius) continue;
            }
            try matches.append(scratch, entry);
        }
        return reply(out, origin.frame, .{ .entries = matches.items });
    }

    const point = try Point.parse(&words);
    if (cmd == .route) {
        const goal = try Point.parse(&words);
        if (words.next() != null) return error.UnexpectedArgument;
        const steps = try self.route(scratch, area, point, goal);
        return reply(out, origin.frame, .{ .steps = steps });
    }
    const kind: Kind = switch (cmd) {
        .mark => .mark,
        .note => .note,
        .path, .forget => std.meta.stringToEnum(Kind, words.next() orelse "") orelse return error.InvalidMapKind,
        else => unreachable,
    };
    if (cmd == .forget) {
        if (words.next() != null) return error.UnexpectedArgument;
        var buffer: [112]u8 = undefined;
        const item = self.entries.fetchOrderedRemove(key(&buffer, area, point, kind)) orelse return error.NoMapEntry;
        init.gpa.free(item.key);
        item.value.free(init.gpa);
    } else {
        if (cmd == .path and (kind == .mark or kind == .note)) return error.InvalidMapKind;
        const value = std.mem.trim(u8, words.rest(), " \t\r");
        try self.put(init.gpa, .{ .area = area, .point = point, .kind = kind, .value = value, .origin = origin }, true);
    }
    return reply(out, origin.frame, .{ .count = self.entries.count() });
}
