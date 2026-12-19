//! Linux destinations for the portable desktop capture formats.
const std = @import("std");
const Session = @import("game_session.zig");
const Replay = @import("shared_replay.zig");
const Recording = @import("desktop_recording.zig");
const Diagnostic = @import("diagnostic.zig");
const Fps = @import("fps.zig");
const Capture = @This();
const Movie = @import("desktop_movie.zig");

root: []const u8,
session: *Session,
manifest: Replay.Manifest,
recording: ?Recording = null,
indicator: Fps.Capture.Indicator = .{},
movie: ?*Movie = null,
video_indicator: Fps.Capture.Indicator = .{},

pub fn init(a: std.mem.Allocator, root: []const u8, game: @import("../library/linux_library.zig").Game, session: *Session, settings: @import("scoped_settings.zig")) !Capture {
    const hash = @import("../library/library.zig").fingerprint(game.rom, try a.create([40]u8));
    return .{ .root = root, .session = session, .manifest = .{
        .game = std.fs.path.basename(game.path),
        .title = "Gameplay",
        .image = try std.fmt.allocPrint(a, "{x}", .{&session.rom_hash}),
        .source = if (game.hash.len == 40) game.hash else hash,
        .playable_sha1 = hash,
        .display = Replay.Display.from(settings),
    } };
}

fn destination(self: *Capture, a: std.mem.Allocator, io: std.Io, kind: []const u8, extension: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(a, &.{ self.root, kind });
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return std.fmt.allocPrint(a, "{s}/{d}{s}", .{ dir, std.Io.Clock.real.now(io).nanoseconds, extension });
}

pub fn toggleMovie(self: *Capture, io: std.Io) !void {
    if (self.movie != null) return self.finishMovie();
    const a = self.session.gpa;
    const path = try self.destination(a, io, "movies", ".mov");
    defer a.free(path);
    self.movie = try Movie.start(io, a, path, .{ .root = self.root, .image = self.session.rom_hash });
    self.video_indicator.set(.active);
}

pub fn finishMovie(self: *Capture) !void {
    const movie = self.movie orelse return;
    self.movie = null;
    errdefer self.video_indicator.set(.failed);
    try movie.stop();
    self.video_indicator.set(.saved);
}

const Image = @import("../media/processed_screenshot.zig");
pub fn screenshot(self: *Capture, io: std.Io, machine: *@import("libzaza").Emulator, processed: ?Image.Options, affine: ?*const @import("libzaza").video.AffineFrame) !void {
    const a = self.session.gpa;
    const path = try self.destination(a, io, "screenshots", ".png");
    defer a.free(path);
    var frame: @import("libzaza").video.Frame = undefined;
    try machine.snapshotFrame(&frame);
    if (processed) |options| {
        try Image.write(a, io, path, &frame, affine, options);
    } else try @import("../media/screenshot.zig").write(io, a, path, &frame, .exclusive);
    const files: @import("../library/game_files.zig").Location = .{ .root = self.root, .image = self.session.rom_hash };
    files.rememberCapture(io, .screenshot, path);
    std.log.info("Saved screenshot to {s}", .{path});
}

pub fn report(self: *Capture, io: std.Io, context: Diagnostic.Context) !void {
    var pool = std.heap.ArenaAllocator.init(self.session.gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const s = self.session;
    const snapshot = try Diagnostic.Snapshot.capture(a, &s.history, s.machine, s.cheats.active, context);
    const path = try self.destination(a, io, "reports", ".zip");
    try Replay.writeBytes(a, io, path, self.manifest, snapshot.transcript, snapshot.state, snapshot.report);
    std.log.info("Saved report to {s}", .{path});
}

pub fn start(self: *Capture, io: std.Io, context: Diagnostic.Context) !void {
    const s = self.session;
    const dir = try self.destination(s.gpa, io, "recordings", "");
    errdefer s.gpa.free(dir);
    if (s.clock_path != null) s.syncWallClock(io);
    self.recording = try Recording.start(s.gpa, io, dir, s.machine);
    self.recording.?.diagnostic = .{ .context = context, .directory = dir, .first_log = @import("../cli/logging.zig").guestPosition() };
    if (s.machine.machine.bus.rtc) |*rtc| {
        if (rtc.host_driven) s.clearHistory();
        rtc.host_driven = false;
    }
    self.indicator.set(.active);
}

pub fn close(self: *Capture, io: std.Io) void {
    if (self.recording) |*rec| {
        rec.close(io);
        self.session.gpa.free(rec.diagnostic.?.directory);
        self.recording = null;
    }
}

pub fn stop(self: *Capture, io: std.Io) !void {
    const rec = if (self.recording) |*r| r else return;
    defer self.close(io);
    errdefer self.indicator.set(.failed);
    if (rec.diagnostic.?.context.fault != null) {
        const before = try self.session.gpa.create(@import("libzaza").Emulator);
        defer self.session.gpa.destroy(before);
        try Diagnostic.rebuildBeforeFault(&self.session.history, self.session.cheats.active, self.session.cheats.patches.image, before);
        try rec.finish(io, before);
    } else try rec.finish(io, self.session.machine);
    var pool = std.heap.ArenaAllocator.init(self.session.gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const dir = rec.diagnostic.?.directory;
    const path = try std.fmt.allocPrint(a, "{s}.zip", .{dir});
    const transcript = try std.fs.path.join(a, &.{ dir, "recording.zaza-session" });
    const report_path = try std.fs.path.join(a, &.{ dir, "diagnostic.json" });
    const data = try std.Io.Dir.cwd().readFileAlloc(io, report_path, a, .limited(65536));
    try Replay.writeRecording(a, io, path, self.manifest, transcript, &std.fmt.bytesToHex(rec.state_identity, .lower), data);
    self.indicator.set(.saved);
    std.log.info("Saved replay to {s}", .{path});
}
