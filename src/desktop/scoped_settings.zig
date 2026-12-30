const std = @import("std");
const Prefs = @import("preferences.zig");
const AudioSettings = @import("audio_settings.zig");
const Settings = @This();
pub const Background = @import("background_path.zig");

// Adding a field includes it in disk lookup, draft validation, inheritance and save.
pub const Field = enum { profile, affine_2x, threaded_video, scaling, vsync, filtering, pixel_grid, power_off_fade, sharpness, volume, muted, muted_channels, audio_filter, audio_latency, run_ahead };
const Spec = struct { max: u8, initial: u8 = 0 };
const specs = std.enums.EnumFieldStruct(Field, Spec, null){
    .profile = .{ .max = 2 },
    .vsync = .{ .max = 1, .initial = 1 },
    .affine_2x = .{ .max = 1 },
    .threaded_video = .{ .max = 1 },
    .scaling = .{ .max = 1 },
    .filtering = .{ .max = @intFromEnum(@import("../media/processed_screenshot.zig").Filter.mmpx) },
    .pixel_grid = .{ .max = 2 },
    .power_off_fade = .{ .max = 1, .initial = 1 },
    .sharpness = .{ .max = 2 },
    .volume = .{ .max = 100, .initial = 30 },
    .muted = .{ .max = 1 },
    .audio_latency = .{ .max = @intFromEnum(AudioSettings.Latency.high) },
    .audio_filter = .{ .max = @intFromEnum(AudioSettings.Filter.strong) },
    .muted_channels = .{ .max = 63 },
    .run_ahead = .{ .max = 1 },
};
background: struct { defaults: Background = .{}, overrides: ?Background = null } = .{},
defaults: std.enums.EnumFieldStruct(Field, u8, null),
overrides: std.enums.EnumFieldStruct(Field, ?u8, null),

pub fn backgroundImage(self: *const Settings) Background {
    return self.background.overrides orelse self.background.defaults;
}

pub fn effective(self: Settings, comptime field: Field) u8 {
    return @field(self.overrides, @tagName(field)) orelse @field(self.defaults, @tagName(field));
}

pub fn storeEffective(self: Settings, comptime field: Field, rom: ?[32]u8, value: u8) !void {
    try store(field, if (@field(self.overrides, @tagName(field)) != null) rom else null, value);
}

pub const Preset = struct {
    label: [:0]const u8,
    values: struct { profile: u8, filtering: u8 = 0, pixel_grid: u8, sharpness: u8 },

    pub fn matches(preset: Preset, settings: Settings) bool {
        inline for (std.meta.fields(@TypeOf(preset.values))) |field| {
            if (@field(preset.values, field.name) != settings.effective(@field(Field, field.name))) return false;
        }
        return true;
    }

    pub fn apply(preset: Preset, settings: *Settings) void {
        inline for (std.meta.fields(@TypeOf(preset.values))) |field| {
            const value = @field(preset.values, field.name);
            const local = &@field(settings.overrides, field.name);
            if (local.* != null) local.* = value else @field(settings.defaults, field.name) = value;
        }
    }
};

pub const presets = [_]Preset{
    .{ .label = "Clean pixels", .values = .{ .profile = 0, .pixel_grid = 0, .sharpness = 0 } },
    .{ .label = "Original handheld", .values = .{ .profile = 1, .pixel_grid = 1, .sharpness = 0 } },
    .{ .label = "Backlit SP", .values = .{ .profile = 2, .pixel_grid = 1, .sharpness = 1 } },
};

pub fn maximum(comptime field: Field) u8 {
    return @field(specs, @tagName(field)).max;
}

pub fn validate(self: Settings) !void {
    inline for (std.enums.values(Field)) |field| {
        const name = @tagName(field);
        const max = maximum(field);
        if (@field(self.defaults, name) > max or (@field(self.overrides, name) orelse 0) > max)
            return error.InvalidSetting;
    }
}

pub const Launch = struct {
    volume: ?u8 = null,
    muted: ?bool = null,
    threaded_video: bool = false,

    pub fn fromFlag(flag: ?u8) Launch {
        const v = flag orelse return .{};
        return .{ .volume = if (v == 0) 30 else v, .muted = v == 0 };
    }
};

pub fn playback(self: Settings, launch: Launch) AudioSettings {
    return .{
        .latency = @enumFromInt(self.effective(.audio_latency)),
        .filter = @enumFromInt(self.effective(.audio_filter)),
        .volume = launch.volume orelse self.effective(.volume),
        .muted = launch.muted orelse (self.effective(.muted) != 0),
        .muted_channels = @intCast(self.effective(.muted_channels)),
    };
}

fn read(comptime field: Field, rom: ?[32]u8) ?u8 {
    const value = Prefs.user.number(rom, @tagName(field)) orelse return null;
    return if (value <= @field(specs, @tagName(field)).max) value else null;
}

pub fn load(rom: ?[32]u8) Settings {
    var settings: Settings = undefined;
    settings.background = .{
        .defaults = Background.load(null) orelse .{},
        .overrides = if (rom != null) Background.load(rom) else null,
    };
    inline for (std.enums.values(Field)) |field| {
        const name = @tagName(field);
        @field(settings.defaults, name) = read(field, null) orelse @field(specs, name).initial;
        @field(settings.overrides, name) = if (rom != null) read(field, rom) else null;
    }
    return settings;
}

pub fn store(comptime field: Field, rom: ?[32]u8, value: ?u8) !void {
    try Prefs.saveNumber(rom, @tagName(field), value);
}

