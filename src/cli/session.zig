const Peer = @import("../netplay/peer.zig");
const std = @import("std");
const cartridge = @import("../cartridge/cartridge.zig");
const zaza = @import("libzaza");
const Operation = @import("../cheats/cheats.zig").Operation;
const input = zaza.input;
const ExplorationMap = @import("exploration_map.zig");
const MemorySearch = @import("memory_search.zig");
const video = zaza.video;
const screenshot = @import("../media/screenshot.zig");

const transcript_version = "zaza-session 1";
const Movie = @import("movie.zig");
const ReplayPaths = struct {
    transcript: []const u8,
    image: ?[]const u8 = null,
    movie_output: ?[]const u8 = null,
    verify_movie: bool = false,
};
const Spectator = @import("spectator.zig");
const Movement = @import("movement.zig");
const Graphics = @import("graphics.zig");
const Actions = @import("actions.zig");
const History = @import("keyframes.zig");
const Digest = [32]u8;
const Blake3 = std.crypto.hash.Blake3;

// stdin drives the emulated clock. stdout carries exactly one reply per request.
pub fn run(
    init: std.process.Init,
    options: cartridge.Options,
    path: []const u8,
    record_path: ?[]const u8,
    resume_path: ?[]const u8,
    render_last: bool,
    watch: ?[]const u8,
    local_viewer: bool,
    spectator_log: ?[]const u8,
) !void {
    const spectate = local_viewer or spectator_log != null;
    const arena = init.arena.allocator();
    const machine = try arena.create(zaza.Emulator);
    const rom = try cartridge.loadRom(init.io, arena, path);
    var emulator_options = try options.emulatorOptions(init.io, arena);
    const source = if (resume_path) |input_path| try std.Io.Dir.cwd().openFile(init.io, input_path, .{}) else null;
    defer if (source) |file| file.close(init.io);
    var source_buffer: [4096]u8 = undefined;
    var source_reader: std.Io.File.Reader = undefined;
    const start_header = if (source) |file| header: {
        source_reader = file.reader(init.io, &source_buffer);
        const reader = &source_reader.interface;
        const version = try reader.takeDelimiter('\n') orelse return error.IncompleteTranscript;
        if (!std.mem.eql(u8, version, transcript_version)) return error.UnsupportedTranscriptVersion;
        const line = try reader.takeDelimiter('\n') orelse return error.IncompleteTranscript;
        try restoreClockOptions(options, &emulator_options, line);
        break :header line;
    } else null;
    try machine.init(rom, emulator_options);
    var save = try options.save.open(init.io, arena, machine.saveMemory());
    defer if (save) |session| session.close(init.io);

    var header_buffer: [256]u8 = undefined;
    const header = if (record_path != null or start_header != null) try transcriptHeader(&header_buffer, rom, emulator_options, machine) else "";
    if (start_header) |expected| if (!std.mem.eql(u8, expected, header)) return error.TranscriptStartMismatch;

    var recording = if (record_path) |output|
        try std.Io.Dir.cwd().createFileAtomic(init.io, output, .{ .replace = false })
    else
        null;
    defer if (recording) |*file| file.deinit(init.io);
    var record_buffer: [4096]u8 = undefined;
    var record_file_writer: std.Io.File.Writer = undefined;
    const record_writer = if (recording) |*file| writer: {
        record_file_writer = file.file.writer(init.io, &record_buffer);
        try record_file_writer.interface.print("{s}\n{s}\n", .{ transcript_version, header });
        break :writer &record_file_writer.interface;
    } else null;

    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [256]u8 = undefined;
    var reader = std.Io.File.stdin().reader(init.io, &in_buffer);
    var writer = std.Io.File.stdout().writer(init.io, &out_buffer);
    var history: History = .{};
    defer history.clear(init.gpa);
    var actions: Actions = .{};
    defer actions.deinit(init.gpa);
    var batch: Batch = .{};
    defer batch.clear();
    var map: ExplorationMap = .{};
    defer map.deinit(init.gpa);
    var map_rom: ?[64]u8 = null;
    var search: MemorySearch = .{};
    defer search.deinit(init.gpa);
    var state: State = .{ .machine = machine, .allocator = init.gpa, .render_last = render_last };
    defer state.deinit();
    if (source != null) _ = try replayBody(init, &source_reader.interface, &state, false, null, record_writer);
    state.polls = .empty;
    if (watch) |output| {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(output), ".png")) return error.ExpectedPng;
        var pixels: video.Frame = undefined;
        try machine.snapshotFrame(&pixels);
        try screenshot.write(init.io, init.gpa, output, &pixels, .exclusive);
    }
    var viewer: Spectator = .{ .io = init.io, .gpa = init.gpa, .title = std.fs.path.stem(path) };
    defer if (spectate) viewer.deinit();
    if (spectate) {
        if (spectator_log) |output| try viewer.openLog(output);
        state.viewer = &viewer;
        viewer.capture(machine, state.frame);
        viewer.update(&state, &batch, &map, "", false);
        if (local_viewer) try viewer.start();
    }
    while (try reader.interface.takeDelimiter('\n')) |line| {
        if (std.mem.startsWith(u8, line, "scan ")) {
            scan(init, machine, line[5..], record_writer != null) catch |err| {
                try replyError(&writer.interface, err);
                continue;
            };
            batch.clear();
            if (spectate) viewer.capture(machine, state.frame);
            if (spectate) viewer.update(&state, &batch, &map, "", false);
            try writer.interface.print("ok {d}\n", .{state.frame});
            try writer.interface.flush();
            continue;
        }
        var candidate_id: ?usize = null;
        var view = machine;
        var view_frame = state.frame;
        var request_line: []const u8 = line;
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        if (std.mem.eql(u8, tokens.next() orelse "", "candidate")) {
            const id = tokens.next();
            const candidate = batch.get(id) catch |err| {
                try replyError(&writer.interface, err);
                continue;
            };
            const verb = tokens.peek() orelse "";
            if (!std.mem.eql(u8, verb, "memory") and !std.mem.eql(u8, verb, "screen") and !std.mem.eql(u8, verb, "graphics") and !std.mem.eql(u8, verb, "map")) {
                try replyError(&writer.interface, error.InvalidCandidateQuery);
                continue;
            }
            candidate_id = try std.fmt.parseInt(usize, id.?, 10);
            view = candidate.machine;
            view_frame = candidate.frame;
            request_line = tokens.rest();
        }
        const command = parse(request_line, view) catch |err| {
            try replyError(&writer.interface, err);
            continue;
        };
        switch (command) {
            .quit => break,
            .say => |text| {
                if (!spectate) {
                    try replyError(&writer.interface, error.SpectatorDisabled);
                    continue;
                }
                viewer.update(&state, &batch, &map, text, true);
            },
            .actions => {
                try actions.list(&writer.interface, state.frame);
                continue;
            },
            .define => |definition| {
                actions.define(init.gpa, definition.name, definition.source) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
            },
            .undefine => |name| {
                actions.remove(init.gpa, name) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
            },
            .act => |expression| {
                var scratch = std.heap.ArenaAllocator.init(init.gpa);
                defer scratch.deinit();
                const sequence = actions.compile(scratch.allocator(), expression) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                try state.execute(arena, sequence);
                refreshWatch(init, machine, watch);
                if (record_writer) |output| try sequence.record(output);
                batch.clear();
                history.clear(init.gpa);
            },
            .probe => |request| {
                var movement: Movement = .{};
                var buffer: [256]u8 = undefined;
                var sequences = std.Io.Writer.fixed(&buffer);
                try request.sequences(&sequences);
                batch.explore(&state, &actions, sequences.buffered(), &movement) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                if (spectate) viewer.update(&state, &batch, &map, line, false);
                try movement.reply(&writer.interface, state.frame, batch.results);
                continue;
            },
            .explore => |sequences| {
                batch.explore(&state, &actions, sequences, null) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                if (spectate) viewer.update(&state, &batch, &map, line, false);
                try batch.reply(&writer.interface, &state);
                continue;
            },
            .keyframes => |request| {
                @import("contact_sheet.zig").writeHistory(init, request.path, request.diff, history.samples[0..history.len]) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                try writer.interface.print("ok {d} frames=", .{state.frame});
                for (history.samples[0..history.len], 0..) |sample, i| {
                    if (i != 0) try writer.interface.writeByte(',');
                    try writer.interface.print("{d}", .{sample.elapsed});
                }
                try writer.interface.writeByte('\n');
                try writer.interface.flush();
                continue;
            },
            .sheet => |request| {
                @import("contact_sheet.zig").write(init, request.path, request.diff, &state, batch.results) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
            },
            .commit => |id| {
                const selected = batch.get(id) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                machine.* = selected.machine.*;
                refreshWatch(init, machine, watch);
                state.frame = selected.frame;
                if (spectate) viewer.capture(machine, state.frame);
                state.lag = selected.lag;
                state.polls.?.clearRetainingCapacity();
                try state.polls.?.appendSlice(arena, selected.polls);
                if (record_writer) |output| try selected.sequence.record(output);
                batch.clear();
                history.clear(init.gpa);
            },
            .checkpoints => {
                try writer.interface.print("ok {d} count={d}", .{ state.frame, state.slots.count() });
                for (state.slots.keys(), state.slots.values()) |name, slot| {
                    try writer.interface.print(" {s}={d}", .{ if (name.len == 0) "-" else name, slot.frame });
                }
                try writer.interface.writeByte('\n');
                try writer.interface.flush();
                continue;
            },
            .polls => {
                const samples = state.polls.?.items;
                try writer.interface.print("ok {d} lag={d} polls={s}\n", .{
                    state.frame, state.lag, if (samples.len == 0) "-" else samples,
                });
                try writer.interface.flush();
                continue;
            },
            .search => |request| {
                search.apply(init.gpa, machine, request) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                try search.reply(&writer.interface, state.frame, request);
                continue;
            },
            .map => |args| {
                if (map_rom == null) map_rom = std.fmt.bytesToHex(hash(rom), .lower);
                var pixels: video.Frame = undefined;
                const digest = frameDigest(view, &pixels);
                const screen = if (digest) |value| std.fmt.bytesToHex(value[0..8].*, .lower) else null;
                map.run(init, args, &map_rom.?, .{
                    .frame = view_frame,
                    .candidate = candidate_id,
                    .screen = if (screen) |*hex| hex else null,
                }, &writer.interface) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                if (spectate) viewer.update(&state, &batch, &map, "", false);
                try writer.interface.flush();
                continue;
            },
            .graphics => |request| {
                const baseline = if (request.diff) reference: {
                    if (request.from == null and view != machine) break :reference &machine.machine;
                    const name = request.from orelse "-";
                    const slot = state.slots.get(if (std.mem.eql(u8, name, "-")) "" else name) orelse {
                        try replyError(&writer.interface, error.NoCheckpoint);
                        continue;
                    };
                    break :reference &slot.machine.state.state;
                } else null;
                Graphics.write(&writer.interface, view_frame, &view.machine, request, baseline) catch |err| {
                    try replyError(&writer.interface, err);
                };
                continue;
            },
            .memory => |bytes| {
                try writer.interface.print("ok {d} data={x}\n", .{ view_frame, bytes });
                try writer.interface.flush();
                continue;
            },
            .advance => |request| {
                var wait: Wait = .{ .event = request.event orelse .@"input-polled" };
                switch (wait.event) {
                    .@"input-polled" => {},
                    .@"memory-changed" => |bytes| wait.baseline = try init.gpa.dupe(u8, bytes),
                    .@"screen-changed", .@"screen-stable" => machine.snapshotFrame(&wait.frames[0]) catch |err| {
                        try replyError(&writer.interface, err);
                        continue;
                    },
                }
                defer if (wait.baseline) |bytes| init.gpa.free(bytes);
                if (request.limit) |limit| {
                    history.start(init.gpa, machine, limit) catch |err| {
                        try replyError(&writer.interface, err);
                        continue;
                    };
                } else history.clear(init.gpa);
                const elapsed = try state.advance(arena, request.step, if (request.event != null) &wait else null, if (request.limit != null) &history else null);
                batch.clear();
                refreshWatch(init, machine, watch);
                if (spectate) viewer.update(&state, &batch, &map, line, false);
                const reason: []const u8 = if (wait.matched) @tagName(wait.event) else if (request.event == null) "step" else "limit";
                if (record_writer) |output| try output.print("step {d} {s}\n", .{ elapsed, request.inputs });
                try writer.interface.print("ok {d} elapsed={d} reason={s}\n", .{ state.frame, elapsed, reason });
                try writer.interface.flush();
                continue;
            },
            .control => |control| {
                state.apply(arena, control) catch |err| switch (err) {
                    error.NoCheckpoint, error.NoGyroscope, error.NoTiltSensor, error.NoSolarSensor => {
                        try replyError(&writer.interface, err);
                        continue;
                    },
                    else => return err,
                };
                if (spectate and control == .restore) viewer.capture(machine, state.frame);
                if (control != .checkpoint and control != .drop) batch.clear();
                if (control == .step or control == .restore) {
                    history.clear(init.gpa);
                    refreshWatch(init, machine, watch);
                }
                if (record_writer) |output| try output.print("{s}\n", .{line});
            },
            .screen => |output| {
                var pixels: video.Frame = undefined;
                view.snapshotFrame(&pixels) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
                screenshot.write(init.io, init.gpa, output, &pixels, .exclusive) catch |err| {
                    try replyError(&writer.interface, err);
                    continue;
                };
            },
        }
        if (spectate) switch (command) {
            .act, .commit, .control => viewer.update(&state, &batch, &map, line, false),
            else => {},
        };
        try writer.interface.print("ok {d}\n", .{if (view == machine) state.frame else view_frame});
        try writer.interface.flush();
    }
    if (recording) |*file| {
        var pixels: video.Frame = undefined;
        const digest = frameDigest(machine, &pixels);
        var footer_buffer: [128]u8 = undefined;
        const footer = try transcriptFooter(&footer_buffer, state.frame, digest);
        try record_file_writer.interface.print("{s}\n", .{footer});
        try record_file_writer.interface.flush();
        try file.link(init.io);
    }
    if (save) |*session| try session.flush(init.io);
    if (spectator_log != null) try viewer.finishLog();
}

