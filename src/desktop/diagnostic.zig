//! Capture-time details and a portable replay assembled from the live rewind ring.
const std = @import("std");
const gba = @import("libzaza");
const History = @import("../state/rewind.zig");
const Store = @import("../state/state_file.zig");
const Replay = @import("shared_replay.zig");
const session = @import("../cli/session.zig");
const logs = @import("../cli/logging.zig");
const builtin = @import("builtin");

pub const instructions = "Run zaza-cli replay-bundle report.zip with the path to this ZIP. Use --library <folder> or --rom <file> to choose the game, --image final.png for a screenshot, and --runs 5 for timings. For a custom BIOS, put --bios bios.bin before replay-bundle.";

pub const Fault = struct {
    reason: []const u8,
    pc: u32,
    cycles: u64,
    input: History.Sample,
};

pub const Context = struct {
    fault: ?Fault = null,
    revision: []const u8,
    display: Replay.Display,
    audio: @import("audio_settings.zig"),
    speed: @import("desktop_config.zig").Speed,
    paused: bool,

    pub fn report(self: Context, a: std.mem.Allocator, machine: *gba.Emulator, frames: u64, since: u64, mode: enum { recent, manual }) ![]const u8 {
        var bios: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(machine.machine.bus.bios.?, &bios, .{});
        const bios_hex = std.fmt.bytesToHex(bios, .lower);
        return std.json.Stringify.valueAlloc(a, .{
            .version = 1,
            .capture = mode,
            .frames = frames,
            .settings_at = @as([]const u8, if (mode == .manual) "recording start" else "capture"),
            .settings = self,
            .zig = builtin.zig_version_string,
            .optimization = @tagName(builtin.mode),
            .os = @tagName(builtin.os.tag),
            .architecture = @tagName(builtin.cpu.arch),
            .bios_blake3 = @as([]const u8, &bios_hex),
            .save_type = machine.saveMemory().kind,
            .final_pc = machine.instructionAddress(),
            .final_cycles = machine.machine.elapsed_cycles,
            .recent_guest_log = try logs.guestExcerpt(a, since),
            .replay = instructions,
        }, .{ .whitespace = .indent_2 });
    }
};

/// The failed frame already has a sampled input but no committed output.
pub fn rebuildBeforeFault(history: *History, active: []const @import("../cheats/cheats.zig").Operation, image: ?[]const u8, out: *gba.Emulator) !void {
    out.machine = history.latestCheckpoint().state.state;
    const end = history.elapsed - 1;
    var tail = end - end % History.interval_frames;
    while (tail < end) : (tail += 1) {
        const sample = history.sample(tail);
        out.machine.bus.serial.selectGate(sample.battle_chip);
        if (sample.gyro) |rate| out.machine.bus.gyro.?.rate = rate;
        if (sample.tilt) |axes| out.machine.bus.tilt.?.input = axes;
        if (sample.sunlight) |level| out.machine.bus.solar.?.level = level;
        if (sample.clock) |clock| try clock.restore(out);
        try @import("../cheats/cheats.zig").Operation.runFrame(active, image, out, sample.buttons, sample.cheat_button);
    }
}

