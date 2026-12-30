//! Headless inspection, library resolution and verified timing of portable replays.
const std = @import("std");
const builtin = @import("builtin");
const Replay = @import("../desktop/shared_replay.zig");
const Source = @import("../library/library_archive.zig").Source;
const Matcher = @import("../library/replay_match.zig");
const cartridge = @import("../cartridge/cartridge.zig");
const screenshot = @import("../media/screenshot.zig");
const gba = @import("libzaza");

const Report = struct {
    settings: ?struct { revision: ?[]const u8 = null } = null,
    bios_blake3: ?[]const u8 = null,
};

fn readReport(arena: std.mem.Allocator, bundle: Replay.Bundle) !Report {
    return if (bundle.diagnostic) |bytes|
        try std.json.parseFromSliceLeaky(Report, arena, bytes, .{ .ignore_unknown_fields = true })
    else
        .{};
}

pub fn inspect(init: std.process.Init, path: []const u8, details: bool) !void {
    const arena = init.arena.allocator();
    const bundle = try Replay.Bundle.open(arena, init.io, path);
    const report = try readReport(arena, bundle);
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try std.json.Stringify.value(.{
        .game = bundle.manifest.game,
        .title = bundle.manifest.title,
        .frames = bundle.frames,
        .build_revision = if (report.settings) |settings| settings.revision else null,
        .rom_blake3 = bundle.manifest.image,
        .playable_sha1 = bundle.manifest.playable_sha1,
        .source_sha1 = bundle.manifest.source,
        .base_sha1 = bundle.manifest.base,
        .bios_blake3 = report.bios_blake3,
        .diagnostic = if (details and bundle.diagnostic != null)
            try std.json.parseFromSliceLeaky(std.json.Value, arena, bundle.diagnostic.?, .{})
        else
            @as(?std.json.Value, null),
    }, .{ .whitespace = .indent_2 }, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

const Arguments = struct {
    path: []const u8,
    library: ?[]const u8 = null,
    rom: ?[]const u8 = null,
    patches: std.ArrayList([]const u8) = .empty,
    image: ?[]const u8 = null,
    runs: u16 = 1,
    match_only: bool = false,

    fn parse(a: std.mem.Allocator, args: []const [:0]const u8) !Arguments {
        if (args.len == 0) return error.InvalidArguments;
        var result: Arguments = .{ .path = args[0] };
        var seen_runs = false;
        var i: usize = 1;
        while (i < args.len) {
            const name = args[i];
            i += 1;
            if (std.mem.eql(u8, name, "--match-only") and !result.match_only) {
                result.match_only = true;
                continue;
            }
            if (i == args.len) return error.InvalidArguments;
            const value = args[i];
            i += 1;
            if (std.mem.eql(u8, name, "--patch")) {
                try result.patches.append(a, value);
            } else if (std.mem.eql(u8, name, "--library") and result.library == null) {
                result.library = value;
            } else if (std.mem.eql(u8, name, "--rom") and result.rom == null) {
                result.rom = value;
            } else if (std.mem.eql(u8, name, "--image") and result.image == null) {
                result.image = value;
            } else if (std.mem.eql(u8, name, "--runs") and !seen_runs) {
                result.runs = try std.fmt.parseInt(u16, value, 10);
                if (result.runs == 0) return error.InvalidArguments;
                seen_runs = true;
            } else return error.InvalidArguments;
        }
        if (result.match_only and (seen_runs or result.image != null)) return error.InvalidArguments;
        if (result.library != null and result.rom != null) return error.InvalidArguments;
        if (result.patches.items.len != 0 and result.rom == null) return error.InvalidArguments;
        return result;
    }
};

fn libraryFolder(init: std.process.Init) ![]const u8 {
    if (init.environ_map.get("ZAZA_LIBRARY")) |path| if (path.len != 0) return path;
    if (builtin.os.tag == .macos) {
        // The app bundle and standalone player have separate NSUserDefaults domains.
        for ([_][]const u8{ "com.github.braheezy.zaza", "zaza" }) |domain| {
            const result = try std.process.run(init.arena.allocator(), init.io, .{
                .argv = &.{ "/usr/bin/defaults", "read", domain, "ZazaLibraryFolder" },
                .stdout_limit = .limited(8192),
                .stderr_limit = .limited(8192),
            });
            if (result.term == .exited and result.term.exited == 0) {
                const path = std.mem.trimEnd(u8, result.stdout, "\r\n");
                if (path.len != 0) return path;
            }
        }
    }
    std.debug.print("Choose the game library with --library <folder> or supply --rom <game.gba>.\n", .{});
    return error.NoReplayLibrary;
}

fn cacheRoot(init: std.process.Init) !?[]const u8 {
    const a = init.arena.allocator();
    if (builtin.os.tag == .macos) {
        const home = init.environ_map.get("HOME") orelse return null;
        return try std.fs.path.join(a, &.{ home, "Library/Caches/Zaza/Library" });
    }
    if (init.environ_map.get("XDG_CACHE_HOME")) |root| {
        if (std.fs.path.isAbsolute(root)) return try std.fs.path.join(a, &.{ root, "zaza", "Library" });
    }
    if (builtin.os.tag == .windows) {
        const root = init.environ_map.get("LOCALAPPDATA") orelse return null;
        return try std.fs.path.join(a, &.{ root, "Zaza", "Cache", "Library" });
    }
    const home = init.environ_map.get("HOME") orelse return null;
    return try std.fs.path.join(a, &.{ home, ".cache/zaza/Library" });
}

fn resolve(init: std.process.Init, args: Arguments, manifest: Replay.Manifest) !Matcher.Match {
    const a = init.arena.allocator();
    if (args.rom) |path| {
        var rom = try cartridge.loadRom(init.io, init.gpa, path);
        errdefer init.gpa.free(rom);
        for (args.patches.items) |patch| {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, patch, init.gpa, .limited(64 * 1024 * 1024));
            defer init.gpa.free(bytes);
            const image = try @import("../desktop/last_session.zig").applyPatch(init.gpa, rom, bytes);
            init.gpa.free(rom);
            rom = image;
        }
        if (!manifest.matches(rom)) {
            std.debug.print("Expected playable ROM BLAKE3 {s}. Check the revision and patch order.\n", .{manifest.image});
            return error.ReplayRomMismatch;
        }
        return .{ .image = rom, .rom = .{ .path = path } };
    }
    const folder = args.library orelse try libraryFolder(init);
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(init.io, folder, a);
    var scan = std.heap.ArenaAllocator.init(init.gpa);
    defer scan.deinit();
    const match = try Matcher.locate(scan.allocator(), init.gpa, init.io, manifest.identity(), absolute, try cacheRoot(init)) orelse {
        std.debug.print("No matching ROM in {s}. Expected BLAKE3 {s}. Supply --rom <file> and any --patch <file> arguments in application order.\n", .{ absolute, manifest.image });
        return error.ReplayRomNotFound;
    };
    errdefer init.gpa.free(match.image);
    return .{ .image = match.image, .rom = try copySource(a, match.rom), .patch = if (match.patch) |src| try copySource(a, src) else null };
}

fn copySource(a: std.mem.Allocator, source: Source) !Source {
    return .{ .path = try a.dupe(u8, source.path), .member = if (source.member) |name| try a.dupe(u8, name) else null };
}

pub fn run(init: std.process.Init, options: cartridge.Options, argv: []const [:0]const u8) !void {
    var buffer: [2048]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try execute(init, options, argv, &stdout.interface);
    try stdout.interface.flush();
}

pub fn execute(init: std.process.Init, options: cartridge.Options, argv: []const [:0]const u8, out: *std.Io.Writer) !void {
    const a = init.arena.allocator();
    const args = try Arguments.parse(a, argv);
    const bundle = try Replay.Bundle.open(a, init.io, args.path);
    const report = try readReport(a, bundle);
    const match = try resolve(init, args, bundle.manifest);
    defer init.gpa.free(match.image);
    if (args.match_only) {
        try std.json.Stringify.value(.{
            .rom_blake3 = bundle.manifest.image,
            .rom = match.rom,
            .library_patch = match.patch,
            .explicit_patches = args.patches.items,
        }, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
        return;
    }
    const emulator_options = try options.emulatorOptions(init.io, a);
    if (report.bios_blake3) |expected| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(emulator_options.bios, &digest, .{});
        if (!std.ascii.eqlIgnoreCase(expected, &std.fmt.bytesToHex(digest, .lower))) {
            std.debug.print("Expected BIOS BLAKE3 {s}. Pass --bios <file> before replay-bundle.\n", .{expected});
            return error.DifferentBios;
        }
    }
    const elapsed = try a.alloc(u64, args.runs);
    var footer_buffer: [128]u8 = undefined;
    for (elapsed, 0..) |*ns, i| {
        var scratch = std.heap.ArenaAllocator.init(init.gpa);
        defer scratch.deinit();
        var player = try Replay.Player.init(scratch.allocator(), bundle, match.image, emulator_options);
        const start = std.Io.Clock.awake.now(init.io);
        while (player.next() catch |err| {
            if (err == error.TranscriptResultMismatch) {
                var frame: gba.video.Frame = undefined;
                const session = @import("session.zig");
                const digest = session.frameDigest(player.machine, &frame);
                const actual = try session.transcriptFooter(&footer_buffer, player.frame, digest);
                std.debug.print("Recorded: {s}\nObserved: {s}\n", .{ bundle.footerLine(), actual });
                if (args.image) |path| {
                    if (digest != null) screenshot.write(init.io, init.gpa, path, &frame, .exclusive) catch |image_err| {
                        std.debug.print("Could not save the divergent frame: {s}\n", .{@errorName(image_err)});
                    };
                }
            }
            std.debug.print("Replay stopped at frame {d} of {d}, PC 0x{x:0>8}: {s}\n", .{ player.frame, bundle.frames, player.machine.instructionAddress(), @errorName(err) });
            return err;
        }) {}
        ns.* = @intCast(std.Io.Clock.awake.now(init.io).nanoseconds - start.nanoseconds);
        if (i + 1 == elapsed.len) {
            if (args.image) |path| {
                var pixels: gba.video.Frame = undefined;
                try player.machine.snapshotFrame(&pixels);
                try screenshot.write(init.io, init.gpa, path, &pixels, .exclusive);
            }
        }
    }
    const sorted = try a.dupe(u64, elapsed);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    const lower = sorted[(sorted.len - 1) / 2];
    const median_ns = lower + (sorted[sorted.len / 2] - lower) / 2;
    try std.json.Stringify.value(.{
        .verified = true,
        .result = bundle.footerLine(),
        .runner_revision = @import("build_info").revision,
        .optimization = @tagName(builtin.mode),
        .architecture = @tagName(builtin.cpu.arch),
        .block_jit = @import("build_info").block_jit,
        .game = bundle.manifest.game,
        .recorded_revision = if (report.settings) |settings| settings.revision else null,
        .rom_blake3 = bundle.manifest.image,
        .rom = match.rom,
        .library_patch = match.patch,
        .explicit_patches = args.patches.items,
        .frames = bundle.frames,
        .run_ns = elapsed,
        .median_ns = median_ns,
        .median_fps = if (median_ns != 0) @as(f64, @floatFromInt(bundle.frames)) * std.time.ns_per_s / @as(f64, @floatFromInt(median_ns)) else @as(?f64, null),
        .image = args.image,
    }, .{ .whitespace = .indent_2 }, out);
    try out.writeByte('\n');
}