// Publishing is best-effort after startup. A missing sink cannot undo a step.
fn refreshWatch(init: std.process.Init, machine: *const zaza.Emulator, watch: ?[]const u8) void {
    const output = watch orelse return;
    var pixels: video.Frame = undefined;
    machine.snapshotFrame(&pixels) catch |err| return std.log.warn("watch snapshot failed: {s}", .{@errorName(err)});
    screenshot.write(init.io, init.gpa, output, &pixels, .replace) catch |err| std.log.warn("watch update failed: {s}", .{@errorName(err)});
}

fn scan(init: std.process.Init, machine: *zaza.Emulator, path: []const u8, recording: bool) !void {
    if (recording) return error.ScanDuringRecording;
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(zaza.EReader.max_file + 1));
    defer init.gpa.free(raw);
    try machine.scanCard(raw);
}

fn restoreClockOptions(options: cartridge.Options, emulator_options: *zaza.Options, header: []const u8) !void {
    if (std.mem.indexOf(u8, header, " rtc=")) |index| {
        const seed = std.fmt.parseInt(i64, header[index + 5 ..], 10) catch return error.InvalidTranscriptCommand;
        if (options.rtc_enabled == false or (options.rtc_start != null and options.rtc_start.? != seed))
            return error.TranscriptStartMismatch;
        emulator_options.rtc_enabled = true;
        emulator_options.rtc_start = seed;
    } else if (options.rtc_enabled == null) emulator_options.rtc_enabled = false;
}