pub const Snapshot = struct {
    transcript: []const u8,
    state: []const u8,
    report: []const u8,

    pub fn capture(a: std.mem.Allocator, history: *History, machine: *gba.Emulator, active: []const @import("../cheats/cheats.zig").Operation, context: Context) !Snapshot {
        const range = try history.recent();
        const start = try a.create(gba.Emulator);
        start.machine = range.checkpoint.state.state;
        const kind = start.saveMemory().kind;
        var encoded: std.Io.Writer.Allocating = .init(a);
        try Store.encode(&encoded, Store.cartridgeIdentity(start, kind), start);
        var text: std.Io.Writer.Allocating = .init(a);
        const w = &text.writer;
        try w.print("zaza-session 2\nsave-type {s}\n", .{@tagName(kind)});
        for (active) |op| try w.print("cheat-op {f}\n", .{std.json.fmt(op, .{})});
        // The ring includes the input that caused the failure. Keep it in the
        // report, and make the transcript verify through the last complete frame.
        const end = range.end - @intFromBool(context.fault != null);
        var previous_chip = start.machine.bus.serial.selection();
        var previous_gyro: ?i8 = if (start.machine.bus.gyro) |g| g.rate else null;
        var previous_tilt: gba.Tilt.Axes = if (start.machine.bus.tilt) |t| t.input else .{};
        var previous_light: ?u8 = if (start.machine.bus.solar) |s| s.level else null;
        var frame = range.first;
        while (frame < end) : (frame += 1) {
            const input = history.sample(frame);
            if (!std.meta.eql(input.battle_chip, previous_chip)) {
                try @import("desktop_recording.zig").writeChip(w, input.battle_chip);
                previous_chip = input.battle_chip;
            }
            if (input.gyro != previous_gyro) {
                if (input.gyro) |rate| try w.print("gyro {d}\n", .{rate});
                previous_gyro = input.gyro;
            }
            if (input.tilt) |axes| {
                if (axes != previous_tilt) try w.print("tilt {d} {d}\n", .{ axes.x, axes.y });
                previous_tilt = axes;
            }
            if (input.sunlight != previous_light) {
                if (input.sunlight) |level| try w.print("sunlight {d}\n", .{level});
                previous_light = input.sunlight;
            }
            if (input.clock) |clock| try w.print("rtc-wall {d} {d}\n", .{ clock.seconds, clock.phase });
            try @import("desktop_recording.zig").writeStep(w, input.buttons, input.cheat_button);
        }
        const frames = end - range.first;
        const final = if (context.fault != null) rebuilt: {
            var patches: @import("../cheats/cheats.zig").Operation.RomPatches = .{};
            try patches.rebuild(a, start.machine.bus.rom, active);
            try rebuildBeforeFault(history, active, patches.image, start);
            break :rebuilt start;
        } else machine;
        var pixels: gba.video.Frame = undefined;
        var buf: [128]u8 = undefined;
        try w.print("{s}\n", .{try session.transcriptFooter(&buf, frames, session.frameDigest(final, &pixels))});
        return .{
            .transcript = text.written(),
            .state = encoded.written(),
            .report = try context.report(a, final, frames, history.sample(range.first).log_position, .recent),
        };
    }
};

