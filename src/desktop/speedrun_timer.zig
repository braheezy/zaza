//! Per-cartridge LiveSplit timer and atomically saved split history.
const std = @import("std");
const Timer = @This();
const c = @import("livesplit");
const gba = @import("libzaza");
pub const Autosplitter = @import("speedrun/autosplitter.zig");
pub const Profiles = @import("speedrun/profiles.zig");
pub const Draft = @import("speedrun/draft.zig");
pub const Monitor = @import("speedrun/monitor.zig");

const a = std.heap.page_allocator;
pub const max_file = 32 * 1024 * 1024;
pub const Action = @import("speedrun_controls.zig").TimerAction;
engine: c.Timer,
splits: c.SplitsComponent,
layout: c.GeneralLayoutSettings,
io: std.Io,
dir: std.Io.Dir,
lock: std.Io.File,
profiles: Profiles,
title: []u8,
route_revision: u64 = 0,
rom: [32]u8,
identity: Autosplitter.Identity,
autosplitter: ?Autosplitter = null,
auto_enabled: bool = false,
observation_epoch: ?u64 = null,
auto_save_pending: bool = false,
paused_during_attempt: bool = false,
run_mode: bool = false,
monitor: ?*Monitor = null,
finished_assists: u16 = 0,
game_time_sample: ?f64 = null,
game_time_valid: bool = false,
completion_pending: union(enum) { none, finished: Draft.Capture, undo } = .none,
completed: ?std.json.Parsed(Draft.Completed) = null,

pub fn open(io: std.Io, root: []const u8, identity: Autosplitter.Identity, title: []const u8) !Timer {
    const rom = identity.hash;
    const folder = try std.fs.path.join(a, &.{ root, "Speedruns" });
    defer a.free(folder);
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{});
    errdefer dir.close(io);
    const lock_name = Profiles.filename(rom, 0, ".lss.lock");
    const lock = try dir.createFile(io, lock_name.slice(), .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    errdefer lock.close(io);
    var profiles = try Profiles.open(io, dir, rom);
    errdefer profiles.deinit();
    const owned_title = try a.dupe(u8, title);
    errdefer a.free(owned_title);
    const active = profiles.active();
    const engine = try loadEngine(io, dir, rom, active.id, if (active.id == 0) title else null);
    errdefer c.Timer_drop(engine);
    c.Timer_set_current_timing_method(engine, @intFromEnum(active.timing_method));
    const splits = c.SplitsComponent_new();
    errdefer c.SplitsComponent_drop(splits);
    c.SplitsComponent_set_visual_split_count(splits, 0);
    const layout = c.GeneralLayoutSettings_default();
    errdefer c.GeneralLayoutSettings_drop(layout);
    return .{
        .engine = engine,
        .splits = splits,
        .layout = layout,
        .io = io,
        .dir = dir,
        .lock = lock,
        .profiles = profiles,
        .title = owned_title,
        .rom = rom,
        .identity = identity,
        .completed = loadCompletion(io, dir, rom, active.id),
        .autosplitter = loadAutosplitter(io, dir, rom, active.id) catch |err| splitter: {
            std.log.warn("Could not restore autosplitter: {s}", .{@errorName(err)});
            break :splitter null;
        },
    };
}

fn freshRun(game_name: []const u8, category_name: []const u8) !c.Run {
    if (std.mem.indexOfScalar(u8, game_name, 0) != null or std.mem.indexOfScalar(u8, category_name, 0) != null) return error.InvalidProfileName;
    const game = try a.dupeZ(u8, game_name);
    defer a.free(game);
    const category = try a.dupeZ(u8, category_name);
    defer a.free(category);
    const run = c.Run_new();
    c.Run_set_game_name(run, game.ptr);
    c.Run_set_category_name(run, category.ptr);
    c.Run_push_segment(run, c.Segment_new("Finish"));
    return run;
}

fn loadEngine(io: std.Io, dir: std.Io.Dir, rom: [32]u8, id: u32, default_title: ?[]const u8) !c.Timer {
    const name = Profiles.filename(rom, id, ".lss");
    const run = if (dir.readFileAlloc(io, name.slice(), a, .limited(max_file))) |bytes| loaded: {
        defer a.free(bytes);
        break :loaded try parseRun(bytes, false);
    } else |err| switch (err) {
        error.FileNotFound => if (default_title) |title| try freshRun(title, "Any%") else return error.ProfileFileMissing,
        else => return err,
    };
    return c.Timer_new(run) orelse error.InvalidSplits;
}

pub fn deinit(self: *Timer) void {
    if (self.autosplitter) |*splitter| splitter.deinit();
    self.save() catch |err| std.log.err("Could not save speedrun splits: {s}", .{@errorName(err)});
    if (self.completed) |completed| completed.deinit();
    self.profiles.deinit();
    a.free(self.title);
    self.lock.close(self.io);
    self.dir.close(self.io);
    c.GeneralLayoutSettings_drop(self.layout);
    c.SplitsComponent_drop(self.splits);
    c.Timer_drop(self.engine);
}

pub fn activeProfileId(self: *const Timer) u32 {
    return self.profiles.active().id;
}

pub fn ensureIdle(self: *const Timer) !void {
    if (c.Timer_current_phase(self.engine) != 0) return error.ResetAttemptFirst;
}

fn swapProfile(self: *Timer, engine: c.Timer, splitter: ?Autosplitter) void {
    c.Timer_drop(self.engine);
    self.engine = engine;
    c.Timer_set_current_timing_method(engine, @intFromEnum(self.profiles.active().timing_method));
    if (self.completed) |completed| completed.deinit();
    self.completed = loadCompletion(self.io, self.dir, self.rom, self.activeProfileId());
    self.paused_during_attempt = false;
    self.completion_pending = .none;
    if (self.autosplitter) |*old| old.deinit();
    self.autosplitter = splitter;
    self.auto_enabled = false;
    self.observation_epoch = null;
    self.game_time_sample = null;
    self.game_time_valid = false;
    self.auto_save_pending = false;
    self.route_revision +%= 1;
}

pub fn createProfile(self: *Timer, input: []const u8, link: ?Profiles.Link) !void {
    try self.ensureIdle();
    const name = try self.profiles.checkName(input, null);
    const id = try self.profiles.nextId(self.io, self.dir, self.rom);
    const category = if (link) |selection| try selection.categoryLabel(a) else try a.dupe(u8, name);
    defer a.free(category);
    const run = try freshRun(if (link) |selection| selection.game_name else self.title, category);
    const engine = c.Timer_new(run) orelse return error.InvalidSplits;
    errdefer c.Timer_drop(engine);
    try self.save();
    const path = Profiles.filename(self.rom, id, ".lss");
    try writeEngine(engine, self.io, self.dir, path.slice(), false);
    // The exclusive file was just created. Roll back if publishing its profile fails.
    errdefer self.dir.deleteFile(self.io, path.slice()) catch {};
    try self.profiles.add(self.io, self.dir, self.rom, .{ .id = id, .name = name, .link = link });
    self.swapProfile(engine, null);
}

