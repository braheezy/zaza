// A screen-driven controller for the English LeafGreen Pallet Town save fixture.
const std = @import("std");
const gba = @import("libzaza");
const screenshot = @import("media/screenshot.zig");
const Emulator = gba.Emulator;
const Button = gba.input.Button;
const Frame = gba.video.Frame;
const Patch = [10][12]gba.video.Rgb;
const Point = struct { x: usize, y: usize };

// Patch origin when the player stands one tile north of the sign.
const goal: Point = .{ .x = 114, .y = 89 };

fn distance(point: Point) usize {
    return @max(point.x, goal.x) - @min(point.x, goal.x) +
        @max(point.y, goal.y) - @min(point.y, goal.y);
}

fn locate(frame: *const Frame, patch: *const Patch) ?Point {
    var found: ?Point = null;
    for (0..gba.video.height - patch.len + 1) |y| {
        for (0..gba.video.width - patch[0].len + 1) |x| {
            for (patch, 0..) |*row, dy| {
                if (!std.mem.eql(u8, std.mem.asBytes(row), std.mem.sliceAsBytes(frame[y + dy][x..][0..row.len]))) break;
            } else {
                if (found != null) return null;
                found = .{ .x = x, .y = y };
            }
        }
    }
    return found;
}

fn advance(emu: *Emulator, buttons: gba.input.Buttons, frames: usize) !void {
    for (0..frames) |_| try emu.runFrame(buttons);
}

fn move(emu: *Emulator, direction: Button) !void {
    try advance(emu, direction.mask(), 12);
    try advance(emu, 0, 24);
}

fn hasSignText(frame: *const Frame) bool {
    // Digest of the two English text lines, excluding the animated player and cursor.
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (frame[121..151]) |*row| hash.update(std.mem.sliceAsBytes(row[12..212]));
    return std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), "15b4550a30ac5bbf1b947c361d1e66996c07c3df411839e29296c8bfd1641edd");
}

pub fn main(init: std.process.Init) !void {
    defer gba.releaseThreadCache();
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (args.len != 3) {
        std.debug.print("Usage: example-pallet-town ROM SAVE OUTPUT.png\n", .{});
        return error.InvalidArguments;
    }
    const dir = std.Io.Dir.cwd();
    const rom = try dir.readFileAlloc(init.io, args[0], arena, .limited(gba.max_rom_size + 1));
    const save = try dir.readFileAlloc(init.io, args[1], arena, .limited(gba.SaveMemory.Kind.flash128.size() + 1));
    const emu = try arena.create(Emulator);
    try emu.init(rom, .{});
    try emu.saveMemory().load(save);
    try advance(emu, 0, 700);
    for (0..30) |_| {
        try advance(emu, Button.a.mask(), 4);
        try advance(emu, 0, 32);
    }
    try advance(emu, 0, 180);

    var frame: Frame = undefined;
    try emu.snapshotFrame(&frame);
    var patch: Patch = undefined;
    for (&patch, 0..) |*row, y| row.* = frame[121 + y][162..][0..row.len].*;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&patch), &digest, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "d084150fbfde869f67cc81f9bb71839576d359b2e8e7cf1da4f67445703a886d")) return error.UnexpectedStartingScene;

    const parent = try arena.create(Emulator.Checkpoint);
    const best = try arena.create(Emulator.Checkpoint);
    var position = locate(&frame, &patch) orelse return error.AmbiguousLandmark;
    var probes: usize = 0;
    while (distance(position) > 0) {
        emu.checkpoint(parent);
        var closest = position;
        var selected: ?Button = null;
        for ([_]Button{ .left, .up, .right, .down }) |direction| {
            emu.restore(parent);
            try move(emu, direction);
            probes += 1;
            try emu.snapshotFrame(&frame);
            const candidate = locate(&frame, &patch) orelse continue;
            if (distance(candidate) >= distance(closest)) continue;
            closest = candidate;
            selected = direction;
            emu.checkpoint(best);
        }
        const direction = selected orelse return error.NoImprovingMove;
        emu.restore(best);
        position = closest;
        std.debug.print("{s} -> sign at ({d}, {d})\n", .{ @tagName(direction), position.x, position.y });
    }
    try advance(emu, Button.down.mask(), 12);
    try advance(emu, 0, 90);
    try emu.snapshotFrame(&frame);
    if (!hasSignText(&frame)) {
        try advance(emu, Button.a.mask(), 3);
        try advance(emu, 0, 120);
        try emu.snapshotFrame(&frame);
    }
    if (!hasSignText(&frame)) return error.SignTextMismatch;
    try screenshot.write(init.io, arena, args[2], &frame, .exclusive);
    std.debug.print("{d} candidate moves; verified Pallet Town sign\n", .{probes});
}
