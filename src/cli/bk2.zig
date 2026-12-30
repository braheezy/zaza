//! Convert a frame-aligned BizHawk GBA movie into a native replay candidate.
const std = @import("std");
const gba = @import("libzaza");
const Zip = @import("../library/zip_archive.zig");
const cartridge = @import("../cartridge/cartridge.zig");
const Recording = @import("../desktop/desktop_recording.zig");
const Replay = @import("../desktop/shared_replay.zig");
const Session = @import("session.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const max_frames = 1_000_000;
const max_log = 64 * 1024 * 1024;
const max_metadata = 32 * 1024;

const Archive = struct {
    header: ?[]const u8 = null,
    input: ?[]const u8 = null,
    sync: ?[]const u8 = null,

    fn read(a: Allocator, io: std.Io, path: []const u8) !Archive {
        const zip = try Zip.open(io, path);
        defer zip.close();
        var result: Archive = .{};
        while (try zip.next()) |member| {
            const destination = if (eql(u8, member.name, "Header.txt")) &result.header else if (eql(u8, member.name, "Input Log.txt")) &result.input else if (eql(u8, member.name, "SyncSettings.json")) &result.sync else other: {
                // Mid-game states need a source-core state decoder, not a fresh GBA.
                if (std.ascii.startsWithIgnoreCase(member.name, "Core") or std.ascii.startsWithIgnoreCase(member.name, "SaveRAM")) return error.UnsupportedBk2StartingState;
                break :other null;
            };
            if (destination) |slot| {
                if (slot.* != null) return error.DuplicateBk2Member;
                const limit: usize = if (slot == &result.input) max_log else max_metadata;
                if (member.size > limit) return error.Bk2MemberTooLarge;
                const bytes = try a.alloc(u8, member.size);
                try zip.readInto(bytes, null);
                slot.* = bytes;
            }
        }
        if (result.header == null or result.input == null) return error.MissingBk2Member;
        return result;
    }
};

fn trimBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
}

const Header = struct {
    game: []const u8 = "",
    platform: []const u8 = "",
    core: []const u8 = "",
    author: []const u8 = "",
    version: []const u8 = "",
    movie_version: []const u8 = "",
    sha1: []const u8 = "",
    bios_sha1: []const u8 = "",

    fn parse(bytes: []const u8) !Header {
        var result: Header = .{};
        var lines = std.mem.splitScalar(u8, trimBom(bytes), '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
            const value = std.mem.trim(u8, line[end..], " \t");
            const Key = enum { Platform, GameName, Core, Author, emuVersion, MovieVersion, SHA1, GBA_Firmware_Bios, FirmwareSHA1, StartsFromSavestate, StartsFromSaveRam, SavestateBinaryBase64Blob };
            switch (std.meta.stringToEnum(Key, line[0..end]) orelse continue) {
                .Platform => result.platform = value,
                .GameName => result.game = value,
                .Core => result.core = value,
                .Author => result.author = value,
                .emuVersion => result.version = value,
                .MovieVersion => result.movie_version = value,
                .SHA1 => result.sha1 = value,
                .GBA_Firmware_Bios, .FirmwareSHA1 => result.bios_sha1 = value,
                .StartsFromSavestate, .StartsFromSaveRam => {
                    if (!std.ascii.eqlIgnoreCase(value, "false") and !eql(u8, value, "0")) return error.UnsupportedBk2StartingState;
                },
                .SavestateBinaryBase64Blob => return error.UnsupportedBk2StartingState,
            }
        }
        if (!std.ascii.eqlIgnoreCase(result.platform, "GBA")) return error.UnsupportedBk2Platform;
        if (!validSha1(result.sha1)) return error.MissingBk2RomHash;

        return result;
    }
};

