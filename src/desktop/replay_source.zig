//! A native checkpoint replay or a foreign movie loaded into an isolated player.
const std = @import("std");
const gba = @import("libzaza");
const Replay = @import("shared_replay.zig");
const Bk2 = @import("../cli/bk2.zig");
const Cartridge = @import("../cartridge/cartridge.zig");
const Allocator = std.mem.Allocator;

pub const File = union(enum) {
    native: Replay.Bundle,
    movie: Bk2.Movie,

    pub fn open(a: Allocator, io: std.Io, path: []const u8) !File {
        if (std.ascii.endsWithIgnoreCase(path, ".bk2")) return .{ .movie = try Bk2.Movie.open(a, io, path) };
        return .{ .native = try Replay.Bundle.open(a, io, path) };
    }

    pub fn info(self: File) Info {
        return switch (self) {
            .native => |bundle| .{ .title = bundle.manifest.title, .game = bundle.manifest.game, .frames = bundle.frames, .identity = bundle.manifest.identity(), .display = bundle.manifest.display },
            .movie => |movie| .{ .title = movie.title, .game = if (movie.header.game.len != 0) movie.header.game else movie.title, .frames = movie.inputs.frames.len, .identity = movie.identity(), .core = movie.header.core },
        };
    }

    /// A BK2's inputs can be played immediately. It has no reference endpoint
    /// hash, so the native ZIP's framebuffer verification is never implied.
    pub fn player(self: File, a: Allocator, io: std.Io, rom: []const u8, options: Cartridge.Options, native_boot: gba.Options) !Replay.Player {
        return switch (self) {
            .native => |bundle| Replay.Player.init(a, bundle, rom, native_boot),
            .movie => |movie| player: {
                if (options.save.path != null) return error.ReplayRequiresIsolatedSave;
                const started = try movie.start(a, io, rom, options, false);
                break :player Replay.Player.fromMovie(a, started.machine, movie.inputs.frames);
            },
        };
    }

    pub fn firmwareNotice(self: File, a: Allocator, io: std.Io, options: Cartridge.Options) ![]const u8 {
        const movie = switch (self) {
            .movie => |movie| movie,
            .native => return "",
        };
        const boot = try options.emulatorOptions(io, a);
        const matches = movie.firmwareMatches(boot.bios) orelse
            return "The movie does not identify its BIOS by SHA-1.";
        return if (matches)
            "The selected BIOS matches the recorded firmware SHA-1."
        else
            "The selected BIOS differs from the recorded firmware.";
    }
};

pub const Info = struct {
    title: []const u8,
    game: []const u8,
    frames: u64,
    identity: Replay.Identity,
    display: ?Replay.Display = null,
    core: []const u8 = "",
};

pub fn isMoviePath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".bk2");
}

pub fn isReplayPath(path: []const u8) bool {
    return isMoviePath(path) or std.ascii.endsWithIgnoreCase(path, ".zip");
}

test "direct BK2 replay finds the exact ROM and plays every original frame" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const rom = "\xfe\xff\xff\xea" ** 64;
    try tmp.dir.writeFile(io, .{ .sub_path = "Game.gba", .data = rom });
    try tmp.dir.writeFile(io, .{ .sub_path = "Game.sav", .data = "existing save" });
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(rom, &hash, .{});
    const header = try std.fmt.allocPrint(a, "Platform GBA\nGameName Game\nCore VBA-Next\nSHA1 {s}\n", .{&std.fmt.bytesToHex(hash, .upper)});
    {
        const handle = try tmp.dir.createFile(io, "Movie.bk2", .{});
        defer handle.close(io);
        var archive: @import("zip_writer.zig") = .{ .a = a, .file = handle, .io = io };
        try archive.add("Header.txt", .{ .bytes = header });
        try archive.add("Input Log.txt", .{ .bytes = "[Input]\nLogKey:#Up|Down|Left|Right|Start|Select|B|A|L|R|Power|\n|...........|\n|...R...Alr.|\n|....S......|\n[/Input]\n" });
        try archive.add("SyncSettings.json", .{ .bytes = "{\"o\":{\"SkipBios\":true}}" });
        try archive.finish();
    }
    const path = try std.fs.path.join(a, &.{ root, "Movie.bk2" });
    const source = try File.open(a, io, path);
    const info = source.info();
    try std.testing.expectEqualStrings("Movie", info.title);
    try std.testing.expectEqualStrings("VBA-Next", info.core);
    try std.testing.expectEqual(@as(u64, 3), info.frames);
    const matched = (try @import("../library/replay_match.zig").find(a, io, info.identity, root, null)).?;
    try std.testing.expectEqualSlices(u8, rom, matched);
    try std.testing.expectError(error.Bk2RomMismatch, source.player(a, io, "different ROM", .{}, .{}));
    try std.testing.expectError(error.ReplayRequiresIsolatedSave, source.player(a, io, matched, .{ .save = .{ .path = "Game.sav" } }, .{}));
    var player = try source.player(a, io, matched, .{}, .{});
    try std.testing.expect(!player.hasEndpointDigest());
    for ([_]gba.input.Buttons{ 0, 0x311, 8 }) |buttons| {
        try std.testing.expect(try player.next());
        try std.testing.expectEqual(buttons, player.machine.machine.bus.pressed_buttons);
    }
    try std.testing.expect(!try player.next());
    try std.testing.expectEqual(info.frames, player.frame);
    const save = try tmp.dir.readFileAlloc(io, "Game.sav", a, .limited(32));
    try std.testing.expectEqualStrings("existing save", save);
}
