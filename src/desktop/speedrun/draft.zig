//! A finished attempt and a locally exported, reviewed submission draft.
const std = @import("std");
const Profiles = @import("profiles.zig");
const Community = @import("community.zig");
const Account = @import("account.zig");
const a = std.heap.page_allocator;
const max_file = 2 * 1024 * 1024;

pub const Capture = struct {
    attempt: u32,
    finished_at_ms: i64,
    seconds: f64,
    paused: bool,
    run_mode: bool = false,
    assist_flags: u16 = 0,
    ingame_seconds: ?f64 = null,
};

pub const Completed = struct {
    version: u32 = 1,
    profile_id: u32,
    profile_name: []const u8,
    rom_hash: [64]u8,
    link: Profiles.Link,
    capture: Capture,
};

pub const Form = struct {
    attempt: u32,
    finished_at_ms: i64,
    date: []const u8,
    platform: []const u8 = "",
    region: []const u8 = "",
    video: []const u8 = "",
    comment: []const u8 = "",
    ingame: ?f64 = null,
    realtime_noloads: ?f64 = null,
    variables: []const Selection = &.{},
};
const Selection = struct { id: []const u8, value: []const u8, custom: bool = false };
const Value = struct { type: []const u8 = "pre-defined", value: []const u8 };

pub fn load(io: std.Io, dir: std.Io.Dir, rom: [32]u8, profile: u32) !?std.json.Parsed(Completed) {
    const name = Profiles.filename(rom, profile, ".completed.json");
    const bytes = dir.readFileAlloc(io, name.slice(), a, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Completed, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value.version != 1 or parsed.value.profile_id != profile or !std.mem.eql(u8, &parsed.value.rom_hash, &std.fmt.bytesToHex(rom, .lower)) or !validTime(parsed.value.capture.seconds)) return error.InvalidCompletedRun;
    return parsed;
}

pub fn record(io: std.Io, dir: std.Io.Dir, rom: [32]u8, profile: Profiles.Profile, captured: Capture) !std.json.Parsed(Completed) {
    const link = profile.link orelse return error.NoLinkedCategory;
    const completed: Completed = .{ .profile_id = profile.id, .profile_name = profile.name, .rom_hash = std.fmt.bytesToHex(rom, .lower), .link = link, .capture = captured };
    const bytes = try std.json.Stringify.valueAlloc(a, completed, .{});
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Completed, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const name = Profiles.filename(rom, profile.id, ".completed.json");
    try write(io, dir, name.slice(), bytes);
    return parsed;
}

pub fn remove(io: std.Io, dir: std.Io.Dir, rom: [32]u8, profile: u32) !void {
    const name = Profiles.filename(rom, profile, ".completed.json");
    dir.deleteFile(io, name.slice()) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn write(io: std.Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

fn validTime(seconds: f64) bool {
    return std.math.isFinite(seconds) and seconds > 0;
}

fn validDate(date: []const u8) bool {
    if (date.len != 10 or date[4] != '-' or date[7] != '-') return false;
    for (date, 0..) |ch, i| if (i != 4 and i != 7 and !std.ascii.isDigit(ch)) return false;
    const year = std.fmt.parseInt(u16, date[0..4], 10) catch return false;
    const month = std.fmt.parseInt(u8, date[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, date[8..10], 10) catch return false;
    if (year < 1970 or month < 1 or month > 12 or day < 1) return false;
    return day <= std.time.epoch.getDaysInMonth(year, @enumFromInt(month));
}

fn validVideo(video: []const u8) bool {
    if (video.len > 4096) return false;
    for (video) |ch| if (std.ascii.isWhitespace(ch) or std.ascii.isControl(ch)) return false;
    const uri = std.Uri.parse(video) catch return false;
    return uri.host != null and (std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "http"));
}

fn optionExists(options: []const Community.Option, id: []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, option.id, id)) return true;
    return false;
}

