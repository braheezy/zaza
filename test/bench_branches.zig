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

const phases = [_][]const u8{ "bitmap", "sprites", "blend" };
const Trace = struct {
    ns: [phases.len]i96,
    outputs: [phases.len]Digest,
};

fn runSynthetic(io: std.Io, emu: *Emulator, leaf: usize, trace: *Trace) !Digest {
    var audio: zaza.AudioBuffer = undefined;
    var frame: Digest = undefined;
    const start = std.mem.readInt(u32, emu.workRam(.iwram)[0..4], .little);
    for (0..phases.len) |phase| {
        var hash = std.crypto.hash.Blake3.init(.{});
        const before = now(io);
        for (0..40) |i| {
            const stage = shallow[(phase * 40 + i) / 60];
            const pcm = try emu.runFrameWithAudio(stage.buttons(leaf), &audio);
            if (!emu.inputPolled()) return error.MissingInputPoll;
            if (pcm.len < 4 or std.mem.allEqual(u8, pcm, 0)) return error.MissingAudio;
            hash.update(pcm);
        }
        trace.ns[phase] = now(io) - before;
        if (std.mem.readInt(u32, emu.workRam(.iwram)[0..4], .little) != start + (phase + 1) * 40) return error.MissingVBlank;
        frame = try observe(emu);
        hash.update(&frame);
        hash.final(&trace.outputs[phase]);
    }
    return frame;
}

const Worker = struct {
    io: std.Io,
    traces: *[32]Trace,
    emu: Emulator,
    root: *const Emulator.Checkpoint,
    results: *[32]Digest,
    index: usize,
    stride: usize,
    failure: ?anyerror = null,

    fn run(w: *Worker) void {
        defer zaza.releaseThreadCache();
        w.execute() catch |err| {
            w.failure = err;
        };
    }

    fn execute(w: *Worker) !void {
        var leaf = w.index;
        while (leaf < w.results.len) : (leaf += w.stride) {
            w.emu.restore(w.root);
            w.results[leaf] = try runSynthetic(w.io, &w.emu, leaf, &w.traces[leaf]);
        }
    }
};

fn parallel(workers: []Worker) !void {
    var threads: [32]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (workers) |*worker| {
        threads[started] = try std.Thread.spawn(.{}, Worker.run, .{worker});
        started += 1;
    }
}

pub fn main(init: std.process.Init) !void {
    defer zaza.releaseThreadCache();
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    const scale = args.len == 2 and std.mem.eql(u8, args[0], "--scale");
    if (args.len < 2) {
        std.debug.print("Usage: bench-branches --scale INSTANCES or bench-branches ROM START_FRAME [--input-file PATH] [--save PATH] [--shared] [--deep]\n", .{});
        return error.MissingArguments;
    }
    const value = try std.fmt.parseInt(u32, args[1], 10);
    if (scale and (value == 0 or value > 32)) return error.InvalidInstanceCount;
    const frames = if (scale) 2 else value;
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
    const rom = if (scale) &@import("branch_rom.zig").rom else try dir.readFileAlloc(init.io, args[0], arena, .limited(zaza.max_rom_size + 1));
    const changes = try zaza.input.parseScript(arena, script);
    if (changes.len > 0 and changes[changes.len - 1].frame >= frames) return error.InputFrameOutsideWarmup;
    const emu = try arena.create(Emulator);
    try emu.init(rom, .{});
    if (save) |bytes| try emu.saveMemory().load(bytes);
    var input: zaza.input.Replay = .{ .remaining = changes };
    for (0..frames) |i| try emu.runFrame(input.buttonsForFrame(@intCast(i)));

    const checkpoints = try arena.alloc(Emulator.Checkpoint, if (mode == .shared) stages.len else 1);
    var traces: [32]Trace = undefined;
    var results: [32]Digest = undefined;
    var copy_ns: i96 = 0;
    var run_ns: i96 = 0;
    var guest_frames: usize = 0;
    const workers = try arena.alloc(Worker, if (scale) value else 0);
    for (workers, 0..) |*worker, i| {
        worker.* = .{ .io = init.io, .traces = &traces, .emu = undefined, .root = &checkpoints[0], .results = &results, .index = i, .stride = workers.len };
        try worker.emu.init(rom, .{});
    }
    const start = now(init.io);
    emu.checkpoint(&checkpoints[0]);
    copy_ns += now(init.io) - start;
    if (scale) {
        try parallel(workers);
        for (workers) |worker| if (worker.failure) |err| return err;
        guest_frames = 32 * 120;
    } else for (&results, 0..) |*result, leaf| {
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
    for (0..results.len) |offset| {
        const id = results.len - 1 - offset;
        emu.restore(&checkpoints[0]);
        const frame = if (scale) blk: {
            var replay: Trace = undefined;
            const final = try runSynthetic(init.io, emu, id, &replay);
            for (phases, 0..) |name, i| {
                if (!std.mem.eql(u8, &traces[id].outputs[i], &replay.outputs[i])) {
                    std.debug.print("branch={d} phase={s} ", .{ id, name });
                    return error.BranchOutputMismatch;
                }
            }
            break :blk final;
        } else blk: {
            for (stages) |stage| try advance(emu, stage.buttons(id), stage.frames);
            break :blk try observe(emu);
        };
        if (!std.mem.eql(u8, &results[id], &frame)) return error.BranchFrameMismatch;
    }
    var distinct: usize = 0;
    for (results, 0..) |digest, i| {
        for (results[0..i]) |earlier| {
            if (std.mem.eql(u8, &digest, &earlier)) break;
        } else distinct += 1;
    }
    if (scale and distinct != results.len) return error.IndistinguishableBranches;
    var aggregate: Digest = undefined;
    std.crypto.hash.Blake3.hash(std.mem.asBytes(&results), &aggregate, .{});
    if (scale) {
        for (phases, 0..) |name, i| {
            var total: i96 = 0;
            var hash = std.crypto.hash.Blake3.init(.{});
            for (&traces) |*trace| {
                total += trace.ns[i];
                hash.update(&trace.outputs[i]);
            }
            var digest: Digest = undefined;
            hash.final(&digest);
            std.debug.print("{s}_ms={d:.4} {s}_digest={x} ", .{ name, milliseconds(total) / traces.len, name, &digest });
        }
        std.debug.print("optimize={s} instances={d} guest_frames={d} elapsed_ms={d:.2} emulated_s_per_s={d:.2} verified=32 distinct_frames={d} digest={x}\n", .{
            @tagName(@import("builtin").mode), value, guest_frames, milliseconds(elapsed), @as(f64, @floatFromInt(guest_frames)) * 280896 * 1000 / 16777216 / milliseconds(elapsed), distinct, &aggregate,
        });
        return;
    }
    std.debug.print("mode={s} branches=32 stages={d} guest_frames={d} elapsed_ms={d:.2} branches_per_s={d:.2} execution_ms={d:.2} checkpoint_ms={d:.2} checkpoint_bytes={d} verified=32 distinct_frames={d} digest={x}\n", .{
        @tagName(mode), stages.len, guest_frames, milliseconds(elapsed), 32000 / milliseconds(elapsed), milliseconds(run_ns), milliseconds(copy_ns), @sizeOf(Emulator.Checkpoint), distinct, &aggregate,
    });
}
