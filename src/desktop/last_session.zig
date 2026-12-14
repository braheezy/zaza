//! One atomic checkpoint contains the cartridge recipe, player settings and native machine state.
const std = @import("std");
const Store = @import("../state/state_file.zig");
const Source = @import("../library/library_archive.zig").Source;
const Options = @import("../cartridge/cartridge.zig").Options;
const Emulator = @import("libzaza").Emulator;
const Hash = std.crypto.hash.Blake3;
const Last = @This();

pub const filename = "Last Session.zaza";
const magic = "ZAZARESUME\x01";
const max_header = 1024 * 1024;
const max_state = 2 * 1024 * 1024;

pub const PatchBase = struct {
    rom: []const u8,
    sources: []const Source,
    primary_hash: ?[40]u8 = null,
};

pub const Cartridge = struct {
    // The base ROM is first. Subsequent sources are patches in application order.
    sources: []const Source,
    options: Options,

    pub fn capture(arena: std.mem.Allocator, io: std.Io, base: []const Source, source: Source, options: Options) !Cartridge {
        const sources = try arena.alloc(Source, base.len + 1);
        const cwd = try std.process.currentPathAlloc(io, arena);
        for (sources, 0..) |*dest, i| {
            const original = if (i < base.len) base[i] else source;
            dest.* = .{
                .path = try absolute(arena, cwd, original.path),
                .member = if (original.member) |member| try arena.dupe(u8, member) else null,
            };
        }
        var owned = options;
        if (options.bios_path) |path| owned.bios_path = try absolute(arena, cwd, path);
        if (options.save.path) |path| owned.save.path = try absolute(arena, cwd, path);
        return .{ .sources = sources, .options = owned };
    }

    fn absolute(arena: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
        if (std.fs.path.isAbsolute(path)) return arena.dupe(u8, path);
        return std.fs.path.join(arena, &.{ cwd, path });
    }

    // The normal cartridge loader applies the final patch to this image.
    pub fn readPatchBase(self: Cartridge, gpa: std.mem.Allocator, io: std.Io, reading: *Source) !PatchBase {
        std.debug.assert(self.sources.len >= 2);
        reading.* = self.sources[0];
        var image = try reading.read(io, gpa, @import("libzaza").max_rom_size);
        errdefer gpa.free(image);
        const applied = self.sources[0 .. self.sources.len - 1];
        var primary_hash: ?[40]u8 = null;
        for (applied[1..], 0..) |source, i| {
            reading.* = source;
            const patch = try source.read(io, gpa, 64 * 1024 * 1024);
            defer gpa.free(patch);
            if (i == 0) {
                var hex: [40]u8 = undefined;
                _ = @import("../library/library.zig").fingerprint(patch, &hex);
                primary_hash = hex;
            }
            const next = try applyPatch(gpa, image, patch);
            gpa.free(image);
            image = next;
        }
        return .{ .rom = image, .sources = applied, .primary_hash = primary_hash };
    }
};

pub fn applyPatch(allocator: std.mem.Allocator, base: []const u8, patch: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, patch, "UPS1")) return @import("../patches/ups.zig").apply(allocator, base, patch);
    if (std.mem.startsWith(u8, patch, "BPS1")) return @import("../patches/bps.zig").apply(allocator, base, patch);
    if (std.mem.startsWith(u8, patch, "\xd6\xc3\xc4")) return @import("../patches/xdelta.zig").apply(allocator, base, patch);
    return @import("../patches/ips.zig").apply(allocator, base, patch);
}

pub const Metadata = struct {
    cartridge: Cartridge,
    paused: bool,
    stopped: bool = false,
    speed: @import("desktop_config.zig").Speed,
    battery_digest: ?[32]u8,
};

meta: Metadata,
state: []const u8,

pub fn batteryDigest(machine: *Emulator, exists: bool) ?[32]u8 {
    if (!exists) return null;
    var digest: [32]u8 = undefined;
    Hash.hash(machine.saveMemory().bytes(), &digest, .{});
    return digest;
}

