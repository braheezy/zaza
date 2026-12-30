//! Per-ROM profile metadata. Profile zero retains the original split and
//! autosplitter filenames, including existing attempts from older builds.
const std = @import("std");
const Profiles = @This();
const a = std.heap.page_allocator;
const max_file = 2 * 1024 * 1024;
const max_profiles = 256;

pub const Filter = struct {
    id: []const u8,
    value: []const u8,
    name: []const u8,
    label: []const u8,
};

pub const Link = struct {
    game_id: []const u8,
    game_name: []const u8,
    category_id: []const u8,
    category_name: []const u8,
    level_id: ?[]const u8 = null,
    level_name: ?[]const u8 = null,
    filters: []const Filter = &.{},
    timing: []const u8,

    pub fn matches(self: Link, other: Link) bool {
        const eql = std.mem.eql;
        if (!eql(u8, self.game_id, other.game_id) or !eql(u8, self.category_id, other.category_id) or
            !eql(u8, self.level_id orelse "", other.level_id orelse "") or !eql(u8, self.timing, other.timing) or self.filters.len != other.filters.len) return false;
        for (self.filters) |filter| {
            var found = false;
            for (other.filters) |candidate| {
                if (eql(u8, filter.id, candidate.id) and eql(u8, filter.value, candidate.value)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        return true;
    }

    pub fn categoryLabel(self: Link, allocator: std.mem.Allocator) ![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        try writer.writer.writeAll(self.category_name);
        if (self.level_name) |level| try writer.writer.print(" · {s}", .{level});
        for (self.filters) |filter| try writer.writer.print(" · {s}", .{filter.label});
        return writer.toOwnedSlice();
    }
};

pub const TimingMethod = enum(u8) { real_time, game_time };
pub const Profile = struct { id: u32, name: []const u8, link: ?Link = null, timing_method: TimingMethod = .real_time };
const Index = struct {
    version: u32 = 1,
    active: u32,
    entries: []const Profile,
};

pub const Name = struct {
    buffer: [96]u8 = undefined,
    len: usize,

    pub fn slice(self: *const Name) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub fn filename(rom: [32]u8, id: u32, suffix: []const u8) Name {
    var path: Name = .{ .len = 0 };
    path.len = ((if (id == 0)
        std.fmt.bufPrint(&path.buffer, "{x}{s}", .{ &rom, suffix })
    else
        std.fmt.bufPrint(&path.buffer, "{x}-{d}{s}", .{ &rom, id, suffix })) catch unreachable).len;
    return path;
}

parsed: std.json.Parsed(Index),

fn validName(name: []const u8) bool {
    return name.len != 0 and name.len <= 256 and std.mem.indexOfScalar(u8, name, 0) == null and std.unicode.utf8ValidateSlice(name);
}

fn validate(index: Index) !void {
    if (index.version != 1 or index.entries.len == 0 or index.entries.len > max_profiles) return error.InvalidSpeedrunProfiles;
    var has_active = false;
    var has_default = false;
    for (index.entries, 0..) |entry, i| {
        if (!validName(entry.name)) return error.InvalidSpeedrunProfiles;
        for (index.entries[0..i]) |other| {
            if (other.id == entry.id or std.ascii.eqlIgnoreCase(other.name, entry.name)) return error.InvalidSpeedrunProfiles;
        }
        has_active = has_active or entry.id == index.active;
        has_default = has_default or entry.id == 0;
    }
    if (!has_active or !has_default) return error.InvalidSpeedrunProfiles;
}

pub fn open(io: std.Io, dir: std.Io.Dir, rom: [32]u8) !Profiles {
    const name = filename(rom, 0, ".profiles.json");
    const bytes = dir.readFileAlloc(io, name.slice(), a, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => return .{ .parsed = try std.json.parseFromSlice(Index, a, "{\"version\":1,\"active\":0,\"entries\":[{\"id\":0,\"name\":\"Default\"}]}", .{}) },
        else => return err,
    };
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Index, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    try validate(parsed.value);
    return .{ .parsed = parsed };
}

pub fn deinit(self: *Profiles) void {
    self.parsed.deinit();
}

pub fn entries(self: *const Profiles) []const Profile {
    return self.parsed.value.entries;
}

pub fn find(self: *const Profiles, id: u32) ?Profile {
    for (self.entries()) |entry| if (entry.id == id) return entry;
    return null;
}

pub fn active(self: *const Profiles) Profile {
    return self.find(self.parsed.value.active).?;
}

pub fn checkName(self: *const Profiles, input: []const u8, except: ?u32) ![]const u8 {
    const name = std.mem.trim(u8, input, " \t\r\n");
    if (!validName(name)) return error.InvalidProfileName;
    for (self.entries()) |entry| {
        if (entry.id != except and std.ascii.eqlIgnoreCase(entry.name, name)) return error.DuplicateProfileName;
    }
    return name;
}

fn exists(io: std.Io, dir: std.Io.Dir, path: Name) !bool {
    dir.access(io, path.slice(), .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn nextId(self: *const Profiles, io: std.Io, dir: std.Io.Dir, rom: [32]u8) !u32 {
    if (self.entries().len >= max_profiles) return error.TooManyProfiles;
    var largest: u32 = 0;
    for (self.entries()) |entry| largest = @max(largest, entry.id);
    // Preserve files left by a prior interrupted transaction or copied manually.
    var id = largest;
    while (true) {
        id = std.math.add(u32, id, 1) catch return error.TooManyProfiles;
        if (try exists(io, dir, filename(rom, id, ".lss"))) continue;
        if (try exists(io, dir, filename(rom, id, ".autosplit.json"))) continue;
        return id;
    }
}

fn commit(self: *Profiles, io: std.Io, dir: std.Io.Dir, rom: [32]u8, next: Index) !void {
    try validate(next);
    const bytes = try std.json.Stringify.valueAlloc(a, next, .{});
    defer a.free(bytes);
    if (bytes.len > max_file) return error.ProfileMetadataTooLarge;
    const parsed = try std.json.parseFromSlice(Index, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const name = filename(rom, 0, ".profiles.json");
    var file = try dir.createFileAtomic(io, name.slice(), .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
    self.parsed.deinit();
    self.parsed = parsed;
}

pub fn select(self: *Profiles, io: std.Io, dir: std.Io.Dir, rom: [32]u8, id: u32) !void {
    if (self.find(id) == null) return error.ProfileNotFound;
    var next = self.parsed.value;
    next.active = id;
    try self.commit(io, dir, rom, next);
}

pub fn add(self: *Profiles, io: std.Io, dir: std.Io.Dir, rom: [32]u8, profile: Profile) !void {
    const list = try a.alloc(Profile, self.entries().len + 1);
    defer a.free(list);
    @memcpy(list[0..self.entries().len], self.entries());
    list[list.len - 1] = profile;
    try self.commit(io, dir, rom, .{ .active = profile.id, .entries = list });
}

pub fn updateActive(self: *Profiles, io: std.Io, dir: std.Io.Dir, rom: [32]u8, profile: Profile) !void {
    if (profile.id != self.active().id) return error.ProfileNotFound;
    const list = try a.dupe(Profile, self.entries());
    defer a.free(list);
    for (list) |*entry| {
        if (entry.id == profile.id) entry.* = profile;
    }
    try self.commit(io, dir, rom, .{ .active = profile.id, .entries = list });
}