fn validSha1(hash: []const u8) bool {
    if (hash.len != 40) return false;
    for (hash) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn sha1(bytes: []const u8) [40]u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const Control = enum {
    a,
    b,
    select,
    start,
    right,
    left,
    up,
    down,
    r,
    l,
    power,
    tilt_x,
    tilt_y,
    tilt_z,
    sunlight,

    fn parse(raw: []const u8) !Control {
        const name = if (std.mem.startsWith(u8, raw, "P1 ")) raw[3..] else raw;
        if (eql(u8, name, "Tilt X")) return .tilt_x;
        if (eql(u8, name, "Tilt Y")) return .tilt_y;
        if (eql(u8, name, "Tilt Z")) return .tilt_z;
        if (eql(u8, name, "Light Sensor")) return .sunlight;
        if (eql(u8, name, "Input Length")) return error.UnsupportedBk2Subframe;
        if (eql(u8, name, "Power")) return .power;
        inline for (std.meta.tags(gba.input.Button)) |button| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(button))) return @enumFromInt(@intFromEnum(button));
        }
        return error.UnsupportedBk2Control;
    }

    fn analog(self: Control) bool {
        return switch (self) {
            .tilt_x, .tilt_y, .tilt_z, .sunlight => true,
            else => false,
        };
    }
};

const Layout = struct {
    groups: []const []const Control,
    has_analog: bool,

    fn parse(a: Allocator, key: []const u8) !Layout {
        if (!std.mem.startsWith(u8, key, "LogKey:#")) return error.InvalidBk2LogKey;
        var groups: std.ArrayList([]const Control) = .empty;
        var seen: std.EnumSet(Control) = .initEmpty();
        var has_analog = false;
        var segments = std.mem.splitScalar(u8, key[8..], '#');
        while (segments.next()) |segment| {
            if (segment.len == 0 or segment[segment.len - 1] != '|') return error.InvalidBk2LogKey;
            var controls: std.ArrayList(Control) = .empty;
            var names = std.mem.splitScalar(u8, segment[0 .. segment.len - 1], '|');
            while (names.next()) |name| {
                const control = try Control.parse(name);
                if (seen.contains(control)) return error.InvalidBk2LogKey;
                seen.insert(control);
                has_analog = has_analog or control.analog();
                try controls.append(a, control);
            }
            try groups.append(a, controls.items);
        }
        inline for (std.meta.tags(gba.input.Button)) |button| {
            if (!seen.contains(@enumFromInt(@intFromEnum(button)))) return error.InvalidBk2LogKey;
        }
        return .{ .groups = groups.items, .has_analog = has_analog };
    }

    fn buttons(self: Layout, line: []const u8) !gba.input.Buttons {
        if (line.len < 2 or line[0] != '|' or line[line.len - 1] != '|') return error.InvalidBk2Input;
        var segments = std.mem.splitScalar(u8, line[1 .. line.len - 1], '|');
        var result: gba.input.Buttons = 0;
        for (self.groups) |group| {
            var data = segments.next() orelse return error.InvalidBk2Input;
            for (group) |control| {
                if (control.analog()) {
                    const end = std.mem.indexOfScalar(u8, data, ',') orelse return error.InvalidBk2Input;
                    const value = std.fmt.parseInt(i32, std.mem.trim(u8, data[0..end], " "), 10) catch return error.InvalidBk2Input;
                    if (control == .sunlight) {
                        if (value < 0 or value > 255) return error.InvalidBk2Input;
                    } else if (value < -32768 or value > 32767) return error.InvalidBk2Input;
                    data = data[end + 1 ..];
                    continue;
                }
                if (data.len == 0 or !std.ascii.isPrint(data[0]) or std.ascii.isWhitespace(data[0]) or data[0] == ',') return error.InvalidBk2Input;
                const pressed = data[0] != '.';
                data = data[1..];
                if (control == .power) {
                    if (pressed) return error.UnsupportedBk2PowerReset;
                } else if (pressed) {
                    const button: gba.input.Button = @enumFromInt(@intFromEnum(control));
                    result |= button.mask();
                }
            }
            if (data.len != 0) return error.InvalidBk2Input;
        }
        if (segments.next() != null) return error.InvalidBk2Input;
        return result;
    }
};