pub fn switchProfile(self: *Timer, id: u32) !void {
    if (id == self.activeProfileId()) return;
    try self.ensureIdle();
    if (self.profiles.find(id) == null) return error.ProfileNotFound;
    try self.save();
    const engine = try loadEngine(self.io, self.dir, self.rom, id, null);
    errdefer c.Timer_drop(engine);
    var splitter = loadAutosplitter(self.io, self.dir, self.rom, id) catch |err| value: {
        std.log.warn("Could not restore autosplitter: {s}", .{@errorName(err)});
        break :value null;
    };
    errdefer if (splitter) |*value| value.deinit();
    try self.profiles.select(self.io, self.dir, self.rom, id);
    self.swapProfile(engine, splitter);
}

pub fn renameProfile(self: *Timer, input: []const u8) !void {
    try self.ensureIdle();
    try self.flushCompletion();
    var profile = self.profiles.active();
    profile.name = try self.profiles.checkName(input, profile.id);
    try self.profiles.updateActive(self.io, self.dir, self.rom, profile);
}

pub fn linkProfile(self: *Timer, link: ?Profiles.Link) !void {
    try self.ensureIdle();
    try self.flushCompletion();
    var profile = self.profiles.active();
    profile.link = link;
    try self.profiles.updateActive(self.io, self.dir, self.rom, profile);
    self.route_revision +%= 1;
}

fn seconds(span: c.TimeSpanRef) ?f64 {
    return if (span == null) null else c.TimeSpan_total_seconds(span);
}

fn timingSeconds(value: c.TimeRef, method: Profiles.TimingMethod) ?f64 {
    return seconds(switch (method) {
        .real_time => c.Time_real_time(value),
        .game_time => c.Time_game_time(value),
    });
}

// LiveSplit's string results share a thread-local buffer. Copy each string
// before issuing another C API call that returns one.
fn copy(allocator: std.mem.Allocator, string: [*c]const u8) ![]const u8 {
    return allocator.dupe(u8, std.mem.span(string));
}

pub fn snapshot(self: *Timer, allocator: std.mem.Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const run = c.Timer_get_run(self.engine);
    const method: Profiles.TimingMethod = @enumFromInt(c.Timer_current_timing_method(self.engine));
    const phase = c.Timer_current_phase(self.engine);
    const count = c.Run_len(run);
    const state = c.SplitsComponent_state(self.splits, self.engine, self.layout);
    defer c.SplitsComponentState_drop(state);
    const Row = struct { name: []const u8, time: []const u8, delta: []const u8, color: []const u8, best: ?f64 };
    const rows = try scratch.alloc(Row, count);
    if (c.SplitsComponentState_len(state) != count) return error.InvalidSplitState;
    for (rows, 0..) |*row, i| {
        const segment = c.Run_segment(run, i);
        row.* = .{
            .name = try copy(scratch, c.Segment_name(segment)),
            .time = try copy(scratch, c.SplitsComponentState_column_value(state, i, 0)),
            .delta = try copy(scratch, c.SplitsComponentState_column_value(state, i, 1)),
            .color = try copy(scratch, c.SplitsComponentState_column_semantic_color(state, i, 1)),
            .best = timingSeconds(c.Segment_best_segment_time(segment), method),
        };
    }
    const game = try copy(scratch, c.Run_game_name(run));
    const category = try copy(scratch, c.Run_category_name(run));
    const sum = c.Analysis_calculate_sum_of_best(run, false, true, @intFromEnum(method));
    defer if (sum != null) c.TimeSpan_drop(sum);
    const index = c.Timer_current_split_index(self.engine);
    const ProfileRow = struct { id: u32, name: []const u8 };
    const profiles = try scratch.alloc(ProfileRow, self.profiles.entries().len);
    for (self.profiles.entries(), profiles) |profile, *row| row.* = .{ .id = profile.id, .name = profile.name };
    const AutoState = struct { name: []const u8, compatibility: Autosplitter.Compatibility, enabled: bool, split_count: ?usize, game_time: bool };
    return std.json.Stringify.valueAlloc(allocator, .{
        .game = game,
        .category = category,
        .attempts = c.Run_attempt_count(run),
        .phase = phase,
        .run_mode = self.run_mode,
        .assist_flags = if (self.run_mode) if (phase == 2) self.finished_assists else if (self.monitor) |monitor| monitor.flags(phase == 0) else 0 else 0,
        .timing_method = self.profiles.active().timing_method,
        .effective_timing_method = method,
        .game_time_ready = self.auto_enabled and self.game_time_sample != null,
        .elapsed = if (method == .game_time and !self.game_time_valid) @as(?f64, if (phase == 0) 0 else null) else timingSeconds(c.Timer_current_time(self.engine), method),
        .index = if (index < 0) @as(?usize, null) else @as(usize, @intCast(index)),
        .pb = timingSeconds(c.Segment_personal_best_split_time(c.Run_segment(run, count - 1)), method),
        .sum = seconds(sum),
        .segments = rows,
        .profiles = profiles,
        .active_profile = self.activeProfileId(),
        .profile_link = self.profiles.active().link,
        .completed = self.latestCompletion(),
        .autosplitter = if (self.autosplitter) |*splitter| @as(?AutoState, .{
            .name = splitter.parsed.value.name,
            .compatibility = splitter.compatibility(self.identity),
            .enabled = self.auto_enabled,
            .split_count = splitter.splitCount(),
            .game_time = splitter.game_clock != null,
        }) else null,
    }, .{});
}

pub fn action(self: *Timer, kind: Action) !void {
    const before = c.Timer_current_phase(self.engine);
    if (kind == .split and before == 0 and !self.canStart()) return error.GameTimeUnavailable;
    const before_index = c.Timer_current_split_index(self.engine);
    switch (kind) {
        .split => c.Timer_split_or_start(self.engine),
        .undo => c.Timer_undo_split(self.engine),
        .skip => c.Timer_skip_split(self.engine),
        .reset => c.Timer_reset(self.engine, true),
        .pause => c.Timer_toggle_pause(self.engine),
    }
    const after = c.Timer_current_phase(self.engine);
    self.noteTransition(before, after);
    if (before != after or before_index != c.Timer_current_split_index(self.engine)) self.route_revision +%= 1;
    if (before != after and (before == 2 or after == 2 or after == 0)) try self.save();
}

