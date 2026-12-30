//! Bounded, read-only conditions on physical GBA work RAM.
const std = @import("std");
const gba = @import("libzaza");
const Autosplitter = @This();

pub const max_file = 128 * 1024;
const max_splits = 128;
pub const Compatibility = enum { compatible, mismatch, unknown };
pub const Identity = struct {
    hash: [32]u8,
    game_code: ?[4]u8 = null,
    revision: ?u8 = null,

    pub fn fromRom(hash: [32]u8, rom: []const u8) Identity {
        if (rom.len < 0xbe) return .{ .hash = hash };
        return .{ .hash = hash, .game_code = rom[0xac..0xb0].*, .revision = rom[0xbc] };
    }
};

const Match = struct {
    blake3: ?[]const u8 = null,
    game_code: ?[]const u8 = null,
    revision: ?u8 = null,

    fn validate(self: Match) !void {
        if (self.blake3) |hash| {
            if (hash.len != 64) return error.InvalidRomHash;
            var bytes: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, hash) catch return error.InvalidRomHash;
        }
        if (self.game_code) |code| if (code.len != 4) return error.InvalidGameCode;
    }

    fn compatibility(self: Match, rom: Identity) Compatibility {
        var matched = false;
        var unknown = false;
        if (self.blake3) |hash| {
            if (!std.ascii.eqlIgnoreCase(hash, &std.fmt.bytesToHex(rom.hash, .lower))) return .mismatch;
            matched = true;
        }
        if (self.game_code) |code| {
            if (rom.game_code) |actual| {
                if (!std.mem.eql(u8, code, &actual)) return .mismatch;
                matched = true;
            } else unknown = true;
        }
        if (self.revision) |revision| {
            if (rom.revision) |actual| {
                if (revision != actual) return .mismatch;
            } else unknown = true;
        }
        return if (matched and !unknown) .compatible else .unknown;
    }
};

// Conditions compare unsigned little-endian values after applying the mask.
// Previous-value comparisons refer to the preceding committed frame.
const ValueType = enum { u8, u16, u32 };
const MemoryWatch = struct {
    region: gba.Emulator.WorkRam,
    offset: usize,
    width: usize,
    mask: u32,

    fn compile(address_text: []const u8, kind: ValueType, requested_mask: ?u32) !MemoryWatch {
        const address = std.fmt.parseInt(u32, address_text, 0) catch return error.InvalidWatchAddress;
        const width: usize = switch (kind) {
            .u8 => 1,
            .u16 => 2,
            .u32 => 4,
        };
        const region: gba.Emulator.WorkRam = if (address >= 0x02000000 and address <= 0x02040000 - width) .ewram else if (address >= 0x03000000 and address <= 0x03008000 - width) .iwram else return error.InvalidWatchAddress;
        const base: u32 = if (region == .ewram) 0x02000000 else 0x03000000;
        const max_value: u32 = switch (kind) {
            .u8 => 0xff,
            .u16 => 0xffff,
            .u32 => 0xffffffff,
        };
        const mask = requested_mask orelse max_value;
        if (mask == 0 or mask > max_value) return error.InvalidWatchValue;
        return .{ .region = region, .offset = address - base, .width = width, .mask = mask };
    }

    fn read(self: MemoryWatch, machine: *const gba.Emulator) u32 {
        const bytes = machine.workRam(self.region)[self.offset..][0..self.width];
        const raw: u32 = switch (self.width) {
            1 => bytes[0],
            2 => std.mem.readInt(u16, bytes[0..2], .little),
            4 => std.mem.readInt(u32, bytes[0..4], .little),
            else => unreachable,
        };
        return raw & self.mask;
    }
};

const GameTime = struct {
    address: []const u8,
    type: ValueType,
    mask: ?u32 = null,
    ticks_per_second: f64,

    fn compile(self: GameTime) !GameClock {
        if (!std.math.isFinite(self.ticks_per_second) or self.ticks_per_second < 0.001 or self.ticks_per_second > 1e9) return error.InvalidGameTimeRate;
        return .{ .memory = try MemoryWatch.compile(self.address, self.type, self.mask), .ticks_per_second = self.ticks_per_second };
    }
};
const GameClock = struct {
    memory: MemoryWatch,
    ticks_per_second: f64,
};