const Inputs = struct {
    frames: []const gba.input.Buttons,
    has_analog: bool,

    fn parse(a: Allocator, bytes: []const u8) !Inputs {
        var lines = std.mem.splitScalar(u8, trimBom(bytes), '\n');
        if (!eql(u8, std.mem.trimEnd(u8, lines.next() orelse return error.InvalidBk2Input, "\r"), "[Input]")) return error.InvalidBk2Input;
        const key = std.mem.trimEnd(u8, lines.next() orelse return error.InvalidBk2Input, "\r");
        const layout = try Layout.parse(a, key);
        var frames: std.ArrayList(gba.input.Buttons) = .empty;
        var ended = false;
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (ended) {
                if (line.len != 0) return error.InvalidBk2Input;
                continue;
            }
            if (eql(u8, line, "[/Input]")) {
                ended = true;
                continue;
            }
            if (frames.items.len >= max_frames) return error.MovieTooLong;
            try frames.append(a, try layout.buttons(line));
        }
        if (!ended or frames.items.len == 0) return error.InvalidBk2Input;
        return .{ .frames = frames.items, .has_analog = layout.has_analog };
    }
};

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn boolSetting(value: std.json.Value, name: []const u8, default: bool) !bool {
    const item = field(value, name);
    return switch (item) {
        .null => default,
        .bool => item.bool,
        else => error.InvalidBk2SyncSettings,
    };
}

fn hardwareSetting(value: std.json.Value, name: []const u8) !?bool {
    const item = field(value, name);
    return switch (item) {
        .null => null,
        .integer => switch (item.integer) {
            0 => null,
            1 => true,
            2 => false,
            else => error.InvalidBk2SyncSettings,
        },
        .string => if (std.ascii.eqlIgnoreCase(item.string, "Autodetect")) null else if (std.ascii.eqlIgnoreCase(item.string, "True")) true else if (std.ascii.eqlIgnoreCase(item.string, "False")) false else error.InvalidBk2SyncSettings,
        else => error.InvalidBk2SyncSettings,
    };
}

fn saveKind(value: std.json.Value) !?gba.SaveMemory.Kind {
    const item = field(value, "OverrideSaveType");
    const number = switch (item) {
        .null => return null,
        .integer => item.integer,
        .string => for ([_][]const u8{ "Autodetect", "ForceNone", "Sram", "Flash512", "Flash1m", "Eeprom", "Eeprom512", "Sram512" }, 0..) |name, i| {
            if (std.ascii.eqlIgnoreCase(item.string, name)) break @as(i64, @intCast(i)) - 1;
        } else return error.InvalidBk2SyncSettings,
        else => return error.InvalidBk2SyncSettings,
    };
    return switch (number) {
        -1 => null,
        0 => .none,
        1 => .sram,
        2 => .flash64,
        3 => .flash128,
        4 => .eeprom,
        5 => .eeprom512,
        else => error.UnsupportedBk2SaveType,
    };
}

fn rtcSeconds(value: std.json.Value) !i64 {
    if (value == .null) return 1262304000; // BizHawk's default 2010-01-01.
    if (value != .string) return error.InvalidBk2SyncSettings;
    const date = value.string;
    if (date.len != 19 or date[4] != '-' or date[7] != '-' or date[10] != 'T' or date[13] != ':' or date[16] != ':') return error.UnsupportedBk2RtcTime;
    const year = try std.fmt.parseInt(u16, date[0..4], 10);
    const month = try std.fmt.parseInt(u8, date[5..7], 10);
    const day = try std.fmt.parseInt(u8, date[8..10], 10);
    const hour = try std.fmt.parseInt(u8, date[11..13], 10);
    const minute = try std.fmt.parseInt(u8, date[14..16], 10);
    const second = try std.fmt.parseInt(u8, date[17..19], 10);
    const epoch = std.time.epoch;
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > epoch.getDaysInMonth(year, @enumFromInt(month)) or hour > 23 or minute > 59 or second > 59) return error.InvalidBk2SyncSettings;
    var days: i64 = day - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (1..month) |m| days += epoch.getDaysInMonth(year, @enumFromInt(m));
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