fn canStart(self: *const Timer) bool {
    return self.profiles.active().timing_method == .real_time or (self.auto_enabled and self.game_time_sample != null);
}

pub fn retry(self: *Timer) !void {
    self.rebaseline();
    try self.action(.reset);
}

pub fn setRunMode(self: *Timer, enabled: bool) !void {
    try self.ensureIdle();
    self.run_mode = enabled;
    if (self.monitor) |monitor| monitor.enabled.store(enabled, .release);
}

pub fn setTimingMethod(self: *Timer, method: Profiles.TimingMethod) !void {
    try self.ensureIdle();
    var profile = self.profiles.active();
    profile.timing_method = method;
    try self.profiles.updateActive(self.io, self.dir, self.rom, profile);
    c.Timer_set_current_timing_method(self.engine, @intFromEnum(method));
}

pub fn command(self: *Timer, message: []const u8) !void {
    const Request = struct { action: []const u8, op: ?[]const u8 = null, index: usize = 0, text: []const u8 = "" };
    const parsed = try std.json.parseFromSlice(Request, a, message, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const request = parsed.value;
    if (std.meta.stringToEnum(Action, request.action)) |kind| return self.action(kind);
    if (!std.mem.eql(u8, request.action, "edit") or c.Timer_current_phase(self.engine) != 0) return error.InvalidTimerAction;
    const Edit = enum { game, category, rename, add, remove, up, down };
    const op = std.meta.stringToEnum(Edit, request.op orelse return error.InvalidTimerAction) orelse return error.InvalidTimerAction;
    const run = c.Timer_get_run(self.engine);
    const count = c.Run_len(run);
    if (request.index >= count or request.text.len > 4096 or std.mem.indexOfScalar(u8, request.text, 0) != null) return error.InvalidTimerAction;
    switch (op) {
        .rename, .add => if (request.text.len == 0 or (op == .add and count >= 1000)) return error.InvalidTimerAction,
        .remove => if (count <= 1) return error.InvalidTimerAction,
        .up => if (request.index == 0) return error.InvalidTimerAction,
        .down => if (request.index + 1 == count) return error.InvalidTimerAction,
        else => {},
    }
    const value = try a.dupeZ(u8, request.text);
    defer a.free(value);
    const editor = c.RunEditor_new(c.Run_clone(run)) orelse return error.InvalidSplits;
    c.RunEditor_select_only(editor, request.index);
    switch (op) {
        .game => c.RunEditor_set_game_name(editor, value.ptr),
        .category => c.RunEditor_set_category_name(editor, value.ptr),
        .rename => c.RunEditor_active_set_name(editor, value.ptr),
        .add => {
            c.RunEditor_insert_segment_below(editor);
            c.RunEditor_active_set_name(editor, value.ptr);
        },
        .remove => c.RunEditor_remove_segments(editor),
        .up => c.RunEditor_move_segments_up(editor),
        .down => c.RunEditor_move_segments_down(editor),
    }
    try self.setRun(c.RunEditor_close(editor));
    self.route_revision +%= 1;
    self.auto_enabled = false;
    self.game_time_sample = null;
    try self.save();
}

fn setRun(self: *Timer, run: c.Run) !void {
    if (c.Timer_set_run(self.engine, run)) |rejected| {
        c.Run_drop(rejected);
        return error.InvalidSplits;
    }
    c.Timer_set_current_timing_method(self.engine, @intFromEnum(self.profiles.active().timing_method));
}

fn parseRun(data: []const u8, route_only: bool) !c.Run {
    const result = c.Run_parse(data.ptr, data.len, null);
    if (!c.ParseRunResult_parsed_successfully(result)) {
        c.ParseRunResult_drop(result);
        return error.InvalidSplits;
    }
    const run = c.ParseRunResult_unwrap(result);
    if (c.Run_len(run) == 0 or c.Run_len(run) > 1000) {
        c.Run_drop(run);
        return error.InvalidSplits;
    }
    if (!route_only) return run;
    const editor = c.RunEditor_new(run) orelse return error.InvalidSplits;
    c.RunEditor_clear_times(editor);
    return c.RunEditor_close(editor);
}

pub fn importSplits(self: *Timer, data: []const u8, route_only: bool) !void {
    try self.ensureIdle();
    if (data.len > max_file) return error.InvalidSplits;
    const engine = c.Timer_new(try parseRun(data, route_only)) orelse return error.InvalidSplits;
    errdefer c.Timer_drop(engine);
    const name = Profiles.filename(self.rom, self.activeProfileId(), ".lss");
    try writeEngine(engine, self.io, self.dir, name.slice(), true);
    c.Timer_drop(self.engine);
    self.engine = engine;
    c.Timer_set_current_timing_method(engine, @intFromEnum(self.profiles.active().timing_method));
    self.auto_enabled = false;
    self.game_time_sample = null;
    self.game_time_valid = false;
    self.auto_save_pending = false;
    self.route_revision +%= 1;
}

pub fn importForProfile(self: *Timer, profile: u32, revision: u64, data: []const u8, route_only: bool) !void {
    if (self.activeProfileId() != profile or self.route_revision != revision) return error.StaleSplitDownload;
    try self.importSplits(data, route_only);
}

pub fn importFile(self: *Timer, path: []const u8, route_only: bool) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(max_file));
    defer a.free(bytes);
    try self.importSplits(bytes, route_only);
}

pub fn exportFile(self: *Timer, path: []const u8) !void {
    try writeEngine(self.engine, self.io, std.Io.Dir.cwd(), path, true);
}

fn loadAutosplitter(io: std.Io, dir: std.Io.Dir, rom: [32]u8, id: u32) !?Autosplitter {
    const name = Profiles.filename(rom, id, ".autosplit.json");
    const data = dir.readFileAlloc(io, name.slice(), a, .limited(Autosplitter.max_file)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer a.free(data);
    return try Autosplitter.parse(a, data);
}

pub fn importAutosplitter(self: *Timer, path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(Autosplitter.max_file));
    defer a.free(bytes);
    var splitter = try Autosplitter.parse(a, bytes);
    errdefer splitter.deinit();
    const name = Profiles.filename(self.rom, self.activeProfileId(), ".autosplit.json");
    var file = try self.dir.createFileAtomic(self.io, name.slice(), .{ .replace = true });
    defer file.deinit(self.io);
    try file.file.writeStreamingAll(self.io, bytes);
    try file.file.sync(self.io);
    try file.replace(self.io);
    if (self.autosplitter) |*old| old.deinit();
    self.autosplitter = splitter;
    try self.enableAutosplitter(false);
}

