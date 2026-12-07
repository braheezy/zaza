//! BIOS selection and reset-vector startup are independent per playable image.
const std = @import("std");
const Prefs = @import("preferences.zig");
const Cartridge = @import("../cartridge/cartridge.zig");

pub fn showsStartup(prefs: *const Prefs, hash: [32]u8) bool {
    return prefs.number(hash, "bios_startup") == 1;
}

pub fn resolve(a: std.mem.Allocator, root: []const u8, prefs: *const Prefs, hash: [32]u8, launch: Cartridge.Options) !Cartridge.Options {
    var result = launch;
    result.boot = launch.boot or showsStartup(prefs, hash);
    if (launch.bios_path == null) {
        if (prefs.get(hash, "bios_image")) |id| {
            if (id.len != 64) return error.InvalidBiosId;
            for (id) |ch| if (!std.ascii.isHex(ch)) return error.InvalidBiosId;
            result.bios_path = try std.fmt.allocPrint(a, "{s}/BIOS/{s}.bin", .{ root, id });
        }
    }
    return result;
}

pub fn importImage(a: std.mem.Allocator, root: []const u8, prefs: *Prefs, hash: [32]u8, path: []const u8) !void {
    const bytes = try Cartridge.loadBios(prefs.io, a, path);
    defer a.free(@as([]const u8, bytes));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const id = std.fmt.bytesToHex(digest, .lower);
    const directory = try std.fs.path.join(a, &.{ root, "BIOS" });
    defer a.free(directory);
    const dir = try std.Io.Dir.cwd().createDirPathOpen(prefs.io, directory, .{});
    defer dir.close(prefs.io);
    var name: [68]u8 = undefined;
    const filename = try std.fmt.bufPrint(&name, "{s}.bin", .{&id});
    var output = try dir.createFileAtomic(prefs.io, filename, .{ .replace = true });
    defer output.deinit(prefs.io);
    try output.file.writeStreamingAll(prefs.io, bytes);
    try output.replace(prefs.io);
    try prefs.save(&.{.{ .rom = hash, .key = "bios_image", .value = &id }});
}

test "BIOS startup and imported firmware persist independently per game" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var prefs: Prefs = .{ .io = io, .allocator = a, .path = try std.fs.path.join(a, &.{ root, "zaza.ini" }) };
    const game = [_]u8{1} ** 32;
    const source = try std.fs.path.join(a, &.{ root, "chosen.bin" });
    const bytes = [_]u8{0x55} ** 16384;
    try tmp.dir.writeFile(io, .{ .sub_path = "chosen.bin", .data = &bytes });
    try importImage(a, root, &prefs, game, source);
    try tmp.dir.writeFile(io, .{ .sub_path = "chosen.bin", .data = "short" });
    try std.testing.expectError(error.InvalidBiosSize, importImage(a, root, &prefs, game, source));
    try prefs.reload();
    const skip = try resolve(a, root, &prefs, game, .{});
    const options = try skip.emulatorOptions(io, a);
    try std.testing.expectEqual(.cartridge, options.boot);
    try std.testing.expectEqualSlices(u8, &bytes, options.bios);
    try prefs.save(&.{.{ .rom = game, .key = "bios_startup", .value = "1" }});
    const show = try resolve(a, root, &prefs, game, .{});
    try std.testing.expectEqual(.bios, (try show.emulatorOptions(io, a)).boot);
    const other = try resolve(a, root, &prefs, [_]u8{2} ** 32, .{});
    try std.testing.expect(!other.boot and other.bios_path == null);
    const explicit = try resolve(a, root, &prefs, game, .{ .bios_path = source });
    try std.testing.expectEqualStrings(source, explicit.bios_path.?);
}