pub fn replayTranscript(
    init: std.process.Init,
    options: cartridge.Options,
    rom_path: []const u8,
    paths: ReplayPaths,
) !void {
    const frame = try verifyTranscript(init, options, rom_path, paths);
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.print("ok {d}\n", .{frame});
    try stdout.interface.flush();
}

pub fn verifyTranscript(
    init: std.process.Init,
    options: cartridge.Options,
    rom_path: []const u8,
    paths: ReplayPaths,
) !u64 {
    const file = try std.Io.Dir.cwd().openFile(init.io, paths.transcript, .{});
    defer file.close(init.io);
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(init.io, &buffer);
    const reader = &file_reader.interface;
    // Detect Zaza exports by their ZIP signature so renamed transcripts still work.
    const signature = reader.peek(std.zip.local_file_header_sig.len) catch |err| switch (err) {
        error.EndOfStream => return error.IncompleteTranscript,
        else => return err,
    };
    if (std.mem.eql(u8, signature, &std.zip.local_file_header_sig)) {
        if (paths.verify_movie or paths.movie_output != null) return error.UnsupportedMovieSource;
        const Replay = @import("../desktop/shared_replay.zig");
        const arena = init.arena.allocator();
        const bundle = try Replay.Bundle.read(arena, init.io, file);
        const rom = try cartridge.loadRom(init.io, arena, rom_path);
        var player = try Replay.Player.init(arena, bundle, rom, try options.emulatorOptions(init.io, arena));
        while (try player.next()) {}
        if (paths.image) |output| {
            var pixels: video.Frame = undefined;
            try player.machine.snapshotFrame(&pixels);
            try screenshot.write(init.io, init.gpa, output, &pixels, .exclusive);
        }
        return player.frame;
    }
    const version = try reader.takeDelimiter('\n') orelse return error.IncompleteTranscript;
    const desktop_recording = std.mem.eql(u8, version, "zaza-session 2");
    if (paths.movie_output != null and desktop_recording) return error.UnsupportedMovieSource;
    if (paths.verify_movie and !std.mem.eql(u8, version, Movie.version)) return error.UnsupportedMovieVersion;
    if (!paths.verify_movie and !desktop_recording and !std.mem.eql(u8, version, transcript_version))
        return error.UnsupportedTranscriptVersion;

    const arena = init.arena.allocator();
    const rom = try cartridge.loadRom(init.io, arena, rom_path);
    var emulator_options = try options.emulatorOptions(init.io, arena);
    if (desktop_recording) emulator_options.rtc_enabled = false; // Restored from the checkpoint.
    const start_header = if (!desktop_recording)
        try reader.takeDelimiter('\n') orelse return error.IncompleteTranscript
    else
        null;
    if (start_header) |header| try restoreClockOptions(options, &emulator_options, header);
    const machine = try arena.create(zaza.Emulator);
    try machine.init(rom, emulator_options);
    if (!desktop_recording) try options.save.loadInitial(init.io, arena, machine.saveMemory());
    if (desktop_recording) {
        const kind_line = try reader.takeDelimiter('\n') orelse return error.IncompleteTranscript;
        const prefix = "save-type ";
        if (!std.mem.startsWith(u8, kind_line, prefix)) return error.InvalidTranscriptCommand;
        machine.saveMemory().kind = std.meta.stringToEnum(zaza.SaveMemory.Kind, kind_line[prefix.len..]) orelse return error.InvalidTranscriptCommand;
        const Store = @import("../state/state_file.zig");
        var store = try Store.init(arena, init.io, std.fs.path.dirname(paths.transcript) orelse ".", machine, machine.saveMemory().kind);
        store.recorded_hardware = true;
        store.load(init.gpa, init.io, 0, machine) catch |err| switch (err) {
            // An extracted portable replay keeps its checkpoint beside the transcript.
            error.FileNotFound => {
                const folder = try std.Io.Dir.cwd().openDir(init.io, std.fs.path.dirname(paths.transcript) orelse ".", .{});
                defer folder.close(init.io);
                try store.readState(folder, "Quick.state", init.gpa, init.io, machine);
            },
            else => return err,
        };
    } else {
        var header_buffer: [256]u8 = undefined;
        const expected_header = try transcriptHeader(&header_buffer, rom, emulator_options, machine);
        if (!std.mem.eql(u8, start_header.?, expected_header)) return error.TranscriptStartMismatch;
    }

    var state: State = .{ .machine = machine, .allocator = init.gpa };
    defer state.deinit();
    if (paths.verify_movie) return Movie.verify(init.gpa, reader, machine);
    if (paths.movie_output) |output| {
        const header = try arena.dupe(u8, start_header.?);
        const initial = try arena.create(zaza.Emulator.Checkpoint);
        machine.checkpoint(initial);
        state.track_route = true;
        const codec = zaza.StateCodec.init(machine);
        const frames = try replayBody(init, reader, &state, false, null, null);
        try Movie.write(init, output, header, codec, initial, state.route, frames);
        return frames;
    }
    return replayBody(init, reader, &state, desktop_recording, paths.image, null);
}

fn replayBody(init: std.process.Init, reader: *std.Io.Reader, state: *State, desktop_recording: bool, image: ?[]const u8, record: ?*std.Io.Writer) !u64 {
    const arena = init.arena.allocator();
    const machine = state.machine;
    var freezes: std.ArrayList(Operation) = .empty;
    while (try reader.takeDelimiter('\n')) |line| {
        if (desktop_recording and try RecordedClock.apply(machine, line)) continue;
        if (desktop_recording and try recordedCheats(arena, &freezes, line)) {
            state.cheats = freezes.items;
            state.cheats_changed = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "end ")) {
            var pixels: video.Frame = undefined;
            const digest = frameDigest(machine, &pixels);
            var footer_buffer: [128]u8 = undefined;
            const expected_footer = try transcriptFooter(&footer_buffer, state.frame, digest);
            if (!std.mem.eql(u8, line, expected_footer)) return error.TranscriptResultMismatch;
            if (try reader.takeDelimiter('\n') != null) return error.TrailingTranscriptData;
            if (image) |output| {
                if (digest == null) return error.UnsupportedDisplayMode;
                try screenshot.write(init.io, init.gpa, output, &pixels, .exclusive);
            }
            return state.frame;
        }
        switch (parse(line, machine) catch return error.InvalidTranscriptCommand) {
            .control => |control| {
                try state.apply(arena, control);
                if (record) |writer| try writer.print("{s}\n", .{line});
            },
            .say, .act, .define, .undefine, .actions, .screen, .sheet, .keyframes, .probe, .explore, .commit, .checkpoints, .polls, .map, .graphics, .memory, .search, .advance, .quit => return error.InvalidTranscriptCommand,
        }
    }
    return error.IncompleteTranscript;
}

