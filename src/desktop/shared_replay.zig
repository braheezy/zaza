//! A shared replay carries inputs, one starting checkpoint and a portable manifest.
//! The viewer owns a separate emulator and has no save-file or settings writer.
const std = @import("std");
const zaza = @import("libzaza");
const Store = @import("../state/state_file.zig");
const Settings = @import("scoped_settings.zig");
const session = @import("../cli/session.zig");
const Operation = @import("../cheats/cheats.zig").Operation;
const Zip = @import("zip_writer.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const names = [_][]const u8{ "replay.json", "recording.zaza-session", "Quick.state", "diagnostic.json" };
const limits = [_]usize{ 8192, 64 * 1024 * 1024, 2 * 1024 * 1024, 64 * 1024 };

pub const Display = struct {
    profile: u8,
    scaling: u8,
    filtering: u8,
    affine_2x: u8 = 0,
    pixel_grid: u8,
    sharpness: u8,

    pub fn from(settings: Settings) Display {
        var result: Display = undefined;
        inline for (std.meta.fields(Display)) |field|
            @field(result, field.name) = settings.effective(@field(Settings.Field, field.name));
        return result;
    }
    pub fn apply(display: Display, settings: *Settings) !void {
        inline for (std.meta.fields(Display)) |field| {
            const value = @field(display, field.name);
            if (value > Settings.maximum(@field(Settings.Field, field.name))) return error.InvalidReplay;
            @field(settings.overrides, field.name) = value;
        }
    }
};

/// Native replays identify the exact image by BLAKE3. A foreign movie may
/// supply only the source ROM SHA-1. Keep the two match rules explicit.
pub const Identity = struct {
    image: ?[]const u8 = null,
    source: []const u8,
    playable_sha1: ?[]const u8 = null,
    base: ?[]const u8 = null,

    pub fn matches(self: Identity, rom: []const u8) bool {
        if (self.image) |expected| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(rom, &digest, .{});
            return std.ascii.eqlIgnoreCase(expected, &std.fmt.bytesToHex(digest, .lower));
        }
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(rom, &digest, .{});
        return std.ascii.eqlIgnoreCase(self.playable_sha1 orelse self.source, &std.fmt.bytesToHex(digest, .lower));
    }
};

pub const Manifest = struct {
    version: u8 = 1,
    game: []const u8,
    title: []const u8,
    image: []const u8, // BLAKE3 of the exact playable ROM, after all patches.
    source: []const u8, // Library SHA-1 of the ROM or primary patch.
    playable_sha1: ?[]const u8 = null,
    base: ?[]const u8 = null, // Library SHA-1 of a patch's base ROM.
    display: ?Display = null,

    fn validate(self: Manifest) !void {
        if (self.version != 1) return error.UnsupportedReplayVersion;
        if (!hex(self.image, 64) or !hex(self.source, 40)) return error.InvalidReplay;
        if (self.playable_sha1) |hash| if (!hex(hash, 40)) return error.InvalidReplay;
        if (self.base) |base| if (!hex(base, 40)) return error.InvalidReplay;
        for ([_][]const u8{ self.title, self.game }) |label| {
            if (label.len == 0 or label.len > 1024 or !std.unicode.utf8ValidateSlice(label)) return error.InvalidReplay;
            for (label) |c| if (std.ascii.isControl(c)) return error.InvalidReplay;
        }
        if (self.display) |display| {
            var checked: Settings = undefined;
            try display.apply(&checked);
        }
    }

    pub fn matches(self: Manifest, rom: []const u8) bool {
        return self.identity().matches(rom);
    }

    pub fn identity(self: Manifest) Identity {
        return .{ .image = self.image, .source = self.source, .playable_sha1 = self.playable_sha1, .base = self.base };
    }
};

