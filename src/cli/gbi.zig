//! Convert frame-aligned Game Boy Interface changes into headless session steps.
const std = @import("std");
const gba = @import("libzaza");
const Zip = @import("../library/zip_archive.zig");
const limit = 8 * 1024 * 1024;

fn source(init: std.process.Init, path: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".zip"))
        return std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(limit));
    const zip = try Zip.open(init.io, path);
    defer zip.close();
    var result: ?[]u8 = null;
    while (try zip.next()) |member| {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(member.name), ".txt")) continue;
        if (result != null) return error.AmbiguousGbiMovie;
        if (member.size > limit) return error.StreamTooLong;
        const bytes = try arena.alloc(u8, member.size);
        try zip.readInto(bytes, null);
        result = bytes;
    }
    return result orelse error.MissingGbiMovie;
}

fn hex(comptime T: type, word: []const u8) !T {
    for (word) |c| if (!std.ascii.isHex(c)) return error.InvalidGbiRow;
    return std.fmt.parseInt(T, word, 16) catch return error.InvalidGbiRow;
}

// The EZGames/GoddessMaria SMA4 log fits floor((3080 + 4389*n)/64).
// Infer the common fractional phase instead of rounding each interval.
// One tick is 4096 CPU cycles. Never collapse subframe changes.
fn parse(arena: std.mem.Allocator, bytes: []const u8) ![]const gba.input.Change {
    const cycles: u64 = gba.cycles_per_frame;
    const tick = 4096;
    var low: u64 = 0;
    var high: u64 = cycles - 1;
    var changes: std.ArrayList(gba.input.Change) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line.len != 13 or line[8] != ' ') return error.InvalidGbiRow;
        const time = @as(u64, try hex(u32, line[0..8])) * tick;
        const buttons = try hex(u16, line[9..]);
        if (buttons > std.math.maxInt(gba.input.Buttons)) return error.UnsupportedGbiButtons;
        const frame: u32 = @intCast(time / cycles);
        const phase = time % cycles;
        low = @max(low, phase);
        high = @min(high, phase + tick - 1);
        if (low > high) return error.OffGridGbiTime;
        if (changes.getLastOrNull()) |last| {
            if (frame <= last.frame) return error.InvalidGbiOrder;
        } else if (frame != 0) return error.MissingGbiOrigin;
        // GBI lists L then R. KEYINPUT and Zaza list R then L.
        const mask = (buttons & 0xff) | ((buttons & 0x100) << 1) | ((buttons & 0x200) >> 1);
        try changes.append(arena, .{ .frame = frame, .buttons = @intCast(mask) });
    }
    if (changes.items.len == 0) return error.MissingGbiOrigin;
    return changes.items;
}

const Route = struct { changes: []const gba.input.Change, count: u32 };

fn route(init: std.process.Init, args: []const [:0]const u8) !Route {
    if (args.len != 1 and !(args.len == 3 and std.mem.eql(u8, args[1], "--frames")))
        return error.InvalidArguments;
    const changes = try parse(init.arena.allocator(), try source(init, args[0]));
    const end = changes[changes.len - 1].frame + 1;
    const count = if (args.len == 3) try std.fmt.parseInt(u32, args[2], 10) else end;
    if (count == 0 or (count > end and (count > 1_000_000 or changes[changes.len - 1].buttons != 0))) return error.InvalidFrameCount;

    return .{ .changes = changes, .count = count };
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const movie = try route(init, args);
    const changes = movie.changes;
    const count = movie.count;
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    for (changes, 0..) |change, i| {
        if (change.frame >= count) break;
        const next = if (i + 1 < changes.len) changes[i + 1].frame else count;
        try out.print("step {d}", .{@min(next, count) - change.frame});
        if (change.buttons == 0) try out.writeAll(" none");
        inline for (std.meta.fields(gba.input.Button)) |field| {
            const button: gba.input.Button = @enumFromInt(field.value);
            if (change.buttons & button.mask() != 0) try out.writeAll(" " ++ field.name);
        }
        try out.writeByte('\n');
    }
    try out.flush();
}

const cartridge = @import("../cartridge/cartridge.zig");

pub fn bundle(init: std.process.Init, options: cartridge.Options, args: []const [:0]const u8) !void {
    if (args.len != 3 and args.len != 5) return error.InvalidArguments;
    const movie = try route(init, if (args.len == 3) args[1..2] else &.{ args[1], args[3], args[4] });
    // Even the longest expanded ten-button step fits in 64 bytes.
    if (movie.count > 1_000_000) return error.MovieTooLong;
    const arena = init.arena.allocator();
    const rom = try cartridge.loadRom(init.io, arena, args[0]);
    const machine = try arena.create(gba.Emulator);
    try machine.init(rom, try options.emulatorOptions(init.io, arena));
    try options.save.loadInitial(init.io, arena, machine.saveMemory());
    const state = try gba.StateCodec.init(machine).saveAlloc(arena);
    var transcript: std.Io.Writer.Allocating = .init(arena);
    const out = &transcript.writer;
    try out.print("zaza-session 2\nsave-type {s}\n", .{@tagName(machine.saveMemory().kind)});
    var replay: gba.input.Replay = .{ .remaining = movie.changes };
    for (0..movie.count) |frame| {
        const buttons = replay.buttonsForFrame(@intCast(frame));
        try @import("../desktop/desktop_recording.zig").writeStep(out, buttons, false);
        try machine.runFrame(buttons);
    }
    const session = @import("session.zig");
    var pixels: gba.video.Frame = undefined;
    var buf: [128]u8 = undefined;
    try out.writeAll(try session.transcriptFooter(&buf, movie.count, session.frameDigest(machine, &pixels)));
    try out.writeByte('\n');
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &hash, .{});
    var sha: [40]u8 = undefined;
    try @import("../desktop/shared_replay.zig").writeBytesMode(arena, init.io, args[2], .{
        .title = std.fs.path.stem(args[2]),
        .game = std.fs.path.stem(args[0]),
        .image = &std.fmt.bytesToHex(hash, .lower),
        .source = @import("../library/library.zig").fingerprint(rom, &sha),
    }, transcript.written(), state, null, false);
}