pub fn applyRecordedSensor(machine: *zaza.Emulator, line: []const u8) !bool {
    if (std.mem.startsWith(u8, line, "battle-chip ") or std.mem.startsWith(u8, line, "progress-chip ") or std.mem.startsWith(u8, line, "beast-chip ")) {
        machine.machine.bus.serial.selectGate((try parse(line, machine)).control.battle_chip);
        return true;
    }
    if (std.mem.startsWith(u8, line, "gyro ")) {
        try setGyro(machine, (try parse(line, machine)).control.gyro);
        return true;
    }
    const prefix = "sunlight ";
    if (std.mem.startsWith(u8, line, "tilt ")) {
        const command = try parse(line, machine);
        const sensor = if (machine.machine.bus.tilt) |*t| t else return error.NoTiltSensor;
        sensor.input = command.control.tilt;
        return true;
    }
    if (!std.mem.startsWith(u8, line, prefix)) return false;
    const command = try parse(line, machine);
    try setSunlight(machine, command.control.sunlight);
    return true;
}

fn setGyro(machine: *zaza.Emulator, rate: i8) !void {
    const gyro = if (machine.machine.bus.gyro) |*g| g else return error.NoGyroscope;
    gyro.rate = rate;
}

fn setSunlight(machine: *zaza.Emulator, level: u8) !void {
    const solar = if (machine.machine.bus.solar) |*s| s else return error.NoSolarSensor;
    solar.level = level;
}

pub const RecordedClock = struct {
    seconds: i64,
    phase: u24,

    pub fn apply(machine: *zaza.Emulator, line: []const u8) !bool {
        if (!std.mem.startsWith(u8, line, "rtc-wall ")) return false;
        var parts = std.mem.tokenizeScalar(u8, line[9..], ' ');
        const seconds = try std.fmt.parseInt(i64, parts.next() orelse return error.InvalidTranscriptCommand, 10);
        const phase = try std.fmt.parseInt(u24, parts.next() orelse return error.InvalidTranscriptCommand, 10);
        if (parts.next() != null) return error.InvalidTranscriptCommand;
        try (RecordedClock{ .seconds = seconds, .phase = phase }).restore(machine);
        return true;
    }

    pub fn restore(self: RecordedClock, machine: *zaza.Emulator) !void {
        const rtc = if (machine.machine.bus.rtc) |*rtc| rtc else return error.TranscriptStartMismatch;
        rtc.host_driven = true;
        if (rtc.setSeconds(self.seconds)) machine.machine.bus.requestInterrupt(1 << 13);
        rtc.phase = self.phase;
    }
};

pub fn recordedCheats(arena: std.mem.Allocator, freezes: *std.ArrayList(Operation), line: []const u8) !bool {
    if (std.mem.eql(u8, line, "freeze-clear")) {
        freezes.clearRetainingCapacity();
        return true;
    }
    if (std.mem.startsWith(u8, line, "cheat-op ")) {
        const parsed = try std.json.parseFromSlice(Operation, arena, line[9..], .{});
        defer parsed.deinit();
        const op = parsed.value;
        try op.validate();
        try freezes.append(arena, op);
        return true;
    }
    if (std.mem.startsWith(u8, line, "freeze ")) {
        var fields = std.mem.tokenizeScalar(u8, line[7..], ' ');
        const width = std.meta.stringToEnum(Operation.Width, fields.next() orelse return error.InvalidTranscriptCommand) orelse return error.InvalidTranscriptCommand;
        const address = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidTranscriptCommand, 16);
        const value = try std.fmt.parseInt(u16, fields.next() orelse return error.InvalidTranscriptCommand, 16);
        if (fields.next() != null) return error.InvalidTranscriptCommand;
        try freezes.append(arena, try Operation.init(width, address, value));
        return true;
    }
    return false;
}

const State = struct {
    viewer: ?*Spectator = null,
    render_last: bool = false,
    machine: *zaza.Emulator,
    patches: Operation.RomPatches = .{},
    cheats_changed: bool = false,
    cheats: []const Operation = &.{},
    frame: u64 = 0,
    lag: u64 = 0,
    // Only interactive sessions retain the latest step for inspection.
    polls: ?std.ArrayList(u8) = null,
    allocator: std.mem.Allocator,
    slots: std.StringArrayHashMapUnmanaged(*Slot) = .empty,
    step_start: ?*zaza.Emulator.Checkpoint = null,

    track_route: bool = false,
    route: ?*const Movie.Node = null,
    const Slot = struct { machine: zaza.Emulator.Checkpoint, frame: u64, lag: u64, route: ?*const Movie.Node };

    fn deinit(self: *State) void {
        for (self.slots.keys(), self.slots.values()) |name, slot| {
            self.allocator.free(name);
            self.allocator.destroy(slot);
        }
        self.slots.deinit(self.allocator);
    }

    fn getSlot(self: *State, name: []const u8) !*Slot {
        if (self.slots.get(name)) |slot| return slot;
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        const slot = try self.allocator.create(Slot);
        errdefer self.allocator.destroy(slot);
        try self.slots.put(self.allocator, key, slot);
        return slot;
    }

    fn apply(self: *State, arena: std.mem.Allocator, control: Control) !void {
        switch (control) {
            .battle_chip => |chip| self.machine.machine.bus.serial.selectGate(chip),
            .gyro => |rate| try setGyro(self.machine, rate),
            .tilt => |axes| {
                const sensor = if (self.machine.machine.bus.tilt) |*t| t else return error.NoTiltSensor;
                sensor.input = axes;
            },
            .sunlight => |level| try setSunlight(self.machine, level),
            .checkpoint => |name| {
                const slot = try self.getSlot(name);
                self.machine.checkpoint(&slot.machine);
                slot.frame = self.frame;
                slot.lag = self.lag;
                slot.route = self.route;
            },
            .drop => |name| {
                const item = self.slots.fetchOrderedRemove(name) orelse return error.NoCheckpoint;
                self.allocator.free(item.key);
                self.allocator.destroy(item.value);
            },
            .restore => |name| {
                const slot = self.slots.get(name) orelse return error.NoCheckpoint;
                self.machine.restore(&slot.machine);
                self.frame = slot.frame;
                self.lag = slot.lag;
                self.route = slot.route;
                if (self.polls) |*polls| polls.clearRetainingCapacity();
            },
            .step => |step| _ = try self.advance(arena, step, null, null),
        }
        if (self.track_route) {
            switch (control) {
                .checkpoint, .restore, .drop => return,
                else => {},
            }
            const node = try arena.create(Movie.Node);
            // Reject unsupported controls only if they survive the final restore.
            node.* = if (control == .step and !control.step.cheat_button)
                .{ .previous = self.route, .frames = control.step.frames, .buttons = control.step.buttons }
            else
                .{ .previous = self.route, .frames = 0, .buttons = 0 };
            self.route = node;
        }
    }

    fn execute(self: *State, arena: std.mem.Allocator, sequence: Actions.Sequence) !void {
        for (sequence.steps) |step| _ = try self.advance(arena, step, null, null);
    }

    fn advance(self: *State, arena: std.mem.Allocator, step: Step, wait: ?*Wait, history: ?*History) !u32 {
        if (self.cheats_changed) {
            try self.patches.rebuild(arena, self.machine.machine.bus.rom, self.cheats);
            self.cheats_changed = false;
        }
        const m = &self.machine.machine;
        // Any frame can be the observation frame when waiting for an event.
        var skip = self.render_last and wait == null and history == null and step.frames > 1;
        if (skip) {
            // STOP can suspend scanout halfway down the screen. Keep a separate
            // rollback point so a later wake can finish that same frame.
            if (self.step_start == null) self.step_start = try arena.create(zaza.Emulator.Checkpoint);
            self.machine.checkpoint(self.step_start.?);
        }
        defer m.scanline_cache.skip_pixels = false;
        const initial_lag = self.lag;
        if (self.polls) |*polls| polls.clearRetainingCapacity();
        var i: u32 = 0;
        while (i < step.frames) {
            m.scanline_cache.skip_pixels = skip and i + 1 < step.frames;
            try Operation.runFrame(self.cheats, self.patches.image, self.machine, step.buttons, step.cheat_button);
            if (m.scanline_cache.skip_pixels and m.bus.waitingInStop()) {
                // Sessions have no external audio sink. Retry once with complete
                // scanlines, leaving the user's checkpoint and transcript alone.
                self.machine.restore(self.step_start.?);
                self.lag = initial_lag;
                if (self.polls) |*polls| polls.clearRetainingCapacity();
                skip = false;
                i = 0;
                continue;
            }
            const polled = self.machine.inputPolled();
            if (!polled) self.lag += 1;
            if (self.polls) |*polls| {
                try polls.append(arena, if (polled) '1' else '0');
            }
            i += 1;
            if (history) |capture| capture.observe(self.machine, i);
            if (wait) |w| {
                w.matched = w.observe(self.machine);
            }
            const done = i == step.frames or (wait != null and wait.?.matched);
            if (self.viewer) |viewer| {
                if (done or (!skip and i % 4 == 0)) viewer.capture(self.machine, self.frame + i);
            }
            if (done) break;
        }
        self.frame += i;
        return i;
    }
};

