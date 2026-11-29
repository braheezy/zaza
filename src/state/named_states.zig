//! Each visible directory is a complete state and preview. The timestamp and
//! random identifier stay stable on rename. Encoded names cannot escape the folder.
const std = @import("std");
const Store = @import("state_file.zig");
const Emulator = @import("libzaza").Emulator;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const encoding = std.base64.url_safe_no_pad;
pub const Entry = struct {
    dir: []const u8,
    name: []const u8,
    timestamp: i64,
    fn newest(_: void, a: Entry, b: Entry) bool {
        return a.timestamp > b.timestamp;
    }
};

fn filename(arena: Allocator, prefix: []const u8, input: []const u8) ![]const u8 {
    const name = std.mem.trim(u8, input, " \t\r\n");
    if (name.len == 0 or name.len > 150 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidStateName;
    for (name) |c| if (std.ascii.isControl(c)) return error.InvalidStateName;
    var buf: [200]u8 = undefined;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, encoding.Encoder.encode(&buf, name) });
}

pub fn list(arena: Allocator, io: Io, store: Store) ![]Entry {
    const dir = Io.Dir.cwd().openDir(io, store.directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    var rows: std.ArrayList(Entry) = .empty;
    while (try it.next(io)) |item| {
        if (item.kind != .directory) continue;
        var parts = std.mem.splitScalar(u8, item.name, '.');
        const stamp = std.fmt.parseInt(i64, parts.next().?, 10) catch continue;
        const id = parts.next() orelse continue;
        if (id.len != 16) continue;
        _ = std.fmt.parseInt(u64, id, 16) catch continue;
        const encoded = parts.next() orelse continue;
        if (encoded.len > 200 or parts.next() != null) continue;
        const size = encoding.Decoder.calcSizeForSlice(encoded) catch continue;
        const name = try arena.alloc(u8, size);
        encoding.Decoder.decode(name, encoded) catch continue;
        if (!std.unicode.utf8ValidateSlice(name)) continue;
        try rows.append(arena, .{ .dir = try arena.dupe(u8, item.name), .name = name, .timestamp = stamp });
    }
    std.mem.sort(Entry, rows.items, {}, Entry.newest);
    return rows.items;
}

pub fn create(arena: Allocator, io: Io, store: Store, machine: *Emulator, name: []const u8) !void {
    var random: [8]u8 = undefined;
    io.random(&random);
    const prefix = try std.fmt.allocPrint(arena, "{d}.{x}", .{ @divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms), &random });
    const destination = try filename(arena, prefix, name);
    const root = try Io.Dir.cwd().createDirPathOpen(io, store.directory, .{});
    defer root.close(io);
    const temp = try std.fmt.allocPrint(arena, ".creating-{s}", .{prefix});
    try root.createDir(io, temp, .default_dir);
    errdefer root.deleteTree(io, temp) catch {};
    {
        const dir = try root.openDir(io, temp, .{});
        defer dir.close(io);
        try store.writeState(dir, "game.state", arena, io, machine);
        var frame: @import("libzaza").video.Frame = undefined;
        machine.snapshotFrame(&frame) catch {
            frame = machine.machine.rendered_frame;
        };
        const file = try dir.createFile(io, "preview.png", .{ .exclusive = true });
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var writer = file.writer(io, &buf);
        try @import("../media/png.zig").write(&writer.interface, arena, &frame);
        try writer.interface.flush();
        try file.sync(io);
    }
    try root.rename(temp, root, destination, io);
}

pub fn rename(arena: Allocator, io: Io, store: Store, entry: Entry, name: []const u8) !void {
    const split = std.mem.lastIndexOfScalar(u8, entry.dir, '.').?;
    const destination = try filename(arena, entry.dir[0..split], name);
    if (std.mem.eql(u8, destination, entry.dir)) return;
    const dir = try Io.Dir.cwd().openDir(io, store.directory, .{});
    defer dir.close(io);
    try dir.rename(entry.dir, dir, destination, io);
}

pub fn remove(arena: Allocator, io: Io, store: Store, entry: Entry) !void {
    const root = try Io.Dir.cwd().openDir(io, store.directory, .{});
    defer root.close(io);
    var random: [8]u8 = undefined;
    io.random(&random);
    const trash = try std.fmt.allocPrint(arena, ".deleting-{x}", .{&random});
    try root.rename(entry.dir, root, trash, io);
    try root.deleteTree(io, trash);
}

pub fn load(arena: Allocator, io: Io, store: Store, entry: Entry, machine: *Emulator) !void {
    const path = try std.fs.path.join(arena, &.{ store.directory, entry.dir });
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    try store.readState(dir, "game.state", arena, io, machine);
}

test "named states keep duplicate names independent and survive rename, load and deletion" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const machine = try a.create(Emulator);
    try machine.init(&([_]u8{0} ** 8), .{});
    var store = try Store.init(a, io, root, machine, .none);
    try store.save(a, io, 0, machine);
    machine.machine.cpu.registers[1] = 123;
    try create(a, io, store, machine, "../Café <A>");
    try create(a, io, store, machine, "../Café <A>");
    const rows = try list(a, io, store);
    try std.testing.expectEqual(2, rows.len);
    try rename(a, io, store, rows[0], "After battle");
    try remove(a, io, store, rows[1]);
    const kept = try list(a, io, store);
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings("After battle", kept[0].name);
    try std.testing.expectEqual(rows[0].timestamp, kept[0].timestamp);
    const png = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ store.directory, kept[0].dir, "preview.png" }), a, .limited(256 * 1024));
    try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    try store.load(a, io, 0, machine);
    try std.testing.expectEqual(0, machine.machine.cpu.registers[1]);
    try load(a, io, store, kept[0], machine);
    try std.testing.expectEqual(123, machine.machine.cpu.registers[1]);
}
