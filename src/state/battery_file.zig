//! Optional file-backed cartridge memory. Hosts choose paths and flush timing.
const std = @import("std");
const SaveMemory = @import("../hardware/save_memory.zig");
const BatteryFile = @This();

dir: std.Io.Dir,
path: []const u8,
memory: *SaveMemory,
lock: ?std.Io.File = null,
exists: bool = false,

/// Borrow dir, path and memory until close. A missing file starts a new save.
/// Cartridges without save hardware perform no I/O. A competing writer gets
/// error.WouldBlock. The allocator is only used during this call.
pub fn open(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, memory: *SaveMemory) !BatteryFile {
    var self: BatteryFile = .{ .dir = dir, .path = path, .memory = memory };
    if (memory.kind == .none) return self;
    if (path.len == 0) return error.InvalidSaveOption;

    // A separate inode keeps the lock stable across atomic replacements.
    const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{path});
    defer allocator.free(lock_path);
    self.lock = try dir.createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    errdefer self.close(io);
    self.exists = try loadIfPresent(allocator, io, dir, path, memory);
    return self;
}

/// Read a snapshot without acquiring a writer lock. Only a missing file
/// returns false. Invalid data leaves memory unchanged.
pub fn loadIfPresent(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, memory: *SaveMemory) !bool {
    const data = dir.readFileAlloc(io, path, allocator, .limited(SaveMemory.Kind.flash128.size() + 1)) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.StreamTooLong => return error.InvalidSaveSize,
        else => return err,
    };
    defer allocator.free(data);
    try memory.load(data);
    return true;
}

/// Prepare a replacement emulator under the same lock. On commit, discard
/// the old handle without closing it. On rollback, discard the new one.
pub fn reload(self: BatteryFile, allocator: std.mem.Allocator, io: std.Io, memory: *SaveMemory) !BatteryFile {
    if (self.lock == null or memory.kind == .none) return error.NoSaveMemory;
    var next = self;
    next.memory = memory;
    next.exists = try loadIfPresent(allocator, io, self.dir, self.path, memory);
    return next;
}

/// Publish changed bytes atomically. Failed writes remain dirty for retry.
pub fn flush(self: *BatteryFile, io: std.Io) !void {
    if (self.lock == null or !self.memory.dirty) return;
    const bytes = self.memory.bytes();
    // A restored state can predate EEPROM size detection.
    if (bytes.len == 0) return;
    var file = try self.dir.createFileAtomic(io, self.path, .{ .replace = self.exists });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    if (self.exists) try file.replace(io) else try file.link(io);
    self.exists = true;
    self.memory.dirty = false;
}

/// Release the lock. Call flush first to persist pending writes.
pub fn close(self: BatteryFile, io: std.Io) void {
    if (self.lock) |lock| lock.close(io);
}

test "battery file skips clean saves, retries failed publication and reloads replacements" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = "game.sav";
    var memory: SaveMemory = .{ .kind = .sram };
    {
        var file = try open(t.allocator, io, tmp.dir, path, &memory);
        defer file.close(io);
        try file.flush(io);
        try t.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));

        memory.writeParallel(0, 42);
        // A file created since opening must not be overwritten on first flush.
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "other" });
        try t.expectError(error.PathAlreadyExists, file.flush(io));
        try t.expect(memory.dirty);
        try tmp.dir.deleteFile(io, path);
        try file.flush(io);
        try t.expect(file.exists and !memory.dirty);
        memory.writeParallel(1, 73);
        try file.flush(io);
        try t.expect(!memory.dirty);
    }
    var loaded: SaveMemory = .{ .kind = .sram };
    const reopened = try open(t.allocator, io, tmp.dir, path, &loaded);
    defer reopened.close(io);
    try t.expect(reopened.exists and !loaded.dirty);
    try t.expectEqualSlices(u8, memory.bytes(), loaded.bytes());
}

test "battery file rejects invalid sizes without leaking the lock and detects EEPROM" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = "game.sav";
    var memory: SaveMemory = .{ .kind = .eeprom };
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "bad" });
    try t.expectError(error.InvalidSaveSize, open(t.allocator, io, tmp.dir, path, &memory));
    try t.expectEqual(.eeprom, memory.kind);
    const bytes: [512]u8 = @splat(17);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = &bytes });
    var file = try open(t.allocator, io, tmp.dir, path, &memory);
    defer file.close(io);
    try t.expectEqual(.eeprom512, memory.kind);
    try t.expectEqualSlices(u8, &bytes, memory.bytes());
    // A state from before capacity detection cannot supply a valid save.
    memory = .{ .kind = .eeprom, .dirty = true };
    try file.flush(io);
    try t.expect(try loadIfPresent(t.allocator, io, tmp.dir, path, &memory));
    try t.expectEqualSlices(u8, &bytes, memory.bytes());
}

test "battery file needs no storage for a cartridge without save hardware" {
    var memory: SaveMemory = .{};
    var file = try open(std.testing.failing_allocator, std.testing.io, .cwd(), "missing/game.sav", &memory);
    defer file.close(std.testing.io);
    try file.flush(std.testing.io);
}