// Each batch owns its emulator copies and input text until selection or replacement.
const Batch = struct {
    storage: ?std.heap.ArenaAllocator = null,
    results: []Candidate = &.{},

    const Candidate = struct {
        machine: *zaza.Emulator,
        sequence: Actions.Sequence,
        frame: u64,
        lag: u64,
        polls: []u8,
    };

    fn clear(self: *Batch) void {
        if (self.storage) |*storage| storage.deinit();
        self.* = .{};
    }

    fn get(self: *const Batch, token: ?[]const u8) !*const Candidate {
        const id = std.fmt.parseInt(usize, token orelse return error.InvalidCandidate, 10) catch return error.InvalidCandidate;
        if (id == 0 or id > self.results.len) return error.InvalidCandidate;
        return &self.results[id - 1];
    }

    fn explore(self: *Batch, active: *const State, actions: *const Actions, sequences: []const u8, movement: ?*Movement) !void {
        var storage = std.heap.ArenaAllocator.init(active.allocator);
        errdefer storage.deinit();
        const arena = storage.allocator();
        const results = try arena.alloc(Candidate, 1 + std.mem.countScalar(u8, sequences, '|'));
        var alternatives = std.mem.splitScalar(u8, sequences, '|');
        // Validate every alternative before emulating any of them.
        for (results) |*result| result.sequence = try actions.compile(arena, alternatives.next().?);

        const logging = @import("logging.zig");
        logging.speculative_frame = true;
        defer logging.speculative_frame = false;
        for (results) |*result| {
            result.machine = try arena.create(zaza.Emulator);
            result.machine.* = active.machine.*;
            result.machine.setAudioCapture(null);
            result.frame = active.frame;
            result.lag = active.lag;
        }
        if (movement) |probe| {
            try probe.run(arena, results);
        } else {
            var trial: State = .{ .machine = undefined, .allocator = active.allocator, .render_last = active.render_last };
            for (results) |*result| {
                trial.machine = result.machine;
                trial.frame = result.frame;
                trial.lag = result.lag;
                trial.polls = .empty;
                try trial.execute(arena, result.sequence);
                result.frame = trial.frame;
                result.lag = trial.lag;
                result.polls = trial.polls.?.items;
            }
        }
        self.clear();
        self.* = .{ .storage = storage, .results = results };
    }

    fn reply(self: *const Batch, writer: *std.Io.Writer, active: *const State) !void {
        try writer.print("ok {d} count={d}", .{ active.frame, self.results.len });
        var pixels: video.Frame = undefined;
        for (self.results, 1..) |result, id| {
            var changed: usize = 0;
            for ([_]zaza.Emulator.WorkRam{ .ewram, .iwram }) |region| {
                for (active.machine.workRam(region), result.machine.workRam(region)) |a, b| changed += @intFromBool(a != b);
            }
            try writer.print(" id={d} elapsed={d} lag={d} ram={d} screen=", .{ id, result.frame - active.frame, result.lag - active.lag, changed });
            if (frameDigest(result.machine, &pixels)) |digest| {
                try writer.print("{x}", .{digest[0..8]});
            } else try writer.writeAll("unavailable");
        }
        try writer.writeByte('\n');
        try writer.flush();
    }
};

const Event = union(enum) {
    @"input-polled",
    @"memory-changed": []const u8,
    @"screen-changed",
    @"screen-stable": u32,
};

const Wait = struct {
    event: Event,
    matched: bool = false,
    baseline: ?[]const u8 = null,
    frames: [2]video.Frame = undefined,
    previous: u1 = 0,
    previous_visible: bool = true,
    unchanged: u32 = 0,

    fn observe(self: *Wait, machine: *const zaza.Emulator) bool {
        switch (self.event) {
            .@"input-polled" => return machine.inputPolled(),
            .@"memory-changed" => |bytes| return !std.mem.eql(u8, self.baseline.?, bytes),
            .@"screen-changed", .@"screen-stable" => {},
        }

        const before = &self.frames[self.previous];
        const after = &self.frames[self.previous ^ 1];
        machine.snapshotFrame(after) catch {
            self.previous_visible = false;
            self.unchanged = 0;
            return false;
        };
        const changed = !std.mem.eql(u8, std.mem.asBytes(before), std.mem.asBytes(after));
        if (self.event == .@"screen-changed") return changed;

        self.previous ^= 1;
        self.unchanged = if (changed or !self.previous_visible) 0 else self.unchanged + 1;
        self.previous_visible = true;
        return self.unchanged >= self.event.@"screen-stable";
    }
};

const Step = Actions.Step;

const Control = union(enum) {
    gyro: i8,
    tilt: zaza.Tilt.Axes,
    battle_chip: ?zaza.BattleChipGate.Selection,
    sunlight: u8,
    checkpoint: []const u8,
    restore: []const u8,
    drop: []const u8,
    step: Step,
};

const SheetRequest = struct { path: []const u8, diff: bool };

const Command = union(enum) {
    quit,
    say: []const u8,
    actions,
    define: struct { name: []const u8, source: []const u8 },
    undefine: []const u8,
    act: []const u8,
    probe: Movement.Request,
    explore: []const u8,
    sheet: SheetRequest,
    keyframes: SheetRequest,
    commit: []const u8,
    checkpoints,
    polls,
    map: []const u8,
    graphics: Graphics.Request,
    memory: []const u8,
    search: MemorySearch.Request,
    advance: struct { event: ?Event, limit: ?usize, step: Step, inputs: []const u8 },
    control: Control,
    screen: []const u8,
};