pub fn enableAutosplitter(self: *Timer, enabled: bool) !void {
    if (!enabled) {
        self.auto_enabled = false;
        self.game_time_sample = null;
        const phase = c.Timer_current_phase(self.engine);
        if (self.game_time_valid and (phase == 1 or phase == 3)) {
            self.game_time_valid = false;
            c.Timer_deinitialize_game_time(self.engine);
            // LiveSplit requires a time in the active timing method to split.
            // Keep the attempt's real-time record if the game clock is removed.
            c.Timer_set_current_timing_method(self.engine, @intFromEnum(Profiles.TimingMethod.real_time));
        }
        return;
    }
    const splitter = if (self.autosplitter) |*value| value else return error.NoAutosplitter;
    if (splitter.splitCount()) |count| {
        if (count != c.Run_len(c.Timer_get_run(self.engine))) return error.AutosplitterSplitCountMismatch;
    }
    splitter.baseline = true;
    self.game_time_sample = null;
    self.auto_enabled = true;
}

pub fn rebaseline(self: *Timer) void {
    if (self.autosplitter) |*splitter| splitter.baseline = true;
    self.observation_epoch = null;
    self.game_time_sample = null;
}

fn setGameTime(self: *Timer, value: f64) void {
    const span = c.TimeSpan_from_seconds(value);
    defer c.TimeSpan_drop(span);
    c.Timer_set_game_time(self.engine, span);
}

fn beginGameTime(self: *Timer) void {
    self.game_time_valid = false;
    if (!self.auto_enabled) return;
    const value = self.game_time_sample orelse return;
    c.Timer_initialize_game_time(self.engine);
    c.Timer_pause_game_time(self.engine);
    self.setGameTime(value);
    self.game_time_valid = true;
}

pub fn observe(self: *Timer, machine: *const gba.Emulator, epoch: u64) void {
    if (!self.auto_enabled) return;
    const splitter = if (self.autosplitter) |*value| value else return;
    if (self.observation_epoch != epoch) {
        splitter.baseline = true;
        self.observation_epoch = epoch;
    }
    const phase = c.Timer_current_phase(self.engine);
    const previous_time = self.game_time_sample;
    self.game_time_sample = splitter.gameTime(machine);
    if (self.game_time_valid and (phase == 1 or phase == 3)) {
        if (self.game_time_sample) |value| {
            if (previous_time != value) self.setGameTime(value);
        }
    }
    const index = if (phase == 1) c.Timer_current_split_index(self.engine) else -1;
    const event = splitter.observe(machine, phase == 0, if (index >= 0) @intCast(index) else null) orelse return;
    switch (event) {
        .start => {
            if (!self.canStart()) return;
            c.Timer_start(self.engine);
        },
        .split => c.Timer_split(self.engine),
        .reset => c.Timer_reset(self.engine, true),
    }
    const after = c.Timer_current_phase(self.engine);
    self.noteTransition(phase, after);
    self.route_revision +%= 1;
    if (event == .reset or after == 2) self.auto_save_pending = true;
}

// Persist completed attempts on the UI thread, outside the committed frame path.
pub fn flushAutosplitter(self: *Timer) !void {
    if (self.auto_save_pending) try self.save() else try self.flushCompletion();
}

fn loadCompletion(io: std.Io, dir: std.Io.Dir, rom: [32]u8, profile: u32) ?std.json.Parsed(Draft.Completed) {
    return Draft.load(io, dir, rom, profile) catch |err| value: {
        std.log.warn("Could not restore completed speedrun: {s}", .{@errorName(err)});
        break :value null;
    };
}

pub fn latestCompletion(self: *const Timer) ?Draft.Completed {
    const link = self.profiles.active().link orelse return null;
    if (self.completion_pending != .none) return null;
    const completed = self.completed orelse return null;
    return if (completed.value.link.matches(link)) completed.value else null;
}

// Called under the timer mutex for both manual and automatic actions. Capture
// time immediately; allocating and persisting the attempt stays on the UI thread.
fn noteTransition(self: *Timer, before: u8, after: u8) void {
    if (before == 0 and after == 1) {
        self.paused_during_attempt = false;
        self.finished_assists = 0;
        if (self.monitor) |monitor| monitor.begin();
        self.beginGameTime();
    }
    if (after == 0) {
        self.game_time_valid = false;
        c.Timer_set_current_timing_method(self.engine, @intFromEnum(self.profiles.active().timing_method));
    }
    if (after == 3) self.paused_during_attempt = true;
    if (before == 2 and (after == 1 or after == 3) and self.game_time_valid) {
        if (self.game_time_sample) |value| self.setGameTime(value);
    }
    if (before != 2 and after == 2) self.finished_assists = if (self.run_mode) if (self.monitor) |monitor| monitor.flags(false) else 0 else 0;
    if (self.profiles.active().link == null) return;
    if (before == 2 and after != 2 and after != 0) self.completion_pending = .undo;
    if (before != 2 and after == 2) {
        const elapsed = seconds(c.Time_real_time(c.Timer_current_time(self.engine))) orelse return;
        if (!std.math.isFinite(elapsed) or elapsed <= 0) return;
        self.completion_pending = .{ .finished = .{
            .attempt = c.Run_attempt_count(c.Timer_get_run(self.engine)),
            .finished_at_ms = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms)),
            .seconds = elapsed,
            .paused = self.paused_during_attempt,
            .run_mode = self.run_mode,
            .assist_flags = self.finished_assists,
            .ingame_seconds = if (self.game_time_valid) seconds(c.Time_game_time(c.Timer_current_time(self.engine))) else null,
        } };
    }
}

fn flushCompletion(self: *Timer) !void {
    switch (self.completion_pending) {
        .none => return,
        .finished => |capture| {
            const completed = try Draft.record(self.io, self.dir, self.rom, self.profiles.active(), capture);
            if (self.completed) |old| old.deinit();
            self.completed = completed;
        },
        .undo => {
            try Draft.remove(self.io, self.dir, self.rom, self.activeProfileId());
            if (self.completed) |old| old.deinit();
            self.completed = null;
        },
    }
    self.completion_pending = .none;
}

fn save(self: *Timer) !void {
    const name = Profiles.filename(self.rom, self.activeProfileId(), ".lss");
    try writeEngine(self.engine, self.io, self.dir, name.slice(), true);
    self.auto_save_pending = false;
    try self.flushCompletion();
}