pub fn gamePath(a: std.mem.Allocator, root: []const u8, hash: []const u8, ext: enum { zaza, png }) ![]const u8 {
    if (hash.len != 40) return error.InvalidGameHash;
    for (hash) |c| if (!std.ascii.isHex(c)) return error.InvalidGameHash;
    return std.fmt.allocPrint(a, "{s}/Sessions/{s}.{s}", .{ root, hash, @tagName(ext) });
}

pub fn games(a: std.mem.Allocator, io: std.Io, root: []const u8) !std.StringHashMapUnmanaged(void) {
    var result: std.StringHashMapUnmanaged(void) = .empty;
    const path = try std.fs.path.join(a, &.{ root, "Sessions" });
    const dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and entry.name.len == 45 and std.mem.endsWith(u8, entry.name, ".zaza"))
            try result.put(a, try a.dupe(u8, entry.name[0..40]), {});
    }
    return result;
}

pub fn writeGame(gpa: std.mem.Allocator, io: std.Io, root: []const u8, hash: []const u8, meta: Metadata, store: Store, machine: *Emulator, update_last: bool) !void {
    const path = try gamePath(gpa, root, hash, .zaza);
    defer gpa.free(path);
    try writeFiles(gpa, io, root, meta, store, machine, path, update_last);
    const preview = try gamePath(gpa, root, hash, .png);
    defer gpa.free(preview);
    var pixels: @import("libzaza").video.Frame = undefined;
    machine.snapshotFrame(&pixels) catch return;
    @import("../media/screenshot.zig").write(io, gpa, preview, &pixels, .replace) catch |err|
        std.log.warn("Saving session preview: {s}", .{@errorName(err)});
}

fn writeFiles(gpa: std.mem.Allocator, io: std.Io, root: []const u8, meta: Metadata, store: Store, machine: *Emulator, path: []const u8, update_last: bool) !void {
    const header = try std.json.Stringify.valueAlloc(gpa, meta, .{});
    defer gpa.free(header);
    if (header.len > max_header) return error.SessionTooLarge;
    var data: std.Io.Writer.Allocating = .init(gpa);
    defer data.deinit();
    try Store.encode(&data, store.identity, machine);
    if (data.written().len > max_state) return error.SessionTooLarge;
    var digest: [32]u8 = undefined;
    Hash.hash(header, &digest, .{});
    const parts = [_][]const u8{ magic, &digest, header, "\n", data.written() };
    try commit(io, std.fs.path.dirname(path).?, std.fs.path.basename(path), &parts);
    if (update_last) try commit(io, root, filename, &parts);
}

fn commit(io: std.Io, root: []const u8, name: []const u8, parts: []const []const u8) !void {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, root, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    for (parts) |part| try file.file.writeStreamingAll(io, part);
    try file.file.sync(io);
    try file.replace(io);
}

pub fn read(arena: std.mem.Allocator, io: std.Io, root: []const u8) !Last {
    return readPath(arena, io, try std.fs.path.join(arena, &.{ root, filename }));
}

pub fn readPath(arena: std.mem.Allocator, io: std.Io, path: []const u8) !Last {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(magic.len + 33 + max_header + max_state));
    if (!std.mem.startsWith(u8, bytes, magic) or bytes.len <= magic.len + 32) return error.InvalidLastSession;
    const payload = bytes[magic.len + 32 ..];
    const end = std.mem.indexOfScalar(u8, payload[0..@min(payload.len, max_header + 1)], '\n') orelse return error.InvalidLastSession;
    var digest: [32]u8 = undefined;
    Hash.hash(payload[0..end], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[magic.len..][0..32])) return error.DamagedSession;
    const meta = try std.json.parseFromSliceLeaky(Metadata, arena, payload[0..end], .{});
    if (meta.cartridge.sources.len == 0 or payload.len - end - 1 > max_state) return error.InvalidLastSession;
    return .{ .meta = meta, .state = payload[end + 1 ..] };
}

pub fn restore(self: Last, gpa: std.mem.Allocator, store: Store, machine: *Emulator, save_exists: bool) !void {
    if (!std.meta.eql(self.meta.battery_digest, batteryDigest(machine, save_exists))) return error.BatterySaveChanged;
    try Store.decodeWithHardware(gpa, store.identity, machine, self.state, true);
}