fn replyError(writer: *std.Io.Writer, err: anyerror) !void {
    try writer.print("error {s}\n", .{@errorName(err)});
    try writer.flush();
}

fn hash(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    Blake3.hash(bytes, &digest, .{});
    return digest;
}

fn transcriptHeader(
    buffer: []u8,
    rom: []const u8,
    options: zaza.Options,
    machine: *zaza.Emulator,
) ![]const u8 {
    const save = machine.saveMemory();
    const header = try std.fmt.bufPrint(buffer, "start {s} {s} {s} {s} {s}", .{
        @tagName(options.boot),
        &std.fmt.bytesToHex(hash(rom), .lower),
        &std.fmt.bytesToHex(hash(options.bios), .lower),
        @tagName(save.kind),
        &std.fmt.bytesToHex(hash(save.bytes()), .lower),
    });
    if (machine.machine.bus.rtc != null) {
        const suffix = try std.fmt.bufPrint(buffer[header.len..], " rtc={d}", .{options.rtc_start});
        return buffer[0 .. header.len + suffix.len];
    }
    return header;
}

pub fn transcriptFooter(buffer: []u8, frame: u64, digest: ?Digest) ![]const u8 {
    if (digest) |value| {
        return std.fmt.bufPrint(buffer, "end {d} {s}", .{
            frame, &std.fmt.bytesToHex(value, .lower),
        });
    }
    return std.fmt.bufPrint(buffer, "end {d} unavailable", .{frame});
}

pub fn frameDigest(machine: *const zaza.Emulator, pixels: *video.Frame) ?Digest {
    machine.snapshotFrame(pixels) catch return null;
    var hasher = Blake3.init(.{});
    for (pixels) |*row| {
        var rgb: [video.width * 3]u8 = undefined;
        for (row, 0..) |pixel, index| {
            rgb[index * 3 ..][0..3].* = .{ pixel.red, pixel.green, pixel.blue };
        }
        hasher.update(&rgb);
    }
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

pub const parseFrameInput = Actions.parseFrameInput;

// Borrow physical RAM directly so inspection never issues guest bus accesses.
// The slice stays live while a wait advances the machine.
fn parseMemory(machine: *const zaza.Emulator, words: *std.mem.TokenIterator(u8, .any)) ![]const u8 {
    const token = words.next() orelse return error.MissingAddress;
    const hex = if (std.ascii.startsWithIgnoreCase(token, "0x")) token[2..] else token;
    const address = std.fmt.parseInt(u32, hex, 16) catch return error.InvalidAddress;
    const ram = switch (address >> 24) {
        2 => machine.workRam(.ewram),
        3 => machine.workRam(.iwram),
        else => return error.InvalidMemoryRange,
    };
    const offset = address & 0x00ff_ffff;
    const option = words.peek() orelse "";
    var length: usize = 1;
    if (std.mem.startsWith(u8, option, "bytes=")) {
        _ = words.next();
        length = std.fmt.parseInt(usize, option["bytes=".len..], 10) catch return error.InvalidMemoryRange;
    }
    if (length == 0 or offset >= ram.len or length > ram.len - offset) return error.InvalidMemoryRange;
    return ram[offset..][0..length];
}

fn parse(line: []const u8, machine: *const zaza.Emulator) !Command {
    var words = std.mem.tokenizeAny(u8, line, " \t\r");
    const verb = words.next() orelse return error.EmptyCommand;
    if (std.mem.eql(u8, verb, "quit") and words.next() == null) return .quit;
    if (std.mem.eql(u8, verb, "say")) {
        const text = std.mem.trim(u8, words.rest(), " \t\r");
        if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidCommentary;
        return .{ .say = text };
    }
    if (std.mem.eql(u8, verb, "actions") and words.next() == null) return .actions;
    if (std.mem.eql(u8, verb, "define")) {
        const name = words.next() orelse return error.MissingActionName;
        return .{ .define = .{ .name = name, .source = words.rest() } };
    }
    if (std.mem.eql(u8, verb, "undefine")) {
        const name = words.next() orelse return error.MissingActionName;
        if (words.next() != null) return error.UnexpectedArgument;
        return .{ .undefine = name };
    }
    if (std.mem.eql(u8, verb, "act")) return .{ .act = words.rest() };
    if (std.mem.eql(u8, verb, "probe")) return .{ .probe = try Movement.Request.parse(&words) };
    if (std.mem.eql(u8, verb, "explore")) return .{ .explore = words.rest() };
    if (std.mem.eql(u8, verb, "sheet") or std.mem.eql(u8, verb, "keyframes")) {
        const diff = std.mem.eql(u8, words.peek() orelse "", "--diff");
        if (diff) _ = words.next();
        const path = std.mem.trim(u8, words.rest(), " \t\r");
        if (path.len == 0) return error.MissingOutputPath;
        const output: SheetRequest = .{ .path = path, .diff = diff };
        return if (std.mem.eql(u8, verb, "sheet")) .{ .sheet = output } else .{ .keyframes = output };
    }
    if (std.mem.eql(u8, verb, "commit")) {
        const id = words.next() orelse return error.InvalidCandidate;
        if (words.next() != null) return error.UnexpectedArgument;
        return .{ .commit = id };
    }
    if (std.mem.eql(u8, verb, "polls") and words.next() == null) return .polls;
    if (std.mem.eql(u8, verb, "checkpoints") and words.next() == null) return .checkpoints;
    inline for (.{ "checkpoint", "restore", "drop" }) |action| {
        if (std.mem.eql(u8, verb, action)) {
            const name = words.next() orelse "";
            if (words.next() != null or std.mem.eql(u8, name, "-")) return error.InvalidCheckpointName;
            for (name) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidCheckpointName;
            }
            return .{ .control = @unionInit(Control, action, name) };
        }
    }
    const gates = std.StaticStringMap(zaza.BattleChipGate.Kind).initComptime(.{
        .{ "battle-chip", .original }, .{ "progress-chip", .progress }, .{ "beast-chip", .beast },
    });
    if (gates.get(verb)) |kind| {
        const arg = words.next() orelse return error.InvalidBattleChip;
        if (words.next() != null) return error.InvalidBattleChip;
        const id = if (std.mem.eql(u8, arg, "off")) null else try std.fmt.parseInt(u16, arg, 10);
        return .{ .control = .{ .battle_chip = if (id) |value| .{ .id = value, .kind = if (kind == .beast) .beastForRom(machine.machine.bus.rom) else kind } else null } };
    }
    if (std.mem.eql(u8, verb, "gyro")) {
        const rate = std.fmt.parseInt(i8, words.next() orelse return error.InvalidGyro, 10) catch return error.InvalidGyro;
        if (@abs(rate) > 100 or words.next() != null) return error.InvalidGyro;
        return .{ .control = .{ .gyro = rate } };
    }
    if (std.mem.eql(u8, verb, "tilt")) {
        const x = std.fmt.parseInt(i8, words.next() orelse return error.InvalidTilt, 10) catch return error.InvalidTilt;
        const y = std.fmt.parseInt(i8, words.next() orelse return error.InvalidTilt, 10) catch return error.InvalidTilt;
        if (@abs(x) > 100 or @abs(y) > 100 or words.next() != null) return error.InvalidTilt;
        return .{ .control = .{ .tilt = .{ .x = x, .y = y } } };
    }
    if (std.mem.eql(u8, verb, "sunlight")) {
        const level = std.fmt.parseInt(u8, words.next() orelse return error.InvalidSunlight, 10) catch return error.InvalidSunlight;
        if (level > 100 or words.next() != null) return error.InvalidSunlight;
        return .{ .control = .{ .sunlight = level } };
    }
    if (std.mem.eql(u8, verb, "map")) return .{ .map = words.rest() };
    if (std.mem.eql(u8, verb, "graphics")) return .{ .graphics = try Graphics.Request.parse(&words) };
    if (std.mem.eql(u8, verb, "memory-search")) return .{ .search = try MemorySearch.Request.parse(&words) };
    if (std.mem.eql(u8, verb, "memory")) {
        const bytes = try parseMemory(machine, &words);
        if (words.next() != null) return error.UnexpectedArgument;
        return .{ .memory = bytes };
    }
    if (std.mem.eql(u8, verb, "screen")) {
        const path = std.mem.trim(u8, words.rest(), " \t\r");
        if (path.len == 0) return error.MissingOutputPath;
        return .{ .screen = path };
    }
    const until = std.mem.eql(u8, verb, "run-until");
    if (until or std.mem.eql(u8, verb, "step")) {
        var event: Event = .@"input-polled";
        if (until) {
            const name = words.next() orelse return error.MissingEvent;
            if (std.mem.eql(u8, name, "memory-changed")) {
                event = .{ .@"memory-changed" = try parseMemory(machine, &words) };
            } else if (std.mem.eql(u8, name, "screen-changed")) {
                event = .@"screen-changed";
            } else if (std.mem.eql(u8, name, "screen-stable")) {
                event = .{ .@"screen-stable" = 3 };
            } else if (!std.mem.eql(u8, name, "input-polled")) return error.UnknownEvent;
        }
        const count = words.next() orelse return error.MissingFrameCount;
        const frames = try std.fmt.parseInt(u32, count, 10);
        if (frames == 0) return error.InvalidFrameCount;
        if (event == .@"screen-stable") {
            const option = words.peek() orelse "";
            if (std.mem.startsWith(u8, option, "stable=")) {
                _ = words.next();
                const n = std.fmt.parseInt(u32, option["stable=".len..], 10) catch return error.InvalidStableCount;
                if (n == 0) return error.InvalidStableCount;
                event = .{ .@"screen-stable" = n };
            }
        }
        var limit: ?usize = null;
        const capture = words.peek() orelse "";
        if (std.mem.startsWith(u8, capture, "keyframes=")) {
            _ = words.next();
            const n = std.fmt.parseInt(usize, capture["keyframes=".len..], 10) catch return error.InvalidKeyframeCount;
            if (n < 3 or n > History.maximum) return error.InvalidKeyframeCount;
            limit = n;
        }
        const inputs = std.mem.trim(u8, words.rest(), " \t\r");
        const held = if (until and inputs.len == 0) "none" else inputs;
        var buttons = std.mem.tokenizeAny(u8, held, " \t\r");
        const frame = try parseFrameInput(&buttons);
        const step: Step = .{ .frames = frames, .buttons = frame.buttons, .cheat_button = frame.cheat_button };
        if (until or limit != null) return .{ .advance = .{ .event = if (until) event else null, .limit = limit, .step = step, .inputs = held } };
        return .{ .control = .{ .step = step } };
    }
    return error.UnknownCommand;
}