fn writeEngine(engine: c.Timer, io: std.Io, dir: std.Io.Dir, name: []const u8, replace: bool) !void {
    const bytes = std.mem.span(c.Timer_save_as_lss(engine));
    if (bytes.len == 0) return error.CouldNotSerializeSplits;
    var file = try dir.createFileAtomic(io, name, .{ .replace = replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    if (replace) try file.replace(io) else try file.link(io);
}

test "speedrun timer saves and reloads LiveSplit attempt history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    var timer = try open(io, dir, .{ .hash = @splat(1) }, "Test Game");
    try timer.action(.split);
    try timer.action(.split);
    try timer.action(.reset);
    const exported = try std.fs.path.join(std.testing.allocator, &.{ dir, "exported.lss" });
    defer std.testing.allocator.free(exported);
    try timer.exportFile(exported);
    timer.deinit();
    var reopened = try open(io, dir, .{ .hash = @splat(1) }, "Test Game");
    defer reopened.deinit();
    try reopened.importFile(exported, false);
    try std.testing.expectError(error.WouldBlock, open(io, dir, .{ .hash = @splat(1) }, "Test Game"));
    const snapshot_json = try reopened.snapshot(std.testing.allocator);
    defer std.testing.allocator.free(snapshot_json);
    const state = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot_json, .{});
    defer state.deinit();
    try std.testing.expectEqual(@as(i64, 1), state.value.object.get("attempts").?.integer);
    try std.testing.expect(state.value.object.get("pb").? != .null);
}

test "speedrun timer edits splits and pauses independently of elapsed time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    var timer = try open(io, dir, .{ .hash = @splat(2) }, "Test Game");
    defer timer.deinit();
    try timer.command("{\"action\":\"edit\",\"op\":\"rename\",\"text\":\"First\"}");
    try timer.command("{\"action\":\"edit\",\"op\":\"add\",\"text\":\"Finish\"}");
    try std.testing.expectEqual(@as(usize, 2), c.Run_len(c.Timer_get_run(timer.engine)));
    try std.testing.expectEqualStrings("Finish", std.mem.span(c.Segment_name(c.Run_segment(c.Timer_get_run(timer.engine), 1))));
    try timer.action(.split);
    try timer.action(.pause);
    const paused = seconds(c.Time_real_time(c.Timer_current_time(timer.engine)));
    try io.sleep(.fromNanoseconds(5 * std.time.ns_per_ms), .awake);
    try std.testing.expectEqual(paused, seconds(c.Time_real_time(c.Timer_current_time(timer.engine))));
    try timer.action(.pause);
    try timer.action(.split);
    const snapshot_json = try timer.snapshot(std.testing.allocator);
    defer std.testing.allocator.free(snapshot_json);
    const snapshot_state = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot_json, .{});
    defer snapshot_state.deinit();
    const rows = snapshot_state.value.object.get("segments").?.array.items;
    try std.testing.expectEqualStrings("First", rows[0].object.get("name").?.string);
    try std.testing.expect(rows[0].object.get("time").?.string.len != 0);
    try timer.action(.undo);
    try std.testing.expectEqual(@as(isize, 0), c.Timer_current_split_index(timer.engine));
    try timer.action(.skip);
    try timer.action(.split);
    try std.testing.expectEqual(@as(u8, 2), c.Timer_current_phase(timer.engine));
}

test "speedrun game time uses committed memory values and retains run-mode evidence" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const identity: Autosplitter.Identity = .{ .hash = @splat(19) };
    const rom = &@import("speedrun/fixture.zig").rom;
    const machine = try allocator.create(gba.Emulator);
    defer allocator.destroy(machine);
    try machine.init(rom, .{});
    const ram = &machine.machine.bus.ewram;
    var monitor: Monitor = .{};
    {
        var timer = try open(io, root, identity, "Game time test");
        defer timer.deinit();
        timer.monitor = &monitor;
        try timer.linkProfile(.{ .game_id = "game123", .game_name = "Demo", .category_id = "cat1", .category_name = "Any%", .timing = "ingame" });
        try timer.setTimingMethod(.game_time);
        try timer.setRunMode(true);
        try std.testing.expect(monitor.enabled.load(.acquire));
        try std.testing.expectError(error.GameTimeUnavailable, timer.action(.split));
        timer.autosplitter = try Autosplitter.parse(allocator,
            \\{"version":1,"name":"No clock","start":{"address":"0x02000010","type":"u8","equals":1},
            \\"splits":[{"address":"0x02000010","type":"u8","equals":2}]}
        );
        try timer.enableAutosplitter(true);
        timer.observe(machine, 0);
        ram[0x10] = 1;
        timer.observe(machine, 0);
        try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
        timer.autosplitter.?.deinit();
        timer.autosplitter = null;
        ram[0x10] = 0;
        timer.autosplitter = try Autosplitter.parse(allocator,
            \\{"version":1,"name":"Clock",
            \\"game_time":{"address":"0x02000020","type":"u32","ticks_per_second":100},
            \\"start":{"address":"0x02000010","type":"u8","equals":1},
            \\"splits":[{"address":"0x02000010","type":"u8","equals":2}]}
        );
        try timer.enableAutosplitter(true);
        monitor.note(.state_load);
        timer.observe(machine, 0);
        ram[0x10] = 1;
        timer.observe(machine, 0);
        try std.testing.expectEqual(@as(u8, 1), c.Timer_current_phase(timer.engine));
        try std.testing.expectError(error.ResetAttemptFirst, timer.setRunMode(false));
        std.mem.writeInt(u32, ram[0x20..][0..4], 125, .little);
        timer.observe(machine, 0);
        try std.testing.expectEqual(@as(?f64, 1.25), seconds(c.Time_game_time(c.Timer_current_time(timer.engine))));
        try io.sleep(.fromMilliseconds(5), .awake);
        try std.testing.expectEqual(@as(?f64, 1.25), seconds(c.Time_game_time(c.Timer_current_time(timer.engine))));
        try timer.action(.pause);
        try timer.action(.pause);
        monitor.note(.turbo);
        std.mem.writeInt(u32, ram[0x20..][0..4], 200, .little);
        ram[0x10] = 2;
        timer.observe(machine, 0);
        try std.testing.expectEqual(@as(u8, 2), c.Timer_current_phase(timer.engine));
        try timer.flushAutosplitter();
        const captured = timer.latestCompletion().?.capture;
        try std.testing.expectEqual(@as(?f64, 2), captured.ingame_seconds);
        try std.testing.expect(captured.run_mode);
        try std.testing.expectEqual(Monitor.Assist.state_load.mask() | Monitor.Assist.turbo.mask(), captured.assist_flags);
        monitor.boot();
        try timer.retry();
        try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
        try std.testing.expectEqual(@as(?f64, 2), timingSeconds(c.Segment_personal_best_split_time(c.Run_segment(c.Timer_get_run(timer.engine), 0)), .game_time));
    }
    var reopened = try open(io, root, identity, "Game time test");
    defer reopened.deinit();
    try std.testing.expectEqual(Profiles.TimingMethod.game_time, reopened.profiles.active().timing_method);
    try std.testing.expectEqual(@as(u8, 1), c.Timer_current_timing_method(reopened.engine));
    try std.testing.expectEqual(@as(?f64, 2), reopened.latestCompletion().?.capture.ingame_seconds);
    try std.testing.expect(reopened.latestCompletion().?.capture.run_mode);

    // A counter-only splitter leaves all start and split decisions manual.
    reopened.autosplitter = try Autosplitter.parse(allocator,
        \\{"version":2,"name":"Manual IGT",
        \\"game_time":{"address":"0x02000020","type":"u32","ticks_per_second":100}}
    );
    try reopened.enableAutosplitter(true);
    reopened.observe(machine, 0);
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(reopened.engine));
    try reopened.action(.split);
    std.mem.writeInt(u32, ram[0x20..][0..4], 450, .little);
    reopened.observe(machine, 0);
    try reopened.action(.split);
    try std.testing.expectEqual(@as(?f64, 4.5), reopened.latestCompletion().?.capture.ingame_seconds);
    try reopened.action(.reset);
    try reopened.action(.split);
    try reopened.enableAutosplitter(false);
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_timing_method(reopened.engine));
    try reopened.action(.split);
    try std.testing.expectEqual(@as(u8, 2), c.Timer_current_phase(reopened.engine));
    try std.testing.expectEqual(@as(?f64, null), reopened.latestCompletion().?.capture.ingame_seconds);
}