test "last session restores the same frame and next frame, with the original player settings" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const directory = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const rom = @embedFile("direct_sound_rom");
    const machine = try allocator.create(Emulator);
    try machine.init(rom, .{});
    machine.saveMemory().kind = .sram;
    machine.saveMemory().storage[0] = 42;
    const store = try Store.init(allocator, io, directory, machine, .sram);
    try machine.runFrame(1);
    const cartridge = try Cartridge.capture(allocator, io, &.{}, .{ .path = "pack.zip", .member = "Games/Sound.gba" }, .{ .rtc_start = 1234, .save = .{ .path = "save.sav", .kind = .sram } });
    try writeGame(gpa, io, directory, "b" ** 40, .{ .cartridge = cartridge, .speed = .half, .paused = true, .battery_digest = batteryDigest(machine, true) }, store, machine, true);
    const session = try read(allocator, io, directory);
    const hash = "a" ** 40;
    var stopped = session.meta;
    stopped.stopped = true;
    try writeGame(gpa, io, directory, hash, stopped, store, machine, false);
    const available = try games(allocator, io, directory);
    try std.testing.expect(available.contains(hash));
    try std.testing.expect(available.contains("b" ** 40));
    try std.Io.Dir.cwd().access(io, try gamePath(allocator, directory, hash, .png), .{});
    try std.testing.expect((try readPath(allocator, io, try gamePath(allocator, directory, hash, .zaza))).meta.stopped);
    try std.testing.expect(!(try read(allocator, io, directory)).meta.stopped);
    try std.testing.expectError(error.InvalidGameHash, gamePath(allocator, directory, "/" ** 40, .png));
    try std.testing.expect(session.meta.paused);
    try std.testing.expectEqual(.half, session.meta.speed);
    const saved = session.meta.cartridge;
    try std.testing.expectEqualStrings("Games/Sound.gba", saved.sources[0].member.?);
    try std.testing.expect(std.fs.path.isAbsolute(saved.sources[0].path));
    try std.testing.expect(std.fs.path.isAbsolute(saved.options.save.path.?));
    try std.testing.expectEqual(@as(i64, 1234), saved.options.rtc_start.?);
    const next = try allocator.create(Emulator);
    try next.init(rom, .{});
    next.saveMemory().kind = .sram;
    try std.testing.expectError(error.BatterySaveChanged, session.restore(gpa, store, next, false));
    try std.testing.expectError(error.BatterySaveChanged, session.restore(gpa, store, next, true));
    next.saveMemory().storage[0] = 42;
    try session.restore(gpa, store, next, true);
    try std.testing.expectEqual(machine.machine.elapsed_cycles, next.machine.elapsed_cycles);
    try machine.runFrame(2);
    try next.runFrame(2);
    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    var actual: std.Io.Writer.Allocating = .init(gpa);
    defer actual.deinit();
    try Store.encode(&expected, store.identity, machine);
    try Store.encode(&actual, store.identity, next);
    try std.testing.expectEqualSlices(u8, expected.written(), actual.written());

    const bytes = try tmp.dir.readFileAlloc(io, filename, allocator, .limited(max_header + max_state));
    bytes[magic.len] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = bytes });
    try std.testing.expectError(error.DamagedSession, read(allocator, io, directory));
}

test "last session reapplies patches in order from original files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "base.gba", .data = "ABC" });
    try tmp.dir.writeFile(io, .{ .sub_path = "first.ips", .data = "PATCH\x00\x00\x01\x00\x02xyEOF" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.ips", .data = "PATCH\x00\x00\x01\x00\x01zEOF" });
    const cartridge = try Cartridge.capture(a, io, &.{
        .{ .path = try std.fs.path.join(a, &.{ root, "base.gba" }) },
        .{ .path = try std.fs.path.join(a, &.{ root, "first.ips" }) },
    }, .{ .path = try std.fs.path.join(a, &.{ root, "second.ips" }) }, .{});
    var reading: Source = undefined;
    const base = try cartridge.readPatchBase(std.testing.allocator, io, &reading);
    defer std.testing.allocator.free(base.rom);
    try std.testing.expect(base.primary_hash != null);
    const patch = try cartridge.sources[2].read(io, a, 128);
    try std.testing.expectEqualStrings("Azy", try applyPatch(a, base.rom, patch));
}