pub const Movie = struct {
    title: []const u8,
    header: Header,
    inputs: Inputs,
    raw_sync: std.json.Value,

    pub fn open(a: Allocator, io: std.Io, path: []const u8) !Movie {
        const archive = try Archive.read(a, io, path);
        const header = try Header.parse(archive.header.?);
        const inputs = try Inputs.parse(a, archive.input.?);
        const raw_sync = if (archive.sync) |bytes| try std.json.parseFromSliceLeaky(std.json.Value, a, trimBom(bytes), .{ .allocate = .alloc_always }) else .null;
        const title = std.fs.path.stem(path);
        for ([_][]const u8{ title, header.game, header.core }) |label| {
            if (label.len > 1024 or !std.unicode.utf8ValidateSlice(label)) return error.InvalidBk2Header;
            for (label) |ch| if (std.ascii.isControl(ch)) return error.InvalidBk2Header;
        }
        return .{ .title = title, .header = header, .inputs = inputs, .raw_sync = raw_sync };
    }

    pub fn identity(self: Movie) Replay.Identity {
        return .{ .source = self.header.sha1, .playable_sha1 = self.header.sha1 };
    }

    pub fn firmwareMatches(self: Movie, bios: *const gba.Bios) ?bool {
        if (!validSha1(self.header.bios_sha1)) return null;
        return std.ascii.eqlIgnoreCase(&sha1(bios), self.header.bios_sha1);
    }

    const Started = struct { machine: *gba.Emulator, options: gba.Options };

    /// Both the CLI converter and desktop player start a fresh, isolated machine.
    pub fn start(self: Movie, a: Allocator, io: std.Io, rom: []const u8, options: cartridge.Options, skip_bios: bool) !Started {
        const header = self.header;
        if (!self.identity().matches(rom)) {
            std.debug.print("BK2 expects ROM SHA-1 {s}; supplied ROM has {s}.\n", .{ header.sha1, &sha1(rom) });
            return error.Bk2RomMismatch;
        }
        const raw_sync = self.raw_sync;
        const sync = if (field(raw_sync, "o") != .null) field(raw_sync, "o") else raw_sync;
        if (sync != .null and sync != .object) return error.InvalidBk2SyncSettings;
        if (try boolSetting(sync, "SubframeInput", false)) return error.UnsupportedBk2Subframe;
        if (try boolSetting(sync, "OverrideGbPlayerDetect", false)) return error.UnsupportedBk2GameBoyPlayer;
        if (try boolSetting(sync, "OverrideVbaBugCompat", false)) return error.UnsupportedBk2VbaCompatibility;
        var emulator_options = try options.emulatorOptions(io, a);
        const mgba = std.ascii.eqlIgnoreCase(header.core, "mGBA");
        // mGBAHawk's deterministic recording path runs the BIOS even when its
        // normal gameplay setting requests skipping it. Older VBA-Next honors SkipBios.
        const source_skip = try boolSetting(sync, "SkipBios", true);
        emulator_options.boot = if (skip_bios) .cartridge else if (options.boot or mgba or !source_skip) .bios else .cartridge;
        emulator_options.rtc_enabled = options.rtc_enabled orelse try hardwareSetting(sync, "OverrideRtc");
        const has_rtc = emulator_options.rtc_enabled orelse gba.Rtc.detect(rom);
        emulator_options.rtc_start = options.rtc_start orelse if (has_rtc) try rtcSeconds(field(sync, "RTCInitialTime")) else gba.Rtc.epoch;
        emulator_options.peripherals.set(.rumble, try hardwareSetting(sync, "OverrideRumble"));
        emulator_options.peripherals.set(.solar, try hardwareSetting(sync, "OverrideLightSensor"));
        emulator_options.peripherals.set(.tilt, try hardwareSetting(sync, "OverrideTilt"));
        emulator_options.peripherals.set(.gyro, try hardwareSetting(sync, "OverrideGyro"));
        const machine = try a.create(gba.Emulator);
        try machine.init(rom, emulator_options);
        // The source uses sensor units different from Zaza's normalized inputs.
        // Only ignore those columns when this cartridge cannot read the sensors.
        if (machine.machine.bus.solar != null or machine.machine.bus.tilt != null or machine.machine.bus.gyro != null) return error.UnsupportedBk2SensorCartridge;
        var save = options.save;
        save.kind = save.kind orelse try saveKind(sync);
        try save.loadInitial(io, a, machine.saveMemory());
        if (self.firmwareMatches(emulator_options.bios) == false) std.debug.print("BK2 firmware SHA-1 {s} differs from the selected BIOS. This replay is a synchronization candidate.\n", .{header.bios_sha1});
        const real_time = try boolSetting(sync, "RTCUseRealTime", true);
        if (machine.machine.bus.rtc != null and real_time and !mgba and options.rtc_start == null) std.debug.print("The source used wall-clock RTC. A deterministic initial time is used; supply --rtc-start to match the recording.\n", .{});
        return .{ .machine = machine, .options = emulator_options };
    }
};