test "local autosplitter observes real cartridge frames and keeps manual fallback" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "demo.json" });
    defer allocator.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.json", .data = @embedFile("speedrun/fixture.json") });

    const rom = &@import("speedrun/fixture.zig").rom;
    const machine = try allocator.create(gba.Emulator);
    defer allocator.destroy(machine);
    try machine.init(rom, .{});
    const identity = Autosplitter.Identity.fromRom(@splat(3), rom);
    var timer = try open(io, dir, identity, "Autosplitter Demo");
    defer timer.deinit();
    try timer.importAutosplitter(path);
    try std.testing.expectEqual(Autosplitter.Compatibility.compatible, timer.autosplitter.?.compatibility(identity));
    try std.testing.expectEqual(Autosplitter.Compatibility.mismatch, timer.autosplitter.?.compatibility(.{ .hash = identity.hash, .game_code = "ABCD".*, .revision = 0 }));
    try std.testing.expectEqual(Autosplitter.Compatibility.unknown, timer.autosplitter.?.compatibility(.{ .hash = identity.hash }));
    try std.testing.expectError(error.AutosplitterSplitCountMismatch, timer.enableAutosplitter(true));
    try timer.importSplits(@embedFile("speedrun/fixture.lss"), false);

    const Frame = struct {
        fn run(t: *Timer, emulator: *gba.Emulator, buttons: gba.input.Buttons, epoch: u64) !void {
            try emulator.runFrame(buttons);
            t.observe(emulator, epoch);
        }
    };
    const A = gba.input.Button.a.mask();
    const B = gba.input.Button.b.mask();
    const select = gba.input.Button.select.mask();
    try Frame.run(&timer, machine, A, 0);
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    // Even a known mismatch or unknown identity remains user-overridable.
    timer.identity.game_code = "ABCD".*;
    try timer.enableAutosplitter(true);
    try Frame.run(&timer, machine, A, 0); // Establish baseline with A held.
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    try Frame.run(&timer, machine, 0, 0);
    try Frame.run(&timer, machine, A, 0);
    try std.testing.expectEqual(@as(u8, 1), c.Timer_current_phase(timer.engine));
    try Frame.run(&timer, machine, select, 0); // Finish arrives too early.
    try std.testing.expectEqual(@as(isize, 0), c.Timer_current_split_index(timer.engine));
    try Frame.run(&timer, machine, B, 1); // Discontinuity establishes a fresh baseline.
    try std.testing.expectEqual(@as(isize, 0), c.Timer_current_split_index(timer.engine));
    try Frame.run(&timer, machine, 0, 1);
    try Frame.run(&timer, machine, B, 1);
    try std.testing.expectEqual(@as(isize, 1), c.Timer_current_split_index(timer.engine));
    try Frame.run(&timer, machine, B, 1);
    try std.testing.expectEqual(@as(isize, 1), c.Timer_current_split_index(timer.engine));
    try Frame.run(&timer, machine, select, 1);
    try std.testing.expectEqual(@as(u8, 2), c.Timer_current_phase(timer.engine));
    try timer.flushAutosplitter();
    try machine.init(rom, .{});
    try timer.retry();
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    try std.testing.expect(timer.auto_enabled);
    try std.testing.expect(timer.autosplitter.?.baseline);
    try std.testing.expectEqual(@as(?u64, null), timer.observation_epoch);
    try Frame.run(&timer, machine, A, 1); // Same epoch after a fresh boot.
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    try Frame.run(&timer, machine, 0, 1);
    try Frame.run(&timer, machine, A, 1);
    try std.testing.expectEqual(@as(u8, 1), c.Timer_current_phase(timer.engine));
    try timer.retry();
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    try std.testing.expectEqual(@as(u32, 2), c.Run_attempt_count(c.Timer_get_run(timer.engine)));
    timer.identity.game_code = null;
    timer.identity.revision = null;
    try timer.enableAutosplitter(true);
    try timer.enableAutosplitter(false);
    try timer.action(.split);
    try timer.action(.split);
    try timer.action(.split);
    try std.testing.expectEqual(@as(u8, 2), c.Timer_current_phase(timer.engine));
    try timer.action(.reset);
    // A broken replacement leaves the selected autosplitter available.
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.json", .data = "{}" });
    try std.testing.expectError(error.InvalidAutosplitterFile, timer.importAutosplitter(path));
    try std.testing.expectEqualStrings("Zaza autosplitter demo", timer.autosplitter.?.parsed.value.name);
    // Read the retained copy after the original file has changed.
    timer.autosplitter.?.deinit();
    timer.autosplitter = null;
    timer.autosplitter = try loadAutosplitter(timer.io, timer.dir, timer.rom, timer.activeProfileId());
    try std.testing.expectEqualStrings("Zaza autosplitter demo", timer.autosplitter.?.parsed.value.name);
    try std.testing.expect(!timer.auto_enabled);
}