const Rule = struct {
    address: []const u8,
    type: ValueType,
    equals: ?u32 = null,
    mask: ?u32 = null,
    not_equals: ?u32 = null,
    greater_than: ?u32 = null,
    previous_greater_than: ?u32 = null,
    changed: bool = false,

    fn compile(self: Rule, legacy: bool) !Watch {
        const memory = try MemoryWatch.compile(self.address, self.type, self.mask);
        if (legacy and (self.equals == null or self.not_equals != null or self.greater_than != null or self.previous_greater_than != null or self.changed)) return error.InvalidAutosplitterFile;
        if (self.equals == null and self.not_equals == null and self.greater_than == null and self.previous_greater_than == null and !self.changed) return error.InvalidAutosplitterFile;
        for ([_]?u32{ self.equals, self.not_equals, self.greater_than, self.previous_greater_than }) |operand| {
            if (operand) |value| if (value & ~memory.mask != 0) return error.InvalidWatchValue;
        }
        return .{
            .memory = memory,
            .equals = self.equals,
            .not_equals = self.not_equals,
            .greater_than = self.greater_than,
            .previous_greater_than = self.previous_greater_than,
            .changed = self.changed,
        };
    }
};

const Watch = struct {
    memory: MemoryWatch,
    equals: ?u32,
    not_equals: ?u32,
    greater_than: ?u32,
    previous_greater_than: ?u32,
    changed: bool,
    previous: u32 = 0,
    previous_match: bool = false,

    fn sample(self: *Watch, machine: *const gba.Emulator, baseline: bool) bool {
        const value = self.memory.read(machine);
        defer self.previous = value;
        if (self.equals) |expected| if (value != expected) return false;
        if (self.not_equals) |unexpected| if (value == unexpected) return false;
        if (self.greater_than) |threshold| if (value <= threshold) return false;
        if (self.previous_greater_than) |threshold| if (baseline or self.previous <= threshold) return false;
        if (self.changed and (baseline or value == self.previous)) return false;
        return true;
    }

    fn edge(self: *Watch, machine: *const gba.Emulator, baseline: bool) bool {
        const matches = self.sample(machine, baseline);
        defer self.previous_match = matches;
        return matches and !self.previous_match and !baseline;
    }
};

// Each array is an AND group. Any matching group satisfies the event.
const Condition = struct {
    any: []const []const Rule,
    edge: bool = false,

    fn compile(self: Condition, allocator: std.mem.Allocator, budget: *usize) !EventCondition {
        if (self.any.len == 0 or self.any.len > max_splits) return error.InvalidAutosplitterFile;
        const groups = try allocator.alloc([]Watch, self.any.len);
        for (self.any, groups) |rules, *group| {
            if (rules.len == 0 or rules.len > budget.*) return error.InvalidAutosplitterFile;
            budget.* -= rules.len;
            group.* = try allocator.alloc(Watch, rules.len);
            for (rules, group.*) |rule, *watch| watch.* = try rule.compile(false);
        }
        return .{ .groups = groups, .edge = self.edge };
    }
};

const EventCondition = struct {
    groups: [][]Watch,
    edge: bool,
    previous_match: bool = false,

    fn sample(self: *EventCondition, machine: *const gba.Emulator, baseline: bool) bool {
        var matches = false;
        for (self.groups) |group| {
            var all = true;
            for (group) |*watch| {
                // Evaluate every watch, even when another condition has failed.
                const hit = watch.sample(machine, baseline);
                all = all and hit;
            }
            matches = matches or all;
        }
        defer self.previous_match = matches;
        return matches and !baseline and (!self.edge or !self.previous_match);
    }
};

const Events = struct {
    start: ?Condition = null,
    reset: ?Condition = null,
    split: Condition,
};

const CompiledEvents = struct {
    start: ?EventCondition,
    reset: ?EventCondition,
    split: EventCondition,

    fn compile(events: Events, allocator: std.mem.Allocator) !CompiledEvents {
        var budget: usize = max_splits;
        return .{
            .start = if (events.start) |condition| try condition.compile(allocator, &budget) else null,
            .reset = if (events.reset) |condition| try condition.compile(allocator, &budget) else null,
            .split = try events.split.compile(allocator, &budget),
        };
    }
};

const File = struct {
    version: u32,
    name: []const u8,
    source: ?[]const u8 = null,
    rom: Match = .{},
    start: ?Rule = null,
    splits: ?[]const Rule = null,
    events: ?Events = null,
    game_time: ?GameTime = null,
};