pub fn appendChanges(before: Settings, after: Settings, rom: ?[32]u8, a: std.mem.Allocator, changes: *std.ArrayList(Prefs.Change), launch: *Launch) !void {
    try after.validate();
    try Background.append(a, changes, null, before.background.defaults, after.background.defaults);
    if (rom != null) try Background.append(a, changes, rom, before.background.overrides, after.background.overrides);
    inline for (std.enums.values(Field)) |field| {
        const name = @tagName(field);
        const global = @field(after.defaults, name);
        const local = @field(after.overrides, name);
        const changed_default = @field(before.defaults, name) != global;
        const changed_override = rom != null and @field(before.overrides, name) != local;
        if (changed_default) try changes.append(a, try Prefs.Change.integer(a, null, name, global));
        if (changed_override) try changes.append(a, try Prefs.Change.integer(a, rom, name, local));
        if (changed_default or changed_override) switch (field) {
            .volume => launch.volume = null,
            .muted => launch.muted = null,
            else => {},
        };
    }
}

test "LCD power-off, desktop audio filter, run-ahead, threaded video and VSync defaults and overrides" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "zaza.ini" });
    defer a.free(path);
    Prefs.user = .{ .io = std.testing.io, .allocator = a, .path = path };
    defer {
        a.free(Prefs.user.text);
        Prefs.user = undefined;
    }
    const game = [_]u8{1} ** 32;
    try std.testing.expectEqual(1, load(game).effective(.power_off_fade));
    try store(.power_off_fade, null, 0);
    try std.testing.expectEqual(0, load(game).effective(.power_off_fade));
    try store(.power_off_fade, game, 1);
    try std.testing.expectEqual(1, load(game).effective(.power_off_fade));
    try store(.power_off_fade, game, null);
    try std.testing.expectEqual(0, load(game).effective(.power_off_fade));
    var video: @import("video_thread.zig") = .{};
    defer video.deinit();
    try std.testing.expectEqual(0, load(game).effective(.threaded_video));
    video.configure(std.testing.io, a, load(game), .{ .threaded_video = true });
    const initial = video.worker orelse return error.MissingWorker;
    try store(.threaded_video, null, 1);
    try store(.threaded_video, game, 0);
    try Prefs.user.reload();
    try std.testing.expectEqual(1, load(null).effective(.threaded_video));
    video.configure(std.testing.io, a, load(null), .{});
    try std.testing.expectEqual(initial, video.worker.?);
    video.configure(std.testing.io, a, load(game), .{});
    try std.testing.expect(video.worker == null);
    try std.testing.expectEqual(0, load(game).effective(.threaded_video));
    try store(.threaded_video, game, null);
    try std.testing.expectEqual(1, load(game).effective(.threaded_video));
    video.configure(std.testing.io, a, load(game), .{});
    try std.testing.expect(video.worker != null);
    try std.testing.expectEqual(0, load(game).effective(.run_ahead));
    try std.testing.expectEqual(1, load(game).effective(.vsync));
    try std.testing.expectEqual(AudioSettings.Filter.off, load(game).playback(.{}).filter);
    try std.testing.expectEqual(AudioSettings.Latency.balanced, load(game).playback(.{}).latency);
    try store(.audio_latency, null, 1);
    try store(.audio_latency, game, 2);
    try store(.audio_filter, null, 1);
    try store(.audio_filter, game, 2);
    try store(.vsync, game, 0);
    try store(.run_ahead, null, 1);
    try store(.run_ahead, game, 0);
    try Prefs.user.reload();
    try std.testing.expectEqual(AudioSettings.Filter.strong, load(game).playback(.{}).filter);
    try std.testing.expectEqual(AudioSettings.Latency.high, load(game).playback(.{}).latency);
    try store(.audio_latency, game, null);
    try std.testing.expectEqual(AudioSettings.Latency.low, load(game).playback(.{}).latency);
    try store(.audio_filter, game, null);
    try std.testing.expectEqual(AudioSettings.Filter.light, load(game).playback(.{}).filter);
    try std.testing.expectEqual(0, load(game).effective(.vsync));
    try store(.vsync, game, null);
    try std.testing.expectEqual(1, load(game).effective(.vsync));
    try std.testing.expectEqual(0, load(game).effective(.run_ahead));
    try std.testing.expectEqual(1, load(null).effective(.run_ahead));
    try store(.run_ahead, game, null);
    try std.testing.expectEqual(1, load(game).effective(.run_ahead));
}

test "desktop background round trips through settings and scoped preferences" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "zaza.ini" });
    defer a.free(path);
    Prefs.user = .{ .io = std.testing.io, .allocator = a, .path = path };
    defer {
        a.free(Prefs.user.text);
        Prefs.user = undefined;
    }
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const scratch = pool.allocator();
    const rom = [_]u8{7} ** 32;
    const before = load(rom);
    var draft = before;
    const file = "/Games/sky #1; sunset.png";
    draft.background.defaults = try Background.init(file);
    draft.background.overrides = .{};
    const json = try std.json.Stringify.valueAlloc(scratch, draft, .{});
    const after = try std.json.parseFromSliceLeaky(Settings, scratch, json, .{});
    var changes: std.ArrayList(Prefs.Change) = .empty;
    var launch: Launch = .{};
    try before.appendChanges(after, rom, scratch, &changes, &launch);
    try Prefs.user.save(changes.items);
    try std.testing.expectEqualStrings(file, load(null).backgroundImage().slice());
    try std.testing.expectEqualStrings("", load(rom).backgroundImage().slice());
    changes.clearRetainingCapacity();
    draft.background.overrides = null;
    try after.appendChanges(draft, rom, scratch, &changes, &launch);
    try Prefs.user.save(changes.items);
    try std.testing.expectEqualStrings(file, load(rom).backgroundImage().slice());
}