test "autosplitter rejects unsupported memory regions and overflowing watches" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "0x04000000", "0x0203ffff", "0x03008000" }) |address| {
        const data = try std.fmt.allocPrint(allocator, "{{\"version\":1,\"name\":\"Test\",\"splits\":[{{\"address\":\"{s}\",\"type\":\"u16\",\"equals\":1}}]}}", .{address});
        defer allocator.free(data);
        try std.testing.expectError(error.InvalidWatchAddress, Autosplitter.parse(allocator, data));
    }
    try std.testing.expectError(error.InvalidWatchValue, Autosplitter.parse(allocator, "{\"version\":1,\"name\":\"Test\",\"splits\":[{\"address\":\"0x02000000\",\"type\":\"u8\",\"equals\":256}]}"));
}

const repeated_splitter =
    \\{
    \\  "version": 2,
    \\  "name": "Repeated event test",
    \\  "rom": {"game_code": "ZAS1", "revision": 0},
    \\  "events": {
    \\    "start": {"edge": true, "any": [[
    \\      {"address":"0x02000010", "type":"u8", "equals":0},
    \\      {"address":"0x02000014", "type":"u32", "equals":7}
    \\    ]]},
    \\    "reset": {"any": [
    \\      [{"address":"0x02000014", "type":"u32", "equals":2}],
    \\      [{"address":"0x02000014", "type":"u32", "equals":3}]
    \\    ]},
    \\    "split": {"any": [
    \\      [{"address":"0x02000018", "type":"u16", "changed":true, "not_equals":0}],
    \\      [
    \\        {"address":"0x0200001B", "type":"u8", "previous_greater_than":0, "equals":0},
    \\        {"address":"0x0200001C", "type":"u16", "equals":12},
    \\        {"address":"0x0200001A", "type":"u8", "greater_than":0}
    \\      ]
    \\    ]}
    \\  }
    \\}
;

test "version 2 autosplitter repeats split events, evaluates compound rules and resets" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    var timer = try open(io, dir, .{ .hash = @splat(4), .game_code = "ZAS1".*, .revision = 0 }, "Repeated event test");
    defer timer.deinit();
    timer.autosplitter = try Autosplitter.parse(allocator, repeated_splitter);
    try std.testing.expectEqual(Autosplitter.Compatibility.compatible, timer.autosplitter.?.compatibility(timer.identity));
    try std.testing.expectEqual(@as(?usize, null), timer.autosplitter.?.splitCount());
    try timer.importSplits(@embedFile("speedrun/fixture.lss"), false); // Two arbitrary route splits.
    try timer.linkProfile(.{ .game_id = "game123", .game_name = "Demo", .category_id = "cat1", .category_name = "Any%", .timing = "realtime" });
    try timer.enableAutosplitter(true);
    const machine = try allocator.create(gba.Emulator);
    defer allocator.destroy(machine);
    try machine.init(&@import("speedrun/fixture.zig").rom, .{});
    const ram = &machine.machine.bus.ewram;
    timer.observe(machine, 0);
    // Both start conditions must match.
    ram[0x10] = 1;
    std.mem.writeInt(u32, ram[0x14..][0..4], 7, .little);
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    ram[0x10] = 0;
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(u8, 1), c.Timer_current_phase(timer.engine));
    std.mem.writeInt(u32, ram[0x14..][0..4], 8, .little);
    std.mem.writeInt(u16, ram[0x18..][0..2], 1, .little);
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(isize, 1), c.Timer_current_split_index(timer.engine));
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(isize, 1), c.Timer_current_split_index(timer.engine));
    // Consecutive nonzero counter changes can use the same split condition.
    std.mem.writeInt(u16, ram[0x18..][0..2], 2, .little);
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(u8, 2), c.Timer_current_phase(timer.engine));
    // A reset at the end of an attempt saves the finished run.
    try std.testing.expect(timer.completion_pending == .finished);
    std.mem.writeInt(u32, ram[0x14..][0..4], 2, .little);
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    try timer.flushAutosplitter();
    try std.testing.expect(timer.latestCompletion() != null);
    const finished = timer.latestCompletion().?.capture;

    try timer.action(.split);
    std.mem.writeInt(u32, ram[0x14..][0..4], 8, .little);
    std.mem.writeInt(u16, ram[0x18..][0..2], 0, .little);
    ram[0x1a] = 10;
    ram[0x1b] = 10;
    std.mem.writeInt(u16, ram[0x1c..][0..2], 1, .little);
    timer.observe(machine, 0);
    ram[0x1b] = 0;
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(isize, 0), c.Timer_current_split_index(timer.engine));
    // A matching target ID alone cannot split when the other predicate fails.
    ram[0x1b] = 10;
    std.mem.writeInt(u16, ram[0x1c..][0..2], 12, .little);
    timer.observe(machine, 0);
    ram[0x1b] = 0;
    ram[0x1a] = 0;
    timer.observe(machine, 0);
    try std.testing.expectEqual(@as(isize, 0), c.Timer_current_split_index(timer.engine));
    ram[0x1a] = 10;
    ram[0x1b] = 10;
    timer.observe(machine, 0);
    ram[0x1b] = 0;
    timer.observe(machine, 1); // State discontinuity suppresses the prior-value comparison.
    try std.testing.expectEqual(@as(isize, 0), c.Timer_current_split_index(timer.engine));
    ram[0x1b] = 10;
    timer.observe(machine, 1);
    ram[0x1b] = 0;
    timer.observe(machine, 1);
    try std.testing.expectEqual(@as(isize, 1), c.Timer_current_split_index(timer.engine));
    // Reset wins over a concurrent counter change and drops the active attempt.
    std.mem.writeInt(u32, ram[0x14..][0..4], 3, .little);
    std.mem.writeInt(u16, ram[0x18..][0..2], 3, .little);
    timer.observe(machine, 1);
    try std.testing.expectEqual(@as(u8, 0), c.Timer_current_phase(timer.engine));
    try timer.flushAutosplitter();
    try std.testing.expectEqual(finished, timer.latestCompletion().?.capture);
}

test {
    _ = @import("speedrun/community.zig");
    _ = @import("speedrun/account.zig");
    _ = @import("speedrun/draft.zig");
    _ = @import("speedrun/splits_download.zig");
}