const LinkSlot = @import("../netplay/recovery.zig").LinkSlot;

// Each station has independent cartridge state. --save belongs to Player 1.
pub fn link(init: std.process.Init, options: cartridge.Options, args: []const [:0]const u8, endpoint: ?Peer.Endpoint) !void {
    var count: usize = 0;
    while (count < args.len and !std.mem.startsWith(u8, args[count], "--")) count += 1;
    const paths = args[0..count];
    if (endpoint != null and (paths.len != 2 or count != args.len)) return error.InvalidPlayerCount;
    if (paths.len < 2 or paths.len > zaza.LinkCable.capacity) return error.InvalidPlayerCount;
    var outputs: [zaza.LinkCable.capacity]?[]const u8 = @splat(null);
    outputs[0] = options.save.path;
    var local = false;
    var log: ?[]const u8 = null;
    var rest = args[count..];
    while (rest.len != 0) {
        const flag = rest[0];
        if (!local and std.mem.eql(u8, flag, "--spectate")) {
            local = true;
            rest = rest[1..];
            continue;
        }
        if (rest.len < 2) return error.InvalidArguments;
        if (log == null and std.mem.eql(u8, flag, "--spectator-log")) {
            log = rest[1];
        } else if (flag.len == 7 and std.mem.startsWith(u8, flag, "--save") and flag[6] >= '2' and flag[6] <= '4') {
            const index = flag[6] - '1';
            if (index >= count or outputs[index] != null) return error.InvalidPlayer;
            outputs[index] = rest[1];
        } else return error.InvalidArguments;
        rest = rest[2..];
    }
    const spectate = local or log != null;
    const arena = init.arena.allocator();
    const settings = try options.emulatorOptions(init.io, arena);
    const players = try arena.alloc(*zaza.Emulator, paths.len);
    for (players, paths) |*slot, path| {
        slot.* = try arena.create(zaza.Emulator);
        try slot.*.init(try cartridge.loadRom(init.io, arena, path), settings);
    }
    var saves: [zaza.LinkCable.capacity]?zaza.BatteryFile = @splat(null);
    defer for (saves) |save| {
        if (save) |session| session.close(init.io);
    };
    for (players, 0..) |player, i| {
        if (i != 0 and outputs[i] == null) continue;
        var config = options.save;
        config.path = outputs[i];
        saves[i] = try config.open(init.io, arena, player.saveMemory());
    }
    var cable = try zaza.LinkCable.connectPlayers(players);
    defer cable.disconnect();
    const peer = if (endpoint) |target| connect: {
        var headers: [2]Digest = undefined;
        for (players, &headers) |player, *header| {
            var buf: [256]u8 = undefined;
            header.* = hash(try transcriptHeader(&buf, player.machine.bus.rom, settings, player));
        }
        break :connect try Peer.open(init.io, target, hash(std.mem.asBytes(&headers)));
    } else null;
    defer if (peer) |connection| connection.close();
    var slot: ?LinkSlot = null;
    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [256]u8 = undefined;
    var reader = std.Io.File.stdin().reader(init.io, &in_buffer);
    var writer = std.Io.File.stdout().writer(init.io, &out_buffer);
    var frame: u64 = 0;
    var viewer: Spectator = .{ .io = init.io, .gpa = init.gpa, .title = std.fs.path.stem(paths[0]), .peers = players[1..] };
    defer if (spectate) viewer.deinit();
    const batch: Batch = .{};
    const map: ExplorationMap = .{};
    var active: State = .{ .machine = players[0], .allocator = init.gpa };
    if (spectate) {
        if (log) |output| try viewer.openLog(output);
        viewer.capture(players[0], frame);
        viewer.update(&active, &batch, &map, "", false);
        if (local) try viewer.start();
    }
    while (try reader.interface.takeDelimiter('\n')) |line| {
        const cmd = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, cmd, "quit")) break;
        const action = parseLinkInputs(cmd, players.len, if (peer != null) 1 else players.len) catch |err| {
            try replyError(&writer.interface, err);
            continue;
        };
        if (peer != null and action != .play and action != .step and !(action == .file and !action.file.scan_card)) {
            try replyError(&writer.interface, error.UnsupportedNetplayCommand);
            continue;
        }
        switch (action) {
            .say => {
                if (!spectate) {
                    try replyError(&writer.interface, error.SpectatorDisabled);
                    continue;
                }
            },
            .checkpoint => {
                if (slot == null) slot = .{
                    .players = try arena.alloc(zaza.Emulator.Checkpoint, players.len),
                    .cable = undefined,
                    .frame = undefined,
                };
                slot.?.capture(&cable, frame);
            },
            .restore => {
                const saved = if (slot) |*s| s else {
                    try replyError(&writer.interface, error.NoCheckpoint);
                    continue;
                };
                frame = saved.restore(&cable);
            },
            .play => |play| {
                const connection = peer orelse {
                    try replyError(&writer.interface, error.NetplayOnly);
                    continue;
                };
                const script = if (play.path.len > 0) try std.Io.Dir.cwd().readFileAlloc(init.io, play.path, init.gpa, .limited(1024 * 1024)) else "";
                defer init.gpa.free(script);
                const changes = try input.parseScript(init.gpa, script);
                defer init.gpa.free(changes);
                if (changes.len > 0 and changes[changes.len - 1].frame >= play.frames) return error.InputFrameOutsideReplay;
                var game: LinkedGame = .{ .cable = &cable, .changes = changes };
                try scheduler.play(init.gpa, connection, frame, play.frames, play.delay, &game, null);
                frame += @as(u64, play.frames) + play.delay;
            },
            .step => |step| {
                var keys = step.keys;
                if (peer) |connection| keys[0..2].* = try connection.inputs(frame, step.frames, keys[0]);
                for (0..step.frames) |i| {
                    try cable.runPlayersFrame(keys[0..players.len]);
                    frame += 1;
                    if (spectate and ((i + 1) % 4 == 0 or i + 1 == step.frames)) viewer.capture(players[0], frame);
                }
                if (peer) |connection| {
                    const game: LinkedGame = .{ .cable = &cable };
                    try connection.verify(try game.digest());
                }
            },
            .file => |file| {
                const machine = players[file.index];
                if (file.scan_card) {
                    scan(init, machine, file.path, false) catch |err| {
                        try replyError(&writer.interface, err);
                        continue;
                    };
                } else {
                    var pixels: video.Frame = undefined;
                    machine.snapshotFrame(&pixels) catch |err| {
                        try replyError(&writer.interface, err);
                        continue;
                    };
                    screenshot.write(init.io, init.gpa, file.path, &pixels, .exclusive) catch |err| {
                        try replyError(&writer.interface, err);
                        continue;
                    };
                }
            },
        }
        if (spectate and action != .file) {
            active.frame = frame;
            if (action == .restore) viewer.capture(players[0], frame);
            viewer.update(&active, &batch, &map, if (action == .say) action.say else cmd, action == .say);
        }
        try writer.interface.print("ok {d}\n", .{frame});
        try writer.interface.flush();
    }
    for (&saves) |*save| {
        if (save.*) |*session| try session.flush(init.io);
    }
    if (log != null) try viewer.finishLog();
}