pub fn bundle(init: std.process.Init, options: cartridge.Options, args: []const [:0]const u8) !void {
    if (args.len < 3) return error.InvalidArguments;
    var prefix: ?usize = null;
    var skip_bios = false;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (eql(u8, args[i], "--frames") and prefix == null and i + 1 < args.len) {
            i += 1;
            prefix = try std.fmt.parseInt(usize, args[i], 10);
        } else if (eql(u8, args[i], "--skip-bios") and !skip_bios and !options.boot) {
            skip_bios = true;
        } else return error.InvalidArguments;
    }
    const a = init.arena.allocator();
    const movie = try Movie.open(a, init.io, args[1]);
    const header = movie.header;
    const inputs = movie.inputs;
    const count = prefix orelse inputs.frames.len;
    if (count == 0 or count > inputs.frames.len) return error.InvalidFrameCount;
    const rom = try cartridge.loadRom(init.io, a, args[0]);
    const started = try movie.start(a, init.io, rom, options, skip_bios);
    const machine = started.machine;
    const emulator_options = started.options;
    const rom_sha1 = sha1(rom);
    const actual_bios_sha1 = sha1(emulator_options.bios);
    const bios_matches = movie.firmwareMatches(emulator_options.bios);
    const raw_sync = movie.raw_sync;
    const state = try gba.StateCodec.init(machine).saveAlloc(a);
    var transcript: std.Io.Writer.Allocating = .init(a);
    const out = &transcript.writer;
    try out.print("zaza-session 2\nsave-type {s}\n", .{@tagName(machine.saveMemory().kind)});
    for (inputs.frames[0..count]) |buttons| {
        try Recording.writeStep(out, buttons, false);
        try machine.runFrame(buttons);
    }
    var pixels: gba.video.Frame = undefined;
    var footer: [128]u8 = undefined;
    try out.writeAll(try Session.transcriptFooter(&footer, count, Session.frameDigest(machine, &pixels)));
    try out.writeByte('\n');
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &hash, .{});
    var bios_hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(emulator_options.bios, &bios_hash, .{});
    const report = try std.json.Stringify.valueAlloc(a, .{
        .settings = .{ .revision = @import("build_info").revision },
        .bios_blake3 = &std.fmt.bytesToHex(bios_hash, .lower),
        .source_movie = .{
            .format = "BizHawk BK2",
            .core = header.core,
            .author = header.author,
            .emulator_version = header.version,
            .movie_version = header.movie_version,
            .original_frames = inputs.frames.len,
            .imported_frames = count,
            .rom_sha1 = &rom_sha1,
            .recorded_bios_sha1 = header.bios_sha1,
            .selected_bios_sha1 = &actual_bios_sha1,
            .bios_matches = bios_matches,
            .boot = @tagName(emulator_options.boot),
            .rtc_start = emulator_options.rtc_start,
            .sensor_columns_ignored = inputs.has_analog,
            .sync_settings = raw_sync,
            .source_synchronization_verified = false,
        },
    }, .{});
    try Replay.writeBytesMode(a, init.io, args[2], .{
        .title = std.fs.path.stem(args[1]),
        .game = if (header.game.len != 0) header.game else std.fs.path.stem(args[0]),
        .image = &std.fmt.bytesToHex(hash, .lower),
        .source = &rom_sha1,
        .playable_sha1 = &rom_sha1,
    }, transcript.written(), state, report, false);
    std.debug.print("Imported {d}/{d} frames from {s}. The replay verifies Zaza playback; source synchronization is unverified.\n", .{ count, inputs.frames.len, header.core });
}