fn timingAllowed(metadata: Community.ReviewMetadata, timing: []const u8) bool {
    for (metadata.run_times) |value| if (std.mem.eql(u8, value, timing)) return true;
    return false;
}

pub fn prepare(allocator: std.mem.Allocator, completed: Completed, runner: Account.Identity, metadata: Community.ReviewMetadata, form: Form, revision: []const u8) ![]u8 {
    if (completed.capture.attempt != form.attempt or completed.capture.finished_at_ms != form.finished_at_ms) return error.CompletedRunChanged;
    if (!validTime(completed.capture.seconds) or !validDate(form.date)) return error.InvalidRunDateOrTime;
    if (form.platform.len != 0 and !optionExists(metadata.platforms, form.platform)) return error.InvalidPlatform;
    if (form.platform.len == 0 and metadata.platforms.len != 0) return error.ChoosePlatform;
    if (form.region.len != 0 and !optionExists(metadata.regions, form.region)) return error.InvalidRegion;
    if ((form.video.len == 0 and metadata.require_video) or (form.video.len != 0 and !validVideo(form.video))) return error.InvalidVideoUrl;
    if (form.comment.len > 8192 or form.variables.len > 256) return error.DraftTooLarge;
    var values: std.json.ArrayHashMap(Value) = .{};
    defer values.deinit(allocator);
    for (form.variables) |selected| {
        if (selected.value.len == 0) continue;
        var valid = false;
        for (metadata.variables) |variable| {
            if (!std.mem.eql(u8, selected.id, variable.id)) continue;
            if (selected.custom) {
                valid = variable.user_defined and selected.value.len <= 256 and std.mem.trim(u8, selected.value, " \t\r\n").len != 0;
            } else for (variable.choices) |choice| {
                if (std.mem.eql(u8, selected.value, choice.id)) {
                    valid = true;
                    break;
                }
            }
            break;
        }
        if (!valid or values.map.contains(selected.id)) return error.InvalidSubmissionVariable;
        try values.map.put(allocator, selected.id, .{ .type = if (selected.custom) "user-defined" else "pre-defined", .value = selected.value });
    }
    for (completed.link.filters) |filter| {
        const selected = values.map.get(filter.id) orelse return error.MissingSubmissionVariable;
        if (!std.mem.eql(u8, selected.type, "pre-defined") or !std.mem.eql(u8, selected.value, filter.value)) return error.LinkedVariableChanged;
    }
    for (metadata.variables) |variable| if (variable.mandatory and !values.map.contains(variable.id)) return error.MissingSubmissionVariable;
    const times = .{
        .realtime = if (timingAllowed(metadata, "realtime")) @as(?f64, completed.capture.seconds) else null,
        .realtime_noloads = form.realtime_noloads,
        .ingame = form.ingame,
    };
    if (times.ingame) |seconds| if (!timingAllowed(metadata, "ingame") or !validTime(seconds)) return error.InvalidRunDateOrTime;
    if (times.realtime_noloads) |seconds| if (!timingAllowed(metadata, "realtime_noloads") or !validTime(seconds)) return error.InvalidRunDateOrTime;
    if ((std.mem.eql(u8, completed.link.timing, "realtime") and times.realtime == null) or
        (std.mem.eql(u8, completed.link.timing, "ingame") and times.ingame == null) or
        (std.mem.eql(u8, completed.link.timing, "realtime_noloads") and times.realtime_noloads == null) or
        (times.realtime == null and times.ingame == null and times.realtime_noloads == null)) return error.MissingRequiredTime;
    return std.json.Stringify.valueAlloc(allocator, .{
        .version = @as(u32, 1),
        .runner = runner,
        .completed = completed,
        .emulator = "Zaza",
        .zaza_revision = revision,
        .category_website = metadata.website,
        .emulators_allowed = metadata.emulators_allowed,
        .request = .{ .run = .{
            .category = completed.link.category_id,
            .level = completed.link.level_id,
            .date = form.date,
            .platform = if (form.platform.len != 0) @as(?[]const u8, form.platform) else null,
            .region = if (form.region.len != 0) @as(?[]const u8, form.region) else null,
            .times = times,
            .emulated = true,
            .video = if (form.video.len != 0) @as(?[]const u8, form.video) else null,
            .comment = if (form.comment.len != 0) @as(?[]const u8, form.comment) else null,
            .variables = values,
        } },
    }, .{ .emit_null_optional_fields = false, .whitespace = .indent_2 });
}