fn hex(bytes: []const u8, len: usize) bool {
    if (bytes.len != len) return false;
    for (bytes) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

const Footer = struct { frames: u64, line: []const u8 };

fn footer(bytes: []const u8) !Footer {
    if (!std.mem.endsWith(u8, bytes, "\n")) return error.IncompleteTranscript;
    const trimmed = bytes[0 .. bytes.len - 1];
    const index = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return error.IncompleteTranscript;
    const line = trimmed[index + 1 ..];
    var parts = std.mem.splitScalar(u8, line, ' ');
    if (!eql(u8, parts.next().?, "end")) return error.IncompleteTranscript;
    const frames = try std.fmt.parseInt(u64, parts.next() orelse return error.InvalidReplay, 10);
    const digest = parts.next() orelse return error.InvalidReplay;
    if (parts.next() != null or (!hex(digest, 64) and !eql(u8, digest, "unavailable"))) return error.InvalidReplay;
    return .{ .frames = frames, .line = line };
}

pub fn finished(io: Io, path: []const u8) bool {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer f.close(io);
    const size = f.length(io) catch return false;
    var buf: [128]u8 = undefined;
    const len = f.readPositionalAll(io, &buf, size -| buf.len) catch return false;
    _ = footer(buf[0..len]) catch return false;
    return true;
}

pub fn write(a: Allocator, io: Io, path: []const u8, manifest: Manifest, transcript_path: []const u8, state_id: []const u8) !void {
    return writeRecording(a, io, path, manifest, transcript_path, state_id, null);
}

pub fn writeRecording(a: Allocator, io: Io, path: []const u8, manifest: Manifest, transcript_path: []const u8, state_id: []const u8, diagnostic: ?[]const u8) !void {
    if (!hex(state_id, 64)) return error.InvalidReplay;
    const dir = Io.Dir.cwd();
    const transcript = try dir.readFileAlloc(io, transcript_path, a, .limited(limits[1]));
    const state_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(transcript_path) orelse ".", state_id, "Quick.state" });
    const state = try dir.readFileAlloc(io, state_path, a, .limited(limits[2]));
    var recorded = manifest;
    if (diagnostic) |report| {
        const Info = struct { settings: ?struct { display: Display } = null };
        const info = try std.json.parseFromSliceLeaky(Info, a, report, .{ .ignore_unknown_fields = true });
        if (info.settings) |settings| recorded.display = settings.display;
    }
    return writeBytes(a, io, path, recorded, transcript, state, diagnostic);
}

pub fn writeBytes(a: Allocator, io: Io, path: []const u8, manifest: Manifest, transcript: []const u8, state: []const u8, diagnostic: ?[]const u8) !void {
    return writeBytesMode(a, io, path, manifest, transcript, state, diagnostic, true);
}

pub fn writeBytesMode(a: Allocator, io: Io, path: []const u8, manifest: Manifest, transcript: []const u8, state: []const u8, diagnostic: ?[]const u8, replace: bool) !void {
    try manifest.validate();
    _ = try footer(transcript);
    if (diagnostic) |report| if (report.len > limits[3]) return error.InvalidReplay;
    var output = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = replace });
    defer output.deinit(io);
    var archive: Zip = .{ .a = a, .io = io, .file = output.file };
    const json = try std.json.Stringify.valueAlloc(a, manifest, .{});
    if (json.len > limits[0]) return error.InvalidReplay;
    for (names[0..3], [_][]const u8{ json, transcript, state }) |name, bytes| try archive.add(name, .{ .bytes = bytes });
    if (diagnostic) |report| try archive.add(names[3], .{ .bytes = report });
    try archive.finish();
    try output.file.sync(io);
    if (replace) try output.replace(io) else try output.link(io);
}