const scheduler = @import("../netplay/scheduler.zig");

const LinkedGame = struct {
    cable: *zaza.LinkCable,
    changes: []const input.Change = &.{},
    held: input.Buttons = 0,

    pub fn sample(self: *LinkedGame, tick: u32) input.Buttons {
        if (self.changes.len > 0 and self.changes[0].frame == tick) {
            self.held = self.changes[0].buttons;
            self.changes = self.changes[1..];
        }
        return self.held;
    }

    pub fn advance(self: *LinkedGame, keys: [2]input.Buttons) !void {
        try self.cable.runFrame(keys);
    }

    pub fn digest(self: *const LinkedGame) !Digest {
        var pixels: video.Frame = undefined;
        var screens: [2]Digest = undefined;
        for (self.cable.players[0..2], &screens) |player, *screen| screen.* = frameDigest(player, &pixels) orelse return error.NoFrame;
        return hash(std.mem.asBytes(&screens));
    }
};

const LinkAction = union(enum) {
    play: struct { frames: u32, delay: u8, path: []const u8 },
    say: []const u8,
    checkpoint,
    restore,
    step: struct { frames: u32, keys: [zaza.LinkCable.capacity]input.Buttons },
    file: struct { scan_card: bool, index: usize, path: []const u8 },
};

fn parseLink(line: []const u8, count: usize) !LinkAction {
    return parseLinkInputs(line, count, count);
}

fn parseLinkInputs(line: []const u8, count: usize, local_players: usize) !LinkAction {
    if (std.mem.eql(u8, line, "checkpoint")) return .checkpoint;
    if (std.mem.eql(u8, line, "restore")) return .restore;
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const verb = words.next() orelse return error.EmptyCommand;
    if (std.mem.eql(u8, verb, "play")) {
        const frames = try std.fmt.parseInt(u32, words.next() orelse return error.MissingFrameCount, 10);
        const delay = try std.fmt.parseInt(u8, words.next() orelse return error.MissingDelay, 10);
        if (frames == 0 or delay > scheduler.max_delay) return error.InvalidNetplayRange;
        return .{ .play = .{ .frames = frames, .delay = delay, .path = std.mem.trim(u8, words.rest(), " \t") } };
    }
    if (std.mem.eql(u8, verb, "say")) {
        const text = std.mem.trim(u8, words.rest(), " \t");
        if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidCommentary;
        return .{ .say = text };
    }
    if (std.mem.eql(u8, verb, "step")) {
        const frames = try std.fmt.parseInt(u32, words.next() orelse return error.MissingFrameCount, 10);
        if (frames == 0) return error.InvalidFrameCount;
        var keys: [zaza.LinkCable.capacity]input.Buttons = @splat(0);
        var groups = std.mem.splitScalar(u8, words.rest(), '|');
        for (keys[0..local_players]) |*key| {
            const group = groups.next() orelse return error.InvalidPlayerCount;
            var buttons = std.mem.tokenizeAny(u8, group, " \t");
            key.* = try input.parseButtons(&buttons);
        }
        if (groups.next() != null) return error.InvalidPlayerCount;
        return .{ .step = .{ .frames = frames, .keys = keys } };
    }
    const card = std.mem.eql(u8, verb, "scan");
    if (!card and !std.mem.eql(u8, verb, "screen")) return error.UnknownCommand;
    const player = try std.fmt.parseInt(usize, words.next() orelse return error.MissingPlayer, 10);
    if (player == 0 or player > count) return error.InvalidPlayer;
    const path = std.mem.trim(u8, words.rest(), " \t");
    if (path.len == 0) return error.MissingPath;
    return .{ .file = .{ .scan_card = card, .index = player - 1, .path = path } };
}

test "serial link CLI validates all player groups before stepping" {
    const step = (try parseLink("step 12 A Start | none | B", 3)).step;
    try std.testing.expectEqual(12, step.frames);
    try std.testing.expectEqual(9, step.keys[0]);
    try std.testing.expectEqual(0, step.keys[1]);
    try std.testing.expectEqual(2, step.keys[2]);
    try std.testing.expectError(error.InvalidPlayerCount, parseLink("step 1 A", 2));
    try std.testing.expectError(error.InvalidPlayerCount, parseLink("step 1 A | B | A", 2));
    try std.testing.expectError(error.InvalidPlayer, parseLink("screen 0 foo.png", 2));
    try std.testing.expectError(error.InvalidPlayer, parseLink("scan 3 card.raw", 2));
    const file = (try parseLink("scan 2 level card.raw", 2)).file;
    try std.testing.expect(file.scan_card);
    try std.testing.expectEqual(1, file.index);
    try std.testing.expectEqualStrings("level card.raw", file.path);
}
