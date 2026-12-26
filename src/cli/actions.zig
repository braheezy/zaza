//! Session-local, eagerly expanded input sequences shared by act and explore.
const std = @import("std");
const input = @import("libzaza").input;
const Actions = @This();

pub const Step = struct {
    frames: u32,
    buttons: input.Buttons,
    cheat_button: bool,
    inputs: []const u8 = "",
};

pub const Sequence = struct {
    steps: []const Step,
    frames: u64,

    pub fn record(self: Sequence, output: *std.Io.Writer) !void {
        for (self.steps) |step| try output.print("step {d} {s}\n", .{ step.frames, step.inputs });
    }
};

const Definition = struct {
    storage: std.heap.ArenaAllocator,
    sequence: Sequence,
};

definitions: std.StringArrayHashMapUnmanaged(Definition) = .empty,

pub fn deinit(self: *Actions, allocator: std.mem.Allocator) void {
    for (self.definitions.keys(), self.definitions.values()) |name, *definition| {
        allocator.free(name);
        definition.storage.deinit();
    }
    self.definitions.deinit(allocator);
}

pub fn define(self: *Actions, allocator: std.mem.Allocator, name: []const u8, source: []const u8) !void {
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidActionName;
    }
    var storage = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();
    const sequence = try self.compile(storage.allocator(), source);
    const entry = try self.definitions.getOrPut(allocator, name);
    if (entry.found_existing) {
        entry.value_ptr.storage.deinit();
    } else {
        errdefer _ = self.definitions.pop();
        entry.key_ptr.* = try allocator.dupe(u8, name);
    }
    entry.value_ptr.* = .{ .storage = storage, .sequence = sequence };
}

pub fn remove(self: *Actions, allocator: std.mem.Allocator, name: []const u8) !void {
    const item = self.definitions.fetchOrderedRemove(name) orelse return error.UnknownAction;
    allocator.free(item.key);
    item.value.storage.deinit();
}

pub fn list(self: *const Actions, writer: *std.Io.Writer, frame: u64) !void {
    try writer.print("ok {d} count={d}", .{ frame, self.definitions.count() });
    for (self.definitions.keys(), self.definitions.values()) |name, def| {
        try writer.print(" {s}={d}", .{ name, def.sequence.frames });
    }
    try writer.writeByte('\n');
    try writer.flush();
}

pub fn parseFrameInput(words: *std.mem.TokenIterator(u8, .any)) !struct { buttons: input.Buttons, cheat_button: bool } {
    const cheat_button = std.mem.eql(u8, words.peek() orelse "", "cheat-button");
    if (cheat_button) _ = words.next();
    return .{ .buttons = try input.parseButtons(words), .cheat_button = cheat_button };
}

// Bound expansion even when a chain of definitions multiplies earlier sequences.
const max_steps = 4096;

pub fn compile(self: *const Actions, arena: std.mem.Allocator, source: []const u8) !Sequence {
    var steps: std.ArrayList(Step) = .empty;
    var frames: u64 = 0;
    var parts = std.mem.splitScalar(u8, source, ',');
    while (parts.next()) |part| {
        const star = std.mem.indexOfScalar(u8, part, '*') orelse part.len;
        const term = std.mem.trim(u8, part[0..star], " \t\r");
        const repeat = if (star == part.len) 1 else std.fmt.parseInt(usize, std.mem.trim(u8, part[star + 1 ..], " \t\r"), 10) catch return error.InvalidRepeat;
        if (repeat == 0) return error.InvalidRepeat;
        const first = steps.items.len;
        if (first == max_steps) return error.ActionTooLong;
        if (std.mem.startsWith(u8, term, "@")) {
            const colon = std.mem.indexOfScalar(u8, term, ':') orelse term.len;
            const def = self.definitions.get(term[1..colon]) orelse return error.UnknownAction;
            var remaining = if (colon == term.len) def.sequence.frames else std.fmt.parseInt(u64, term[colon + 1 ..], 10) catch return error.InvalidActionLength;
            if (remaining == 0 or remaining > def.sequence.frames) return error.InvalidActionLength;
            for (def.sequence.steps) |original| {
                if (steps.items.len == max_steps) return error.ActionTooLong;
                var step = original;
                step.frames = @intCast(@min(remaining, original.frames));
                // Saved actions and pending candidates outlive their source definitions.
                step.inputs = try arena.dupe(u8, original.inputs);
                try steps.append(arena, step);
                remaining -= step.frames;
                if (remaining == 0) break;
            }
        } else {
            var words = std.mem.tokenizeAny(u8, term, " \t\r");
            const count = try std.fmt.parseInt(u32, words.next() orelse return error.MissingFrameCount, 10);
            if (count == 0) return error.InvalidFrameCount;
            const inputs = std.mem.trim(u8, words.rest(), " \t\r");
            const held = try parseFrameInput(&words);
            try steps.append(arena, .{ .frames = count, .buttons = held.buttons, .cheat_button = held.cheat_button, .inputs = try arena.dupe(u8, inputs) });
        }
        const size = steps.items.len - first;
        if (repeat > (max_steps - first) / size) return error.ActionTooLong;
        try steps.ensureTotalCapacity(arena, first + repeat * size);
        const group = steps.items[first..];
        for (group) |step| frames += step.frames * @as(u64, repeat);
        for (1..repeat) |_| steps.appendSliceAssumeCapacity(group);
    }
    return .{ .steps = steps.items, .frames = frames };
}