test "speedrun profiles preserve legacy history, independent autosplitters and the active selection" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const rom: [32]u8 = @splat(12);
    const identity = Autosplitter.Identity.fromRom(rom, &@import("speedrun/fixture.zig").rom);
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.json", .data = @embedFile("speedrun/fixture.json") });
    const auto_path = try std.fs.path.join(allocator, &.{ root, "demo.json" });
    defer allocator.free(auto_path);
    const export_path = try std.fs.path.join(allocator, &.{ root, "premade.lss" });
    defer allocator.free(export_path);
    const legacy_name = Profiles.filename(rom, 0, ".lss");
    const index_name = Profiles.filename(rom, 0, ".profiles.json");
    {
        // Opening and closing a single legacy route retains its old filenames.
        var legacy = try open(io, root, identity, "Demo");
        defer legacy.deinit();
        try legacy.importSplits(@embedFile("speedrun/fixture.lss"), false);
        try legacy.importAutosplitter(auto_path);
        try legacy.action(.split);
        try legacy.action(.split);
        try legacy.action(.split);
        try legacy.action(.reset);
        try legacy.exportFile(export_path);
        try legacy.dir.access(io, legacy_name.slice(), .{});
        try std.testing.expectError(error.FileNotFound, legacy.dir.access(io, index_name.slice(), .{}));
    }
    const link: Profiles.Link = .{
        .game_id = "game123",
        .game_name = "Community Demo",
        .category_id = "cat1",
        .category_name = "Any%",
        .level_id = "level1",
        .level_name = "First stage",
        .timing = "realtime",
        .filters = &.{.{ .id = "var1", .value = "hard", .name = "Difficulty", .label = "Hard" }},
    };
    var second_id: u32 = undefined;
    {
        var timer = try open(io, root, identity, "Demo");
        defer timer.deinit();
        try std.testing.expectEqual(@as(u32, 0), timer.activeProfileId());
        try std.testing.expectEqual(@as(u32, 1), c.Run_attempt_count(c.Timer_get_run(timer.engine)));
        try std.testing.expect(timer.autosplitter != null);
        try std.testing.expectError(error.DuplicateProfileName, timer.createProfile("default", null));
        try timer.createProfile("Stage practice", link);
        second_id = timer.activeProfileId();
        try std.testing.expect(second_id != 0);
        try std.testing.expectEqualStrings("Any% · First stage · Hard", std.mem.span(c.Run_category_name(c.Timer_get_run(timer.engine))));
        try std.testing.expectEqual(@as(u32, 0), c.Run_attempt_count(c.Timer_get_run(timer.engine)));
        try std.testing.expect(timer.autosplitter == null);
        const premade = try std.Io.Dir.cwd().readFileAlloc(io, export_path, allocator, .limited(max_file));
        defer allocator.free(premade);
        try timer.importForProfile(second_id, timer.route_revision, premade, true);
        try std.testing.expectEqual(@as(usize, 2), c.Run_len(c.Timer_get_run(timer.engine)));
        try std.testing.expectEqual(@as(u32, 0), c.Run_attempt_count(c.Timer_get_run(timer.engine)));
        const last = c.Run_segment(c.Timer_get_run(timer.engine), 1);
        try std.testing.expect(seconds(c.Time_real_time(c.Segment_personal_best_split_time(last))) == null);
        try timer.renameProfile("Stage attempts");
        const revision = timer.route_revision;
        try timer.action(.split);
        try std.testing.expect(timer.route_revision != revision);
        try std.testing.expectError(error.ResetAttemptFirst, timer.switchProfile(0));
        try std.testing.expectError(error.ResetAttemptFirst, timer.importFile(export_path, false));
        try timer.action(.reset);
        try std.testing.expectError(error.StaleSplitDownload, timer.importForProfile(second_id, revision, @embedFile("speedrun/fixture.lss"), true));
        try timer.switchProfile(0);
        try std.testing.expectEqual(@as(u32, 1), c.Run_attempt_count(c.Timer_get_run(timer.engine)));
        try std.testing.expect(timer.autosplitter != null and !timer.auto_enabled);
        try timer.switchProfile(second_id);
        try std.testing.expect(timer.autosplitter == null);
        try std.testing.expectEqualStrings("Stage attempts", timer.profiles.active().name);
        try std.testing.expectEqualStrings("hard", timer.profiles.active().link.?.filters[0].value);
    }
    var reopened = try open(io, root, identity, "Demo");
    defer reopened.deinit();
    try std.testing.expectEqual(second_id, reopened.activeProfileId());
    try std.testing.expectEqualStrings("cat1", reopened.profiles.active().link.?.category_id);
    try std.testing.expectEqualStrings("level1", reopened.profiles.active().link.?.level_id.?);
    // A bad file cannot switch the active profile or replace its valid run.
    try reopened.dir.writeFile(io, .{ .sub_path = legacy_name.slice(), .data = "" });
    try std.testing.expectError(error.InvalidSplits, reopened.switchProfile(0));
    try std.testing.expectEqual(second_id, reopened.activeProfileId());
    try std.testing.expectEqual(@as(usize, 2), c.Run_len(c.Timer_get_run(reopened.engine)));
}

test "completed linked attempts survive reset and reopening, and undo invalidates completion" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const identity: Autosplitter.Identity = .{ .hash = @splat(17) };
    const link: Profiles.Link = .{ .game_id = "game123", .game_name = "Demo", .category_id = "cat1", .category_name = "Any%", .timing = "realtime" };
    var captured: Draft.Capture = undefined;
    {
        var timer = try open(io, root, identity, "Demo");
        defer timer.deinit();
        try timer.linkProfile(link);
        try timer.action(.split);
        try io.sleep(.fromMilliseconds(2), .awake);
        try timer.action(.pause);
        try timer.action(.pause);
        try timer.action(.split);
        captured = timer.latestCompletion().?.capture;
        try std.testing.expect(captured.paused and captured.seconds > 0);
        try timer.action(.reset);
        try std.testing.expectEqual(captured, timer.latestCompletion().?.capture);
        try timer.createProfile("Practice", null);
        try std.testing.expect(timer.latestCompletion() == null);
        try timer.switchProfile(0);
        try std.testing.expectEqual(captured, timer.latestCompletion().?.capture);
    }
    var reopened = try open(io, root, identity, "Demo");
    defer reopened.deinit();
    try std.testing.expectEqual(captured, reopened.latestCompletion().?.capture);
    try reopened.action(.split);
    try io.sleep(.fromMilliseconds(2), .awake);
    try reopened.action(.split);
    try std.testing.expect(reopened.latestCompletion() != null);
    try reopened.action(.undo);
    try std.testing.expect(reopened.latestCompletion() == null);
    try reopened.action(.reset);
    try std.testing.expect(try Draft.load(io, reopened.dir, identity.hash, 0) == null);
}