test "submission draft binds actual completion and runner to reviewed fields" {
    const allocator = std.testing.allocator;
    const completed: Completed = .{
        .profile_id = 1,
        .profile_name = "Any% Hard",
        .rom_hash = std.fmt.bytesToHex(@as([32]u8, @splat(3)), .lower),
        .link = .{ .game_id = "game123", .game_name = "Test", .category_id = "cat1", .category_name = "Any%", .timing = "ingame", .filters = &.{.{ .id = "var1", .value = "hard", .name = "Difficulty", .label = "Hard" }} },
        .capture = .{ .attempt = 3, .finished_at_ms = 1798500000000, .seconds = 120.5, .paused = true },
    };
    const metadata: Community.ReviewMetadata = .{
        .website = "https://www.speedrun.com/test",
        .rules = "Test rules",
        .level_rules = "",
        .emulators_allowed = true,
        .require_video = true,
        .run_times = &.{ "realtime", "ingame" },
        .platforms = &.{.{ .id = "gba1", .name = "Game Boy Advance" }},
        .regions = &.{.{ .id = "usa1", .name = "USA" }},
        .variables = &.{ .{ .id = "var1", .name = "Difficulty", .choices = &.{ .{ .id = "hard", .label = "Hard", .rules = "" }, .{ .id = "easy", .label = "Easy", .rules = "" } }, .mandatory = true }, .{ .id = "var2", .name = "Version", .choices = &.{}, .mandatory = true, .user_defined = true } },
    };
    const runner: Account.Identity = .{ .id = "runner1", .name = "Test Runner" };
    var form: Form = .{ .attempt = 3, .finished_at_ms = completed.capture.finished_at_ms, .date = "2026-12-28", .platform = "gba1", .region = "usa1", .video = "https://example.com/video", .comment = "Fixture run", .variables = &.{ .{ .id = "var1", .value = "hard" }, .{ .id = "var2", .value = "1.2", .custom = true } } };
    try std.testing.expectError(error.MissingRequiredTime, prepare(allocator, completed, runner, metadata, form, "fixture"));
    form.ingame = 119.25;
    const bytes = try prepare(allocator, completed, runner, metadata, form, "fixture");
    defer allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    const run = parsed.value.object.get("request").?.object.get("run").?.object;
    try std.testing.expectEqualStrings("cat1", run.get("category").?.string);
    try std.testing.expect(run.get("players") == null);
    try std.testing.expect(run.get("emulated").?.bool);
    try std.testing.expectEqual(@as(f64, 120.5), run.get("times").?.object.get("realtime").?.float);
    try std.testing.expectEqual(@as(f64, 119.25), run.get("times").?.object.get("ingame").?.float);
    try std.testing.expectEqualStrings("user-defined", run.get("variables").?.object.get("var2").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("runner1", parsed.value.object.get("runner").?.object.get("id").?.string);
    form.variables = &.{.{ .id = "var1", .value = "easy" }};
    try std.testing.expectError(error.LinkedVariableChanged, prepare(allocator, completed, runner, metadata, form, "fixture"));
    form.video = "file:///private/video";
    try std.testing.expectError(error.InvalidVideoUrl, prepare(allocator, completed, runner, metadata, form, "fixture"));
    form.attempt = 4;
    try std.testing.expectError(error.CompletedRunChanged, prepare(allocator, completed, runner, metadata, form, "fixture"));
}
