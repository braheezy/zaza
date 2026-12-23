// Run 32 input paths from one playable frame through the embedding API.
const std = @import("std");
const zaza = @import("libzaza");
const Emulator = zaza.Emulator;
const Button = zaza.input.Button;
const directions = [_]Button{ .right, .left, .up, .down };
const Digest = [32]u8;
const Mode = enum { direct, shared };

fn now(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn milliseconds(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

const Stage = struct {
    frames: usize,
    // Number of complete paths descending from each input at this stage.
    leaves_per_input: usize,
    inputs: []const zaza.input.Buttons,

    fn buttons(stage: Stage, leaf: usize) zaza.input.Buttons {
        return stage.inputs[(leaf / stage.leaves_per_input) % stage.inputs.len];
    }
};

const movement = blk: {
    var masks: [8]zaza.input.Buttons = undefined;
    for (directions, 0..) |dir, i| {
        masks[i] = dir.mask();
        masks[i + 4] = dir.mask() | Button.a.mask();
    }
    break :blk masks;
};

const shallow = [_]Stage{
    .{ .frames = 60, .leaves_per_input = 8, .inputs = movement[0..4] },
    .{ .frames = 60, .leaves_per_input = 1, .inputs = &movement },
};
const deep = [_]Stage{
    .{ .frames = 10, .leaves_per_input = 4, .inputs = &movement },
    .{ .frames = 20, .leaves_per_input = 2, .inputs = &.{ Button.up.mask(), Button.down.mask() } },
    .{ .frames = 90, .leaves_per_input = 1, .inputs = &.{ Button.left.mask(), Button.right.mask() } },
};

fn advance(emu: *Emulator, buttons: zaza.input.Buttons, frames: usize) !void {
    for (0..frames) |_| try emu.runFrame(buttons);
}

fn observe(emu: *Emulator) !Digest {
    var frame: zaza.video.Frame = undefined;
    try emu.snapshotFrame(&frame);
    var digest: Digest = undefined;
    std.crypto.hash.Blake3.hash(std.mem.asBytes(&frame), &digest, .{});
    return digest;
}

pub fn main(init: std.process.Init) !void {
    defer zaza.releaseThreadCache();
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (args.len < 2) {
        std.debug.print("Usage: bench-branches ROM START_FRAME [--input-file PATH] [--save PATH] [--shared] [--deep]\n", .{});
        return error.MissingArguments;
    }
    const frames = try std.fmt.parseInt(u32, args[1], 10);
    var options = args[2..];
    var stages: []const Stage = &shallow;
    var mode: Mode = .direct;
    var save: ?[]const u8 = null;
    var script: []const u8 = "";
    const dir = std.Io.Dir.cwd();
    while (options.len != 0) {
        const name = options[0];
        options = options[1..];
        if (std.mem.eql(u8, name, "--shared")) {
            mode = .shared;
            continue;
        }
        if (std.mem.eql(u8, name, "--deep")) {
            stages = &deep;
            continue;
        }
        if (options.len == 0) return error.MissingOptionValue;
        if (std.mem.eql(u8, name, "--save")) {
            save = try dir.readFileAlloc(init.io, options[0], arena, .limited(zaza.SaveMemory.Kind.flash128.size() + 1));
        } else if (std.mem.eql(u8, name, "--input-file")) {
            script = try dir.readFileAlloc(init.io, options[0], arena, .limited(1024 * 1024));
        } else return error.UnknownOption;
        options = options[1..];
    }
    const rom = try dir.readFileAlloc(init.io, args[0], arena, .limited(zaza.max_rom_size + 1));
    const changes = try zaza.input.parseScript(arena, script);
    if (changes.len > 0 and changes[changes.len - 1].frame >= frames) return error.InputFrameOutsideWarmup;
    const emu = try arena.create(Emulator);
    try emu.init(rom, .{});
    if (save) |bytes| try emu.saveMemory().load(bytes);
    var input: zaza.input.Replay = .{ .remaining = changes };
    for (0..frames) |i| try emu.runFrame(input.buttonsForFrame(@intCast(i)));

    const checkpoints = try arena.alloc(Emulator.Checkpoint, if (mode == .shared) stages.len else 1);
    var results: [32]Digest = undefined;
    var copy_ns: i96 = 0;
    var run_ns: i96 = 0;
    var guest_frames: usize = 0;
    const start = now(init.io);
    emu.checkpoint(&checkpoints[0]);
    copy_ns += now(init.io) - start;
    for (&results, 0..) |*result, leaf| {
        // Ordered leaves share all inputs before the first stage that changes.
        var depth: usize = 0;
        if (mode == .shared) {
            while (leaf % stages[depth].leaves_per_input != 0) depth += 1;
        }
        const before_restore = now(init.io);
        emu.restore(&checkpoints[depth]);
        copy_ns += now(init.io) - before_restore;
        for (stages[depth..], depth..) |stage, i| {
            const before_run = now(init.io);
            try advance(emu, stage.buttons(leaf), stage.frames);
            const after_run = now(init.io);
            run_ns += after_run - before_run;
            guest_frames += stage.frames;
            if (mode == .shared and i + 1 < stages.len) {
                emu.checkpoint(&checkpoints[i + 1]);
                copy_ns += now(init.io) - after_run;
            }
        }
        result.* = try observe(emu);
    }
    const elapsed = now(init.io) - start;
    const os = @import("builtin").os.tag;
    if (os == .macos or os == .linux) {
        const rss = std.posix.getrusage(std.posix.rusage.SELF).maxrss;
        std.debug.print("peak_rss_bytes={d} ", .{rss * @as(isize, if (os == .linux) 1024 else 1)});
    }

    // Independently restore and replay every entire path, in reverse order.
    for (0..results.len) |i| {
        const id = results.len - 1 - i;
        emu.restore(&checkpoints[0]);
        for (stages) |stage| try advance(emu, stage.buttons(id), stage.frames);
        if (!std.mem.eql(u8, &results[id], &try observe(emu))) return error.BranchFrameMismatch;
    }
    var distinct: usize = 0;
    for (results, 0..) |digest, i| {
        for (results[0..i]) |earlier| {
            if (std.mem.eql(u8, &digest, &earlier)) break;
        } else distinct += 1;
    }
    var aggregate: Digest = undefined;
    std.crypto.hash.Blake3.hash(std.mem.asBytes(&results), &aggregate, .{});
    std.debug.print("mode={s} branches=32 stages={d} guest_frames={d} elapsed_ms={d:.2} branches_per_s={d:.2} execution_ms={d:.2} checkpoint_ms={d:.2} checkpoint_bytes={d} verified=32 distinct_frames={d} digest={x}\n", .{
        @tagName(mode), stages.len, guest_frames, milliseconds(elapsed), 32000 / milliseconds(elapsed), milliseconds(run_ns), milliseconds(copy_ns), @sizeOf(Emulator.Checkpoint), distinct, &aggregate,
    });
}
