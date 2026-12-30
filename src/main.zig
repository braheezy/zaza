pub const std_options = @import("cli/logging.zig").options;
const std = @import("std");
const replay = @import("cli/replay.zig");
const Machine = @import("libzaza").Emulator;
const video = @import("libzaza").video;
const cartridge = @import("cartridge/cartridge.zig");
const session_cli = @import("cli/session.zig");
const screenshot = @import("media/screenshot.zig");

const bundles = @import("cli/replay_bundle.zig");

const web = @import("cli/web.zig");

const usage =
    "Usage: zaza-cli [options] session <game.gba> [--spectate] [--spectator-log <events.ndjson>] [--watch <live.png>] [--render=last] [--resume <transcript>] [--record <transcript>]\n" ++
    "       zaza-cli [options] link <player1.gba> <player2.gba> [player3.gba] [player4.gba] [--save2 <file>] [--save3 <file>] [--save4 <file>] [--spectate] [--spectator-log <events.ndjson>]\n" ++
    "       zaza-cli [options] netplay <host|join> <IPv4> <port> <player1.gba> <player2.gba>\n" ++
    "       " ++ web.usage ++
    "       zaza-cli [options] bundle-gbi <game.gba> <movie.txt|movie.zip> <replay.zip> [--frames <count>]\n" ++
    "       zaza-cli [options] bundle-bk2 <game.gba> <movie.bk2> <replay.zip> [--frames <count>] [--skip-bios]\n" ++
    "       zaza-cli import-gbi <movie.txt|movie.zip> [--frames <count>]\n" ++
    "       zaza-cli inspect-replay <replay.zip> [--details]\n" ++
    "       zaza-cli [--bios <file>] replay-bundle <replay.zip> [--library <folder> | --rom <game.gba> [--patch <file>]...] [--match-only | [--image <file>] [--runs <count>]]\n" ++
    "       zaza-cli [options] export-movie <game.gba> <transcript> <movie>\n" ++
    "       zaza-cli [options] verify-movie <game.gba> <movie>\n" ++
    "       zaza-cli [options] replay-session <game.gba> <transcript|replay.zip> [<image>]\n" ++
    "       zaza-cli [options] replay <game.gba> <frames> <image> [--input <script> | --input-file <path>] [--wav <output.wav>]\n" ++
    "       zaza-cli [options] snapshot <game.gba> <steps> <image>\n" ++
    "Image output: use a .png extension for PNG. The default is BMP.\n" ++
    "Options: --threaded-video, --bios <file>, --boot, --save <file>, --save-type <type>, --rtc on|off, --rtc-start <Unix seconds>\n";