test "diagnostic capture verifies directly from ZIP and extracted files with RTC and cheats" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const machine = try a.create(gba.Emulator);
    const rom = "\xfe\xff\xff\xea" ** 2;
    try machine.init(rom, .{ .rtc_enabled = true });
    var history = try History.init(a, 0);
    const context: Context = .{ .revision = "test", .display = .{ .profile = 0, .filtering = 0, .scaling = 0, .sharpness = 0, .pixel_grid = 0 }, .audio = .{}, .paused = false, .speed = .normal };
    try std.testing.expectError(error.NoGameplayYet, Snapshot.capture(a, &history, machine, &.{}, context));
    const Op = @import("../cheats/cheats.zig").Operation;
    const ops = [_]Op{.{ .kind = .device_write, .address = 0x02000000, .value = 42 }};
    const rtc = &machine.machine.bus.rtc.?;
    rtc.host_driven = true;
    for (0..3) |i| {
        _ = rtc.setSeconds(gba.Rtc.epoch + @as(i64, @intCast(i * 5)));
        rtc.phase = @intCast(i * 12);
        const sample: History.Sample = .{ .buttons = @intCast(i), .cheat_button = i == 1, .clock = .{ .seconds = rtc.seconds, .phase = rtc.phase } };
        history.beforeFrame(machine, sample);
        try Op.runFrame(&ops, null, machine, sample.buttons, sample.cheat_button);
    }
    const capture = try Snapshot.capture(a, &history, machine, &ops, context);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &digest, .{});
    const zip = try std.fs.path.join(a, &.{ root, "bug.zip" });
    try Replay.writeBytes(a, io, zip, .{ .game = "Game", .title = "Report", .image = &std.fmt.bytesToHex(digest, .lower), .source = "0" ** 40 }, capture.transcript, capture.state, capture.report);
    const bundle = try Replay.Bundle.open(a, io, zip);
    var player = try Replay.Player.init(a, bundle, rom, .{});
    while (try player.next()) {}
    try std.testing.expectEqual(42, player.machine.machine.bus.ewram[0]);
    try std.testing.expectEqual(rtc.*, player.machine.machine.bus.rtc.?);
    try std.testing.expectEqual(machine.instructionAddress(), player.machine.instructionAddress());
    try tmp.dir.writeFile(io, .{ .sub_path = "game.gba", .data = rom });
    const init: std.process.Init = .{ .minimal = undefined, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = undefined, .preopens = undefined };
    const game_path = try std.fs.path.join(a, &.{ root, "game.gba" });
    const image = try std.fs.path.join(a, &.{ root, "final.png" });
    try std.testing.expectEqual(3, try session.verifyTranscript(init, .{}, game_path, .{ .transcript = zip, .image = image }));
    const png = try tmp.dir.readFileAlloc(io, "final.png", a, .limited(1024 * 1024));
    try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    try tmp.dir.writeFile(io, .{ .sub_path = "Quick.state", .data = bundle.state });
    try tmp.dir.writeFile(io, .{ .sub_path = "recording.zaza-session", .data = bundle.transcript });
    try std.testing.expectEqual(3, try session.verifyTranscript(init, .{}, game_path, .{ .transcript = try std.fs.path.join(a, &.{ root, "recording.zaza-session" }), .image = null }));
    try tmp.dir.writeFile(io, .{ .sub_path = "game.gba", .data = rom ** 2 });
    try std.testing.expectError(error.ReplayRomMismatch, session.verifyTranscript(init, .{}, game_path, .{ .transcript = zip, .image = null }));
}

test "diagnostic capture after a failed frame replays only completed inputs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const zip = try std.fs.path.join(a, &.{ path, "fault.zip" });
    const rom = "\xfe\xff\xff\xea" ** 2;
    const machine = try a.create(gba.Emulator);
    try machine.init(rom, .{});
    var history = try History.init(a, 0);
    for (0..History.interval_frames + 2) |_| {
        history.beforeFrame(machine, .{ .buttons = 0 });
        try machine.runFrame(0);
    }
    const good_pc = machine.instructionAddress();
    const good_cycles = machine.machine.elapsed_cycles;
    const input: History.Sample = .{ .buttons = 1 };
    history.beforeFrame(machine, input);
    machine.machine.cpu.instruction_address = 0xdeadbeef;
    machine.machine.elapsed_cycles += 12;
    const context: Context = .{
        .fault = .{ .reason = "TestFrameFailure", .pc = machine.instructionAddress(), .cycles = machine.machine.elapsed_cycles, .input = input },
        .revision = "test",
        .display = .{ .profile = 0, .filtering = 0, .scaling = 0, .sharpness = 0, .pixel_grid = 0 },
        .audio = .{},
        .paused = false,
        .speed = .normal,
    };
    const captured = try Snapshot.capture(a, &history, machine, &.{}, context);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &digest, .{});
    try Replay.writeBytes(a, io, zip, .{ .game = "Recovery", .title = "Fault", .image = &std.fmt.bytesToHex(digest, .lower), .source = "0" ** 40 }, captured.transcript, captured.state, captured.report);
    const bundle = try Replay.Bundle.open(a, io, zip);
    var player = try Replay.Player.init(a, bundle, rom, .{});
    while (try player.next()) {}
    try std.testing.expectEqual(good_pc, player.machine.instructionAddress());
    try std.testing.expectEqual(good_cycles, player.machine.machine.elapsed_cycles);
    try std.testing.expectEqual(history.elapsed - 1, player.frame);
    try std.testing.expect(std.mem.indexOf(u8, captured.report, "TestFrameFailure") != null);
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), machine.instructionAddress());
}