pub const Bundle = struct {
    manifest: Manifest,
    diagnostic: ?[]const u8 = null,
    transcript: []const u8,
    state: []const u8,
    frames: u64,

    pub fn footerLine(self: Bundle) []const u8 {
        // Bundle.read has already validated the terminating newline and footer.
        return (footer(self.transcript) catch unreachable).line;
    }

    pub fn open(a: Allocator, io: Io, path: []const u8) !Bundle {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        return read(a, io, file);
    }

    pub fn read(a: Allocator, io: Io, file: Io.File) !Bundle {
        const size = try file.length(io);
        if (size > limits[0] + limits[1] + limits[2] + limits[3] + 65536) return error.InvalidReplay;
        var buf: [4096]u8 = undefined;
        var reader = file.reader(io, &buf);
        var it = try std.zip.Iterator.init(&reader);
        if ((it.cd_record_count != 3 and it.cd_record_count != names.len) or it.cd_zip_offset > size or it.cd_size > size - it.cd_zip_offset) return error.InvalidReplay;
        var contents: [names.len]?[]const u8 = @splat(null);
        while (try it.next()) |entry| {
            if (entry.filename_len > 32 or entry.file_offset >= it.cd_zip_offset or entry.compression_method != .store or entry.uncompressed_size != entry.compressed_size) return error.InvalidReplay;
            try reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
            var name_buf: [32]u8 = undefined;
            const name = name_buf[0..entry.filename_len];
            try reader.interface.readSliceAll(name);
            const slot = for (names, 0..) |expected, index| {
                if (eql(u8, expected, name)) break index;
            } else return error.InvalidReplay;
            if (contents[slot] != null or entry.uncompressed_size > limits[slot]) return error.InvalidReplay;
            try reader.seekTo(entry.file_offset);
            const header = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
            if (!eql(u8, &header.signature, &std.zip.local_file_header_sig) or header.filename_len != name.len or
                header.compression_method != .store or header.crc32 != entry.crc32 or header.compressed_size != entry.compressed_size or
                header.uncompressed_size != entry.uncompressed_size or !eql(u8, try reader.interface.take(name.len), name)) return error.InvalidReplay;
            const offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + name.len + header.extra_len;
            if (offset > it.cd_zip_offset or entry.uncompressed_size > it.cd_zip_offset - offset) return error.InvalidReplay;
            try reader.seekTo(offset);
            const bytes = try a.alloc(u8, @intCast(entry.uncompressed_size));
            try reader.interface.readSliceAll(bytes);
            if (std.hash.Crc32.hash(bytes) != entry.crc32) return error.DamagedReplay;
            contents[slot] = bytes;
        }
        const manifest = try std.json.parseFromSliceLeaky(Manifest, a, contents[0] orelse return error.InvalidReplay, .{});
        try manifest.validate();
        const transcript = contents[1] orelse return error.InvalidReplay;
        return .{
            .manifest = manifest,
            .diagnostic = contents[3],
            .transcript = transcript,
            .state = contents[2] orelse return error.InvalidReplay,
            .frames = (try footer(transcript)).frames,
        };
    }
};

pub const Player = struct {
    machine: *zaza.Emulator,
    input: union(enum) { transcript: std.mem.SplitIterator(u8, .scalar), frames: []const zaza.input.Buttons },
    frame: u64 = 0,
    patches: Operation.RomPatches = .{},
    cheats_changed: bool = false,
    ops: std.ArrayList(Operation) = .empty,
    allocator: Allocator,

    pub fn init(a: Allocator, bundle: Bundle, rom: []const u8, options: zaza.Options) !Player {
        if (!bundle.manifest.matches(rom)) return error.ReplayRomMismatch;
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bundle.transcript, "\n"), '\n');
        if (!eql(u8, lines.next().?, "zaza-session 2")) return error.InvalidReplay;
        const kind = lines.next() orelse return error.InvalidReplay;
        if (!std.mem.startsWith(u8, kind, "save-type ")) return error.InvalidReplay;
        const machine = try a.create(zaza.Emulator);
        try machine.init(rom, options);
        machine.saveMemory().kind = std.meta.stringToEnum(zaza.SaveMemory.Kind, kind[10..]) orelse return error.InvalidReplay;
        try Store.decodeWithHardware(a, Store.cartridgeIdentity(machine, machine.saveMemory().kind), machine, bundle.state, true);
        if (machine.machine.bus.rtc) |*rtc| rtc.host_driven = false;
        return .{ .allocator = a, .machine = machine, .input = .{ .transcript = lines } };
    }

    pub fn fromMovie(a: Allocator, machine: *zaza.Emulator, frames: []const zaza.input.Buttons) Player {
        return .{ .allocator = a, .machine = machine, .input = .{ .frames = frames } };
    }

    pub fn hasEndpointDigest(self: *const Player) bool {
        return self.input == .transcript;
    }

    pub fn next(self: *Player) !bool {
        if (self.input == .frames) {
            const frames = self.input.frames;
            if (self.frame >= frames.len) return false;
            try self.machine.runFrame(frames[@intCast(self.frame)]);
            self.frame += 1;
            return true;
        }
        const lines = &self.input.transcript;
        while (lines.next()) |line| {
            if (line.len > 4096 or self.ops.items.len > 65536) return error.InvalidReplay;
            if (try session.applyRecordedSensor(self.machine, line)) continue;
            if (try session.RecordedClock.apply(self.machine, line)) continue;
            if (try session.recordedCheats(self.allocator, &self.ops, line)) {
                self.cheats_changed = true;
                continue;
            }
            if (std.mem.startsWith(u8, line, "end ")) {
                var pixels: zaza.video.Frame = undefined;
                var buf: [128]u8 = undefined;
                const result = try session.transcriptFooter(&buf, self.frame, session.frameDigest(self.machine, &pixels));
                if (!eql(u8, line, result) or lines.next() != null) return error.TranscriptResultMismatch;
                return false;
            }
            if (!std.mem.startsWith(u8, line, "step 1 ")) return error.InvalidTranscriptCommand;
            var words = std.mem.tokenizeAny(u8, line[7..], " \t");
            if (self.cheats_changed) {
                try self.patches.rebuild(self.allocator, self.machine.machine.bus.rom, self.ops.items);
                self.cheats_changed = false;
            }
            const frame = try session.parseFrameInput(&words);
            try Operation.runFrame(self.ops.items, self.patches.image, self.machine, frame.buttons, frame.cheat_button);
            self.frame += 1;
            return true;
        }
        return error.IncompleteTranscript;
    }
};