pub fn main(init: std.process.Init) !void {
    defer @import("libzaza").releaseThreadCache();
    try @import("cli/logging.zig").load(init.io, init.arena.allocator());
    const arena = init.arena.allocator();
    var args = (try init.minimal.args.toSlice(arena))[1..];
    if (args.len > 0 and std.mem.eql(u8, args[0], "web")) return web.run(init, args[1..]);
    var options: cartridge.Options = .{};
    var threaded_video = false;
    while (args.len != 0) {
        if (try options.take(&args)) continue;
        if (!std.mem.eql(u8, args[0], "--threaded-video")) break;
        threaded_video = true;
        args = args[1..];
    }
    const worker = if (threaded_video) try @import("libzaza").VideoWorker.start(init.io, init.gpa) else null;
    if (worker) |w| w.bind();
    defer if (worker) |w| {
        w.unbind();
        w.stop();
    };
    if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) {
        std.debug.print(usage, .{});
        return;
    }
    if (args.len > 0) {
        const command = args[0];
        if (std.mem.eql(u8, command, "bundle-gbi")) return @import("cli/gbi.zig").bundle(init, options, args[1..]);
        if (std.mem.eql(u8, command, "bundle-bk2")) return @import("cli/bk2.zig").bundle(init, options, args[1..]);
        if (std.mem.eql(u8, command, "import-gbi")) return @import("cli/gbi.zig").run(init, args[1..]);
        if (std.mem.eql(u8, command, "inspect-replay") and args.len >= 2) {
            if (args.len == 2) return bundles.inspect(init, args[1], false);
            if (args.len == 3 and std.mem.eql(u8, args[2], "--details")) return bundles.inspect(init, args[1], true);
        }
        if (std.mem.eql(u8, command, "replay-bundle") and args.len >= 2) return bundles.run(init, options, args[1..]);
        if (std.mem.eql(u8, command, "replay")) return replay.replayInput(init.io, arena, options, args[1..]);
        if (std.mem.eql(u8, command, "link")) return session_cli.link(init, options, args[1..], null);
        if (std.mem.eql(u8, command, "netplay")) {
            if (args.len != 6 or options.save.path != null or threaded_video) return error.InvalidArguments;
            const endpoint = try @import("netplay/peer.zig").Endpoint.parse(args[1], args[2], args[3]);
            return session_cli.link(init, options, args[4..], endpoint);
        }
        if (std.mem.eql(u8, command, "session")) {
            if (args.len < 2) return error.InvalidArguments;
            var record: ?[]const u8 = null;
            var resume_path: ?[]const u8 = null;
            var spectate = false;
            var spectator_log: ?[]const u8 = null;
            var watch: ?[]const u8 = null;
            var render_last = false;
            var rest = args[2..];
            while (rest.len != 0) {
                if (!render_last and std.mem.eql(u8, rest[0], "--render=last")) {
                    render_last = true;
                    rest = rest[1..];
                } else if (!spectate and std.mem.eql(u8, rest[0], "--spectate")) {
                    spectate = true;
                    rest = rest[1..];
                } else if (spectator_log == null and rest.len >= 2 and std.mem.eql(u8, rest[0], "--spectator-log")) {
                    spectator_log = rest[1];
                    rest = rest[2..];
                } else if (watch == null and rest.len >= 2 and std.mem.eql(u8, rest[0], "--watch")) {
                    watch = rest[1];
                    rest = rest[2..];
                } else if (resume_path == null and rest.len >= 2 and std.mem.eql(u8, rest[0], "--resume")) {
                    resume_path = rest[1];
                    rest = rest[2..];
                } else if (record == null and rest.len >= 2 and std.mem.eql(u8, rest[0], "--record")) {
                    record = rest[1];
                    rest = rest[2..];
                } else return error.InvalidArguments;
            }
            return session_cli.run(init, options, args[1], record, resume_path, render_last, watch, spectate, spectator_log);
        }
        if (std.mem.eql(u8, command, "export-movie") and args.len == 4)
            return session_cli.replayTranscript(init, options, args[1], .{ .transcript = args[2], .movie_output = args[3] });
        if (std.mem.eql(u8, command, "verify-movie") and args.len == 3)
            return session_cli.replayTranscript(init, options, args[1], .{ .transcript = args[2], .verify_movie = true });
        if (std.mem.eql(u8, command, "replay-session") and (args.len == 3 or args.len == 4)) {
            const output = if (args.len == 4) args[3] else null;
            return session_cli.replayTranscript(init, options, args[1], .{
                .transcript = args[2],
                .image = output,
            });
        }
        if (std.mem.eql(u8, command, "snapshot") and args.len == 4) {
            const steps = try std.fmt.parseInt(usize, args[2], 10);
            if (steps == 0) return error.InvalidStepCount;
            return snapshot(init, options, try cartridge.loadRom(init.io, arena, args[1]), steps, args[3]);
        }
    }
    std.debug.print(usage, .{});
    return error.InvalidArguments;
}

fn snapshot(init: std.process.Init, options: cartridge.Options, rom: []const u8, steps: usize, output: []const u8) !void {
    const arena = init.arena.allocator();
    var frame: video.Frame = undefined;
    var machine: Machine = undefined;
    var save = try options.start(&machine, init.io, arena, rom);
    defer if (save) |session| session.close(init.io);
    try captureMachineBitmap(&machine, steps, &frame);

    try screenshot.write(init.io, init.gpa, output, &frame, .exclusive);
    if (save) |*session| try session.flush(init.io);
}

fn captureMachineBitmap(machine: *Machine, steps: usize, frame: *video.Frame) !void {
    for (0..steps) |step| {
        const address = machine.instructionAddress();
        machine.stepTimed() catch |err| {
            std.debug.print("CPU stopped after {d} steps at 0x{x:0>8}\n", .{ step, address });
            return err;
        };
    }
    try machine.snapshotBitmap(frame);
}