const Ordered = struct { start: ?Watch, splits: []Watch };
parsed: std.json.Parsed(File),
rules: union(enum) { ordered: Ordered, repeated: CompiledEvents, clock_only },
game_clock: ?GameClock = null,
baseline: bool = true,

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Autosplitter {
    if (bytes.len > max_file) return error.AutosplitterTooLarge;
    const parsed = std.json.parseFromSlice(File, allocator, bytes, .{ .allocate = .alloc_always }) catch return error.InvalidAutosplitterFile;
    errdefer parsed.deinit();
    const file = parsed.value;
    if (file.name.len == 0 or file.name.len > 256) return error.InvalidAutosplitterFile;
    try file.rom.validate();
    const scratch = parsed.arena.allocator();
    var self: Autosplitter = .{ .parsed = parsed, .rules = undefined };
    if (file.game_time) |clock| self.game_clock = try clock.compile();
    switch (file.version) {
        1 => {
            const rules = file.splits orelse return error.InvalidAutosplitterFile;
            if (file.events != null or rules.len == 0 or rules.len > max_splits) return error.InvalidAutosplitterFile;
            const start = if (file.start) |rule| try rule.compile(true) else null;
            const splits = try scratch.alloc(Watch, rules.len);
            for (rules, splits) |rule, *watch| watch.* = try rule.compile(true);
            self.rules = .{ .ordered = .{ .start = start, .splits = splits } };
        },
        2 => {
            if (file.start != null or file.splits != null) return error.InvalidAutosplitterFile;
            if (file.events) |events| {
                self.rules = .{ .repeated = try CompiledEvents.compile(events, scratch) };
            } else if (self.game_clock != null) {
                self.rules = .clock_only;
            } else return error.InvalidAutosplitterFile;
        },
        else => return error.UnsupportedAutosplitterVersion,
    }
    return self;
}

pub fn deinit(self: *Autosplitter) void {
    self.parsed.deinit();
}

pub fn compatibility(self: *const Autosplitter, rom: Identity) Compatibility {
    return self.parsed.value.rom.compatibility(rom);
}

pub fn splitCount(self: *const Autosplitter) ?usize {
    return switch (self.rules) {
        .ordered => |rules| rules.splits.len,
        .repeated, .clock_only => null,
    };
}

pub fn gameTime(self: *const Autosplitter, machine: *const gba.Emulator) ?f64 {
    const clock = self.game_clock orelse return null;
    return @as(f64, @floatFromInt(clock.memory.read(machine))) / clock.ticks_per_second;
}

test "speedrun clock-only splitters validate the counter and its rate" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidGameTimeRate, parse(allocator,
        \\{"version":2,"name":"Clock","game_time":{"address":"0x02000020","type":"u32","ticks_per_second":0}}
    ));
    try std.testing.expectError(error.InvalidWatchAddress, parse(allocator,
        \\{"version":2,"name":"Clock","game_time":{"address":"0x04000000","type":"u32","ticks_per_second":60}}
    ));
    try std.testing.expectError(error.InvalidAutosplitterFile, parse(allocator, "{\"version\":2,\"name\":\"Clock\"}"));
}

pub const Event = enum { start, split, reset };

// Sample every rule even when it is inactive, so manual skips, undos and
// overlapping conditions never consume a stale edge from an earlier frame.
pub fn observe(self: *Autosplitter, machine: *const gba.Emulator, idle: bool, index: ?usize) ?Event {
    defer self.baseline = false;
    switch (self.rules) {
        .clock_only => return null,
        .ordered => |*rules| {
            var event: ?Event = null;
            if (rules.start) |*watch| {
                if (watch.edge(machine, self.baseline) and idle) event = .start;
            }
            for (rules.splits, 0..) |*watch, i| {
                if (watch.edge(machine, self.baseline) and index == i) event = .split;
            }
            return event;
        },
        .repeated => |*events| {
            const start = if (events.start) |*condition| condition.sample(machine, self.baseline) else false;
            const reset = if (events.reset) |*condition| condition.sample(machine, self.baseline) else false;
            const split = events.split.sample(machine, self.baseline);
            if (!idle and reset) return .reset;
            if (!idle and index != null and split) return .split;
            if (idle and start and !reset) return .start;
            return null;
        },
    }
}