test "shared replay round trips a patched cartridge and verifies the final frame in an isolated machine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const rom = "\xfe\xff\xff\xea" ** 2;
    const patch = "PATCH\x00\x00\x07\x00\x01\xffEOF";
    const image = try @import("../desktop/last_session.zig").applyPatch(a, rom, patch);
    try tmp.dir.writeFile(io, .{ .sub_path = "Base.gba", .data = rom });
    try tmp.dir.writeFile(io, .{ .sub_path = "Translation.ips", .data = patch });
    const source_machine = try a.create(zaza.Emulator);
    try source_machine.init(image, .{ .peripherals = .initFill(true) });
    source_machine.saveMemory().kind = .sram;
    source_machine.saveMemory().storage[0] = 41;
    const Recording = @import("desktop_recording.zig");
    const folder = try std.fs.path.join(a, &.{ root, "recording" });
    var recording = try Recording.start(a, io, folder, source_machine);
    defer recording.close(io);
    recording.diagnostic = .{
        .directory = folder,
        .first_log = 0,
        .context = .{ .revision = "test", .display = .{ .profile = 1, .filtering = 2, .scaling = 0, .sharpness = 0, .pixel_grid = 1 }, .audio = .{}, .speed = .normal, .paused = false },
    };
    const transcript = try std.fs.path.join(a, &.{ folder, names[1] });
    try std.testing.expect(!finished(io, transcript));
    const ops = [_]Operation{try Operation.init(.halfword, 0x02000000, 42)};
    try Operation.runFrame(&ops, null, source_machine, 1, false);
    try recording.frame(io, 1, false, &ops, null);
    try recording.finish(io, source_machine);
    try std.testing.expect(finished(io, transcript));
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(image, &hash, .{});
    var source_hex: [40]u8 = undefined;
    var base_hex: [40]u8 = undefined;
    const fingerprint = @import("../library/library.zig").fingerprint;
    const m: Manifest = .{ .title = "First battle", .game = "Game", .image = &std.fmt.bytesToHex(hash, .lower), .source = fingerprint(patch, &source_hex), .base = fingerprint(rom, &base_hex), .display = .{ .filtering = 2, .profile = 1, .scaling = 0, .pixel_grid = 1, .sharpness = 0 } };
    const report = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ folder, "diagnostic.json" }), a, .limited(65536));
    const metadata = try std.json.parseFromSliceLeaky(struct { frames: u64, capture: []const u8 }, a, report, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(1, metadata.frames);
    try std.testing.expectEqualStrings("manual", metadata.capture);
    const report_zip = try std.fs.path.join(a, &.{ root, "report.zip" });
    try writeRecording(a, io, report_zip, m, transcript, &std.fmt.bytesToHex(recording.state_identity, .lower), report);
    try std.testing.expectEqual(1, (try Bundle.open(a, io, report_zip)).frames);
    const path = try std.fs.path.join(a, &.{ root, "First battle.zip" });
    try write(a, io, path, m, transcript, &std.fmt.bytesToHex(recording.state_identity, .lower));
    const bundle = try Bundle.open(a, io, path);
    try std.testing.expectEqualStrings(m.title, bundle.manifest.title);
    try std.testing.expectEqual(m.display, bundle.manifest.display);
    // Run the same headless workflow an agent uses when only given a report ZIP.
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("ZAZA_LIBRARY", root);
    const init: std.process.Init = .{ .minimal = undefined, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &env, .preopens = undefined };
    const cli = @import("../cli/replay_bundle.zig");
    var output: Io.Writer.Allocating = .init(a);
    const png = try a.dupeZ(u8, try std.fs.path.join(a, &.{ root, "final.png" }));
    const zip_arg = try a.dupeZ(u8, report_zip);
    try cli.execute(init, .{}, &.{ zip_arg, "--runs", "2", "--image", png }, &output.writer);
    const Result = struct {
        verified: bool,
        frames: u64,
        run_ns: []const u64,
        library_patch: SourceInfo,
        rom: SourceInfo,
        const SourceInfo = struct { path: []const u8 };
    };
    const result = try std.json.parseFromSliceLeaky(Result, a, output.written(), .{ .ignore_unknown_fields = true });
    try std.testing.expect(result.verified and result.frames == 1 and result.run_ns.len == 2);
    try std.testing.expectEqualStrings("Base.gba", std.fs.path.basename(result.rom.path));
    try std.testing.expectEqualStrings("Translation.ips", std.fs.path.basename(result.library_patch.path));
    try tmp.dir.access(io, "final.png", .{});
    try cli.execute(init, .{}, &.{ zip_arg, "--rom", try a.dupeZ(u8, result.rom.path), "--patch", try a.dupeZ(u8, result.library_patch.path) }, &output.writer);
    const find = @import("../library/replay_match.zig").find;
    const cache = try std.fs.path.join(a, &.{ root, "cache" });
    const matched = (try find(a, io, bundle.manifest.identity(), root, cache)).?;
    try std.testing.expectEqualSlices(u8, matched, (try find(a, io, bundle.manifest.identity(), root, cache)).?);
    try tmp.dir.rename("Base.gba", tmp.dir, "Moved.gba", io);
    try std.testing.expectEqualSlices(u8, matched, (try find(a, io, bundle.manifest.identity(), root, cache)).?);
    try std.testing.expectError(error.ReplayRomMismatch, Player.init(a, bundle, rom, .{}));
    var player = try Player.init(a, bundle, matched, .{});
    const bus = &player.machine.machine.bus;
    try std.testing.expect(bus.gyro != null and bus.tilt != null and bus.rumble != null and bus.solar != null);
    try std.testing.expect(try player.next());
    try std.testing.expect(!try player.next());
    try std.testing.expectEqual(@as(u64, 1), player.frame);
    player.machine.saveMemory().storage[0] = 99;
    try std.testing.expectEqual(@as(u8, 41), source_machine.saveMemory().storage[0]);
    var altered = bundle;
    altered.transcript = try std.mem.replaceOwned(u8, a, bundle.transcript, "end 1 ", "end 2 ");
    var divergent = try Player.init(a, altered, matched, .{});
    try std.testing.expect(try divergent.next());
    try std.testing.expectError(error.TranscriptResultMismatch, divergent.next());
    const file = try tmp.dir.openFile(io, "First battle.zip", .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "?", @sizeOf(std.zip.LocalFileHeader) + names[0].len);
    try std.testing.expectError(error.DamagedReplay, Bundle.open(a, io, path));
}
