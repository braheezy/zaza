//! All rc_client calls (including HTTP completions) run under the session's
//! normal synchronization. Only copied request data crosses to the I/O worker.
const std = @import("std");
const gba = @import("libzaza");
const c = @import("rcheevos");
const Client = @This();
const Sync = @import("achievement_sync.zig");
const Keychain = @import("achievement_keychain.zig");
const Notice = @import("fps.zig").Achievement;
const Handle = ?*c.rc_client_t;
const escaped = @import("../library/library_page.zig").escaped;

sync: Sync = .{},
boards: @import("leaderboards.zig") = .{},
cache: @import("achievement_cache.zig") = .{},
machine: ?*gba.Emulator,
handle: *c.rc_client_t,
http: std.http.Client,
queue: std.ArrayList(*Request) = .empty,
worker: ?std.Io.Future(void) = null,
deadline: i96 = 0,
retry_at: ?i96 = null,
retry_seconds: u8 = 0,
response_code: c_int = 0,
status: []const u8 = "Signing in…",
ready: bool = false,
disconnected: bool = false,
login_failed: bool = false,
keychain_action: ?Keychain.Operation = null,
keychain_warning: ?[]const u8 = null,
saved_token_hash: ?[32]u8 = null,
overlay_enabled: bool = true,
sound_pending: bool = false,
banner: ?Notice = null,
notices: [8]Notice = undefined,
notice_count: usize = 0,
notice_until: i96 = 0,
challenges: std.ArrayList(struct { id: u32, notice: Notice, until: i96 }) = .empty,
until: i96 = 0,
rewind: std.AutoHashMapUnmanaged(*const gba.Emulator.Checkpoint, []u8) = .empty,
saves: [32]?Snapshot = @splat(null),
next_save: usize = 0,

const Snapshot = struct { key: [32]u8, progress: []u8 };

pub fn login(a: std.mem.Allocator, io: std.Io, machine: *gba.Emulator, user: [:0]const u8, password: [:0]const u8) !*Client {
    const self = try create(a, io, machine);
    _ = c.rc_client_begin_login_with_password(self.handle, user, password, loggedIn, null);
    return self;
}

pub fn loginToken(a: std.mem.Allocator, io: std.Io, machine: *gba.Emulator, saved: Keychain.Login) !*Client {
    const self = try create(a, io, machine);
    self.cache.identify(saved.username);
    self.saved_token_hash = tokenHash(saved.token);
    _ = c.rc_client_begin_login_with_token(self.handle, saved.username, saved.token, loggedIn, null);
    return self;
}

pub fn hardcore(self: *const Client) bool {
    return c.rc_client_get_hardcore_enabled(self.handle) != 0;
}

/// Only configure a detached game. Switching on a live game would require
/// handling RC_CLIENT_EVENT_RESET before any more frames can be evaluated.
pub fn setMode(self: *Client, enabled: bool) void {
    std.debug.assert(!self.ready and c.rc_client_is_game_loaded(self.handle) == 0);
    c.rc_client_set_hardcore_enabled(self.handle, @intFromBool(enabled and (@import("builtin").is_test or @import("preferences.zig").hardcore_approved)));
}

pub fn restricted(self: *Client) void {
    self.notify("Unavailable in Hardcore");
}

fn tokenHash(token: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(token, &hash, .{});
    return hash;
}

pub fn credentials(self: *Client) ?Keychain.Login {
    const user = c.rc_client_get_user_info(self.handle);
    if (user == null or user.*.token == null or user.*.username == null) return null;
    return .{ .username = std.mem.span(user.*.username), .token = std.mem.span(user.*.token) };
}

fn create(a: std.mem.Allocator, io: std.Io, machine: *gba.Emulator) !*Client {
    const self = try a.create(Client);
    errdefer a.destroy(self);
    self.* = .{
        .machine = machine,
        .http = .{ .allocator = a, .io = io },
        .handle = c.rc_client_create(readMemory, send) orelse return error.OutOfMemory,
    };
    c.rc_client_set_userdata(self.handle, self);
    c.rc_client_set_hardcore_enabled(self.handle, 0);
    c.rc_client_set_event_handler(self.handle, event);
    return self;
}

pub fn destroy(self: *Client) void {
    const a = self.http.allocator;
    if (self.worker) |*f| f.cancel(self.http.io);
    // Completions may free callback data or enqueue follow-up requests. Drain
    // them before destroying the client, including a pending award retry.
    while (self.queue.items.len != 0) {
        const req = self.queue.items[0];
        if (req.code < 0) req.code = c.RC_API_SERVER_RESPONSE_CLIENT_ERROR;
        self.finish();
    }
    self.queue.deinit(a);
    // v12.5 can dispatch a pending mastery event on unload after clearing
    // client->game. Flush it while the game is still attached.
    if (c.rc_client_is_game_loaded(self.handle) != 0) c.rc_client_reset(self.handle);
    self.boards.clear(self.handle, a);
    c.rc_client_destroy(self.handle);
    self.challenges.deinit(a);
    self.clearRewind();
    for (self.saves) |slot| if (slot) |saved| a.free(saved.progress);
    self.cache.clear(a, self.http.io);
    self.sync.deinit(self.http.io);
    self.http.deinit();
    a.destroy(self);
}

fn from(handle: Handle) *Client {
    return @ptrCast(@alignCast(c.rc_client_get_userdata(handle).?));
}

// Only retry setup. rcheevos manages retries for awards and presence.
fn retryable(self: *Client, result: c_int) bool {
    if (self.response_code >= 400)
        return self.response_code == 408 or self.response_code == 429 or self.response_code >= 500;
    return result == c.RC_NO_RESPONSE or result == c.RC_API_FAILURE or result == c.RC_INVALID_JSON;
}

pub fn reconnecting(self: *const Client) bool {
    return self.retry_seconds != 0;
}

fn scheduleRetry(self: *Client) void {
    if (!self.reconnecting()) {
        self.cache.action = .read;
        self.setStatus("Offline. Retrying automatically.");
    }
    self.retry_seconds = std.math.clamp(self.retry_seconds * 2, 5, 60);
    self.retry_at = std.Io.Clock.awake.now(self.http.io).nanoseconds + @as(i96, self.retry_seconds) * std.time.ns_per_s;
}

pub fn cancelRetry(self: *Client) void {
    self.retry_at = null;
    self.retry_seconds = 0;
    self.cache.clear(self.http.allocator, self.http.io);
}

pub fn retryNow(self: *Client) void {
    self.retryDue(self.retry_at orelse return);
}

pub fn retryDue(self: *Client, now: i96) void {
    const due = self.retry_at orelse return;
    if (now < due) return;
    self.retry_at = null;
    if (self.login_failed) {
        // Re-read the keychain instead of retaining a second token or password.
        self.keychain_action = .read;
    } else {
        self.loadGame(self.machine.?);
    }
}

pub fn retryLogin(self: *Client, saved: ?Keychain.Login) void {
    if (!self.login_failed or !self.reconnecting()) return;
    if (saved) |login_info| {
        if (std.mem.eql(u8, &self.saved_token_hash.?, &tokenHash(login_info.token))) {
            self.login_failed = false;
            _ = c.rc_client_begin_login_with_token(self.handle, login_info.username, login_info.token, loggedIn, null);
            return;
        }
    }
    self.cancelRetry();
    self.status = "Saved login unavailable. Sign in again.";
}

fn loggedIn(result: c_int, _: [*c]const u8, handle: Handle, _: ?*anyopaque) callconv(.c) void {
    const self = from(handle);
    if (result != c.RC_OK) {
        self.login_failed = true;
        if (self.saved_token_hash != null and result != c.RC_EXPIRED_TOKEN and result != c.RC_INVALID_CREDENTIALS and self.retryable(result))
            return self.scheduleRetry();
        self.cancelRetry();
        if (self.saved_token_hash != null and (result == c.RC_EXPIRED_TOKEN or result == c.RC_INVALID_CREDENTIALS)) {
            self.keychain_action = .remove;
            self.setStatus("Login expired. Sign in again.");
        } else {
            self.setStatus(if (result == c.RC_INVALID_CREDENTIALS) "Check your username and password." else "Sign-in failed. Check your connection.");
        }
        return;
    }
    // An unchanged token needs no rewrite. This also avoids undoing sign-out
    // from a second player window when a delayed login completes.
    if (self.credentials()) |value| {
        self.cache.identify(value.username);
        self.sync.account = self.cache.account;
        self.sync.change(self.http.io, .restore);
        if (self.saved_token_hash == null or !std.mem.eql(u8, &self.saved_token_hash.?, &tokenHash(value.token)))
            self.keychain_action = .save;
    }
    self.loadGame(self.machine.?);
}

pub fn unloadGame(self: *Client) void {
    // Flush mastery before rcheevos drops the game. Keep the account and
    // HTTP queue alive so an outstanding award can still complete.
    if (c.rc_client_is_game_loaded(self.handle) != 0) c.rc_client_reset(self.handle);
    self.boards.clear(self.handle, self.http.allocator);
    c.rc_client_unload_game(self.handle);
    self.cancelRetry();
    self.machine = null;
    self.ready = false;
    self.clearRewind();
    for (&self.saves) |*slot| {
        if (slot.*) |saved| self.http.allocator.free(saved.progress);
        slot.* = null;
    }
    self.next_save = 0;
    self.challenges.clearRetainingCapacity();
    self.banner = null;
    self.until = 0;
    self.sound_pending = false;
    self.notice_count = 0;
    self.notice_until = 0;
}

pub fn loadGame(self: *Client, machine: *gba.Emulator) void {
    self.machine = machine;
    if (!self.reconnecting()) self.status = "Looking up game…";
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(machine.machine.bus.rom, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower) ++ .{0};
    _ = c.rc_client_begin_load_game(self.handle, @ptrCast(&hash), loaded, null);
}

fn loaded(result: c_int, _: [*c]const u8, handle: Handle, _: ?*anyopaque) callconv(.c) void {
    const self = from(handle);
    if (result != c.RC_OK and result != c.RC_NO_GAME_LOADED and result != c.RC_NOT_FOUND and self.retryable(result))
        return self.scheduleRetry();
    self.cancelRetry();
    switch (result) {
        c.RC_OK => {
            self.ready = true;
            var summary: c.rc_client_user_game_summary_t = .{};
            c.rc_client_get_user_game_summary(handle, &summary);
            if (summary.num_core_achievements == 0) return self.setStatus("No achievements available");
            self.cache.action = .save;
            self.status = "Tracking achievements";
            var buf: [48]u8 = undefined;
            self.notify(std.fmt.bufPrint(&buf, "{s}{d}/{d} unlocked", .{
                if (self.hardcore()) @as([]const u8, "Hardcore  ") else "", summary.num_unlocked_achievements, summary.num_core_achievements,
            }) catch unreachable);
        },
        c.RC_NO_GAME_LOADED, c.RC_NOT_FOUND => self.setStatus("Unrecognized ROM or no achievement set"),
        else => {
            self.setStatus("Could not load achievements.");
        },
    }
}

fn readMemory(address: u32, out: [*c]u8, count: u32, handle: Handle) callconv(.c) u32 {
    const bus = &(from(handle).machine orelse return 0).machine.bus;
    // rc_memory_regions_gameboy_advance concatenates IWRAM, EWRAM and
    // up to 64 KiB of save data. Never perform side-effecting bus reads.
    var offset: usize = address;
    var copied: u32 = 0;
    const save = bus.save.bytes();
    for ([_][]const u8{ &bus.iwram, &bus.ewram, save[0..@min(save.len, 65536)] }) |region| {
        if (offset >= region.len) {
            offset -= region.len;
            continue;
        }
        const n = @min(region.len - offset, count - copied);
        @memcpy(out[copied..][0..n], region[offset..][0..n]);
        copied += @intCast(n);
        if (copied == count) break;
        offset = 0;
    }
    return copied;
}

pub fn frame(self: *Client) void {
    if (self.ready) c.rc_client_do_frame(self.handle);
}

pub fn reset(self: *Client) void {
    if (self.ready) c.rc_client_reset(self.handle);
}

fn capture(self: *Client) ?[]u8 {
    if (!self.ready or self.hardcore()) return null;
    const a = self.http.allocator;
    const bytes = a.alloc(u8, c.rc_client_progress_size(self.handle)) catch return null;
    if (c.rc_client_serialize_progress_sized(self.handle, bytes.ptr, bytes.len) == c.RC_OK) return bytes;
    a.free(bytes);
    return null;
}

fn restore(self: *Client, bytes: ?[]const u8) void {
    if (!self.ready) return;
    const data = bytes orelse return self.reset();
    if (c.rc_client_deserialize_progress_sized(self.handle, data.ptr, data.len) != c.RC_OK) self.reset();
}

pub fn rememberRewind(self: *Client, slot: *const gba.Emulator.Checkpoint) void {
    const a = self.http.allocator;
    if (self.rewind.fetchRemove(slot)) |old| a.free(old.value);
    const data = self.capture() orelse return;
    self.rewind.put(a, slot, data) catch a.free(data);
}

pub fn restoreRewind(self: *Client, slot: *const gba.Emulator.Checkpoint) void {
    self.restore(self.rewind.get(slot));
}

pub fn clearRewind(self: *Client) void {
    const a = self.http.allocator;
    var it = self.rewind.valueIterator();
    while (it.next()) |data| a.free(data.*);
    self.rewind.deinit(a);
    self.rewind = .empty;
}

/// Keep progress local to this login. Match the state contents so renames
/// work and an overwritten slot never inherits an unrelated hit count.
fn stateKey(self: *Client) [32]u8 {
    // Restoring a state can change host metadata such as save.dirty. Match
    // the emulated time and every byte visible to the achievement runtime.
    const machine = &self.machine.?.machine;
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(std.mem.asBytes(&machine.elapsed_cycles));
    hash.update(&machine.bus.iwram);
    hash.update(&machine.bus.ewram);
    hash.update(machine.bus.save.bytes());
    var key: [32]u8 = undefined;
    hash.final(&key);
    return key;
}

pub fn rememberSave(self: *Client) void {
    if (!self.ready) return;
    const key = self.stateKey();
    const bytes = self.capture() orelse return;
    for (&self.saves) |*entry| {
        if (entry.*) |saved| {
            if (std.mem.eql(u8, &saved.key, &key)) {
                self.http.allocator.free(saved.progress);
                entry.* = .{ .key = key, .progress = bytes };
                return;
            }
        }
    }
    const slot = &self.saves[self.next_save];
    if (slot.*) |saved| self.http.allocator.free(saved.progress);
    slot.* = .{ .key = key, .progress = bytes };
    self.next_save = (self.next_save + 1) % self.saves.len;
}

pub fn restoreSave(self: *Client) void {
    if (!self.ready) return;
    const key = self.stateKey();
    for (self.saves) |entry| {
        const saved = entry orelse continue;
        if (std.mem.eql(u8, &saved.key, &key)) return self.restore(saved.progress);
    }
    self.reset();
}

fn setStatus(self: *Client, status: []const u8) void {
    self.status = status;
    self.notify(status);
}

fn notify(self: *Client, status: []const u8) void {
    self.banner = .{ .kind = .status };
    Notice.label(&self.banner.?.detail, "RetroAchievements");
    Notice.label(&self.banner.?.title, status);
    self.until = std.Io.Clock.awake.now(self.http.io).nanoseconds + 4 * std.time.ns_per_s;
}

pub fn overlay(self: *Client, now: i96) ?Notice {
    if (!self.overlay_enabled) return null;
    if (self.notice_count != 0) {
        if (self.notice_until == 0) self.notice_until = now + 4 * std.time.ns_per_s;
        if (now < self.notice_until) return self.notices[0];
        self.notice_count -= 1;
        std.mem.copyForwards(Notice, self.notices[0..self.notice_count], self.notices[1..][0..self.notice_count]);
        self.notice_until = 0;
        if (self.notice_count != 0) return self.overlay(now);
    }
    if (now < self.until) return self.banner;
    if (self.boards.tracker(self.handle)) |live| return live;
    for (self.challenges.items) |entry| {
        if (now < entry.until) return entry.notice;
    }
    return null;
}

fn queueNotice(self: *Client, notice: Notice) void {
    if (!self.overlay_enabled or self.notice_count == self.notices.len) return;
    self.notices[self.notice_count] = notice;
    self.notice_count += 1;
}

fn event(e: [*c]const c.rc_client_event_t, handle: Handle) callconv(.c) void {
    const self = from(handle);
    const ach = e.*.achievement;
    var buf: [80]u8 = undefined;
    switch (e.*.type) {
        c.RC_CLIENT_EVENT_LEADERBOARD_STARTED, c.RC_CLIENT_EVENT_LEADERBOARD_FAILED, c.RC_CLIENT_EVENT_LEADERBOARD_SUBMITTED => {
            self.boards.attempt(self.http.allocator, e.*.leaderboard.*.id, e.*.type == c.RC_CLIENT_EVENT_LEADERBOARD_STARTED);
            if (e.*.type == c.RC_CLIENT_EVENT_LEADERBOARD_STARTED) self.until = 0;
        },
        c.RC_CLIENT_EVENT_LEADERBOARD_SCOREBOARD => self.queueNotice(self.boards.record(self.handle, e.*)),
        c.RC_CLIENT_EVENT_ACHIEVEMENT_TRIGGERED => {
            self.sound_pending = true;
            self.cache.action = .save;
            var notice: Notice = .{ .kind = .unlock };
            Notice.label(&notice.title, std.mem.span(ach.*.title));
            Notice.label(&notice.detail, std.fmt.bufPrint(&buf, "Unlocked +{d} pts", .{ach.*.points}) catch unreachable);
            self.queueNotice(notice);
        },
        c.RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_SHOW, c.RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_UPDATE => {
            self.banner = .{ .kind = .progress, .percent = @intFromFloat(@min(100, @max(0, ach.*.measured_percent))) };
            Notice.label(&self.banner.?.title, std.mem.span(ach.*.title));
            Notice.label(&self.banner.?.detail, std.fmt.bufPrint(&buf, "Progress  {s}", .{std.mem.sliceTo(ach.*.measured_progress[0..], 0)}) catch unreachable);
            self.until = std.Io.Clock.awake.now(self.http.io).nanoseconds + 3 * std.time.ns_per_s;
        },
        c.RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_HIDE => {
            if (self.banner != null and self.banner.?.kind == .progress) self.until = 0;
        },
        c.RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW => {
            for (self.challenges.items) |entry| if (entry.id == ach.*.id) return;
            var notice: Notice = .{ .kind = .challenge };
            Notice.label(&notice.title, std.mem.span(ach.*.title));
            Notice.label(&notice.detail, "Challenge active");
            self.challenges.append(self.http.allocator, .{
                .id = ach.*.id,
                .notice = notice,
                .until = std.Io.Clock.awake.now(self.http.io).nanoseconds + 4 * std.time.ns_per_s,
            }) catch {};
        },
        c.RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_HIDE => {
            for (self.challenges.items, 0..) |entry, i| {
                if (entry.id == ach.*.id) {
                    _ = self.challenges.orderedRemove(i);
                    break;
                }
            }
        },
        c.RC_CLIENT_EVENT_GAME_COMPLETED => self.setStatus("All achievements unlocked!"),
        c.RC_CLIENT_EVENT_SERVER_ERROR => self.setStatus("RetroAchievements request failed"),
        c.RC_CLIENT_EVENT_DISCONNECTED => {
            self.disconnected = true;
            self.setStatus("Unlocks pending - Retrying");
        },
        c.RC_CLIENT_EVENT_RECONNECTED => {
            self.disconnected = false;
            self.setStatus("Unlocks synced");
        },
        else => {},
    }
}

fn userAgent(buf: []u8) ![]const u8 {
    var clause: [80]u8 = undefined;
    _ = c.rc_client_get_user_agent_clause(null, &clause, clause.len);
    return std.fmt.bufPrint(buf, "Zaza/{s} ({s}) {s}", .{ @import("build_info").version, @tagName(@import("builtin").os.tag), std.mem.sliceTo(&clause, 0) });
}

test "RetroAchievements client identity and casual-only registration" {
    var buf: [128]u8 = undefined;
    const agent = try userAgent(&buf);
    const version = @import("build_info").version;
    const parsed = try std.SemanticVersion.parse(version);
    try std.testing.expect(parsed.pre == null and parsed.build == null);
    try std.testing.expectEqualStrings("Zaza/" ++ version ++ " (" ++ @tagName(@import("builtin").os.tag) ++ ") rcheevos/12.5", agent);
    const prefs: @import("preferences.zig") = .{ .io = std.testing.io, .allocator = std.testing.allocator, .path = "", .text = "[defaults]\nachievement_hardcore=1\n" };
    try std.testing.expect(!prefs.hardcore());
}

test "RetroAchievements challenge notifications expire without ending tracking" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const machine = try a.create(gba.Emulator);
    defer a.destroy(machine);
    try machine.init(&.{ 0xfe, 0xff, 0xff, 0xea, 0, 0, 0, 0 }, .{});
    const client = try create(a, io, machine);
    defer client.destroy();
    var achievement = std.mem.zeroes(c.rc_client_achievement_t);
    achievement.id = 1;
    achievement.title = "Challenge";
    var e = std.mem.zeroes(c.rc_client_event_t);
    e.achievement = &achievement;
    e.type = c.RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW;
    event(&e, client.handle);
    const deadline = client.challenges.items[0].until;
    try std.testing.expectEqual(.challenge, client.overlay(deadline - 1).?.kind);
    try std.testing.expect(client.overlay(deadline) == null);
    try std.testing.expectEqual(@as(usize, 1), client.challenges.items.len);
    // Repeated show events for the same active challenge cannot renew the toast.
    event(&e, client.handle);
    try std.testing.expectEqual(deadline, client.challenges.items[0].until);
    try std.testing.expect(client.overlay(deadline) == null);
    // A different challenge can display even if the first is still active.
    achievement.id = 2;
    event(&e, client.handle);
    const second_deadline = client.challenges.items[1].until;
    try std.testing.expectEqual(.challenge, client.overlay(second_deadline - 1).?.kind);
    try std.testing.expect(client.overlay(second_deadline) == null);
    e.type = c.RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_HIDE;
    event(&e, client.handle);
    try std.testing.expectEqual(@as(usize, 1), client.challenges.items.len);
    achievement.id = 1;
    event(&e, client.handle);
    try std.testing.expectEqual(@as(usize, 0), client.challenges.items.len);
    // The challenge can announce a fresh activation and disappear immediately on hide.
    e.type = c.RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW;
    event(&e, client.handle);
    const fresh_deadline = client.challenges.items[0].until;
    try std.testing.expectEqual(.challenge, client.overlay(fresh_deadline - 1).?.kind);
    e.type = c.RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_HIDE;
    event(&e, client.handle);
    try std.testing.expect(client.overlay(fresh_deadline - 1) == null);
}

const Request = struct {
    award: ?Sync.Award = null,
    url: []u8,
    post: []u8,
    callback: c.rc_client_server_callback_t,
    data: ?*anyopaque,
    body: std.Io.Writer = .fixed(&.{}),
    code: c_int = c.RC_API_SERVER_RESPONSE_RETRYABLE_CLIENT_ERROR,
    done: std.atomic.Value(bool) = .init(false),

    fn run(req: *Request, http: *std.http.Client) void {
        defer req.done.store(true, .release);
        var agent: [128]u8 = undefined;
        const ua = userAgent(&agent) catch return;
        // Only set definitions can be large. Bound decompressed data and
        // reserve a trailing NUL for the C JSON parser.
        const limit: usize = if (std.mem.startsWith(u8, req.post, "r=achievementsets&")) 8 * 1024 * 1024 else 256 * 1024;
        req.body = .fixed(http.allocator.alloc(u8, limit + 1) catch return);
        const result = http.fetch(.{
            .location = .{ .url = req.url },
            .payload = req.post,
            .redirect_behavior = .unhandled,
            .headers = .{ .user_agent = .{ .override = ua }, .content_type = .{ .override = "application/x-www-form-urlencoded" } },
            .response_writer = &req.body,
        }) catch return;
        req.body.writeByte(0) catch return;
        req.code = @intFromEnum(result.status);
    }
};

fn send(raw: [*c]const c.rc_api_request_t, callback: c.rc_client_server_callback_t, data: ?*anyopaque, handle: Handle) callconv(.c) void {
    from(handle).enqueue(raw, callback, data) catch fail(callback, data);
}

fn fail(callback: c.rc_client_server_callback_t, data: ?*anyopaque) void {
    const msg = "Request cancelled";
    callback.?(&.{ .body = msg, .body_length = msg.len, .http_status_code = c.RC_API_SERVER_RESPONSE_CLIENT_ERROR }, data);
}

fn enqueue(self: *Client, raw: *const c.rc_api_request_t, callback: c.rc_client_server_callback_t, data: ?*anyopaque) !void {
    const a = self.http.allocator;
    if (raw.post_data == null or !std.mem.startsWith(u8, std.mem.span(raw.url), "https://retroachievements.org/")) return error.UnexpectedEndpoint;
    try self.queue.ensureUnusedCapacity(a, 1);
    const req = try a.create(Request);
    errdefer a.destroy(req);
    const url = try a.dupe(u8, std.mem.span(raw.url));
    errdefer a.free(url);
    req.* = .{ .url = url, .post = try a.dupe(u8, std.mem.span(raw.post_data)), .callback = callback, .data = data };
    if (callback != null and self.sync.backend != null) {
        req.award = Sync.Award.parse(req.post, std.Io.Clock.real.now(self.http.io).toSeconds());
        if (req.award) |award| self.sync.change(self.http.io, .{ .add = award });
    }
    self.queue.appendAssumeCapacity(req);
}

fn finish(self: *Client) void {
    const req = self.queue.orderedRemove(0);
    const a = self.http.allocator;
    defer a.destroy(req);
    defer a.free(req.url);
    defer a.free(req.post);
    defer std.crypto.secureZero(u8, req.post);
    defer a.free(req.body.buffer);
    const body = req.body.buffered();
    defer std.crypto.secureZero(u8, body);
    self.response_code = req.code;
    defer self.response_code = 0;
    const msg = "Network unavailable";
    const response: c.rc_api_server_response_t = if (req.code < 0)
        .{ .body = msg, .body_length = msg.len, .http_status_code = req.code }
    else
        .{ .body = body.ptr, .body_length = body.len - 1, .http_status_code = req.code };
    if (req.award) |award| {
        if (award.accepted(&response)) {
            self.sync.change(self.http.io, .{ .remove = award });
            for (self.sync.recovered.items, 0..) |item, i| {
                if (item.id != award.id) continue;
                _ = self.sync.recovered.orderedRemove(i);
                if (self.sync.recovered.items.len == 0) self.notify("Unlocks synced");
                break;
            }
        } else if (req.callback == null) {
            // Give other awards a turn, even if one keeps failing.
            const items = &self.sync.recovered;
            if (items.items.len > 1) {
                const first = items.orderedRemove(0);
                items.appendAssumeCapacity(first);
            }
            self.sync.retry_at = std.Io.Clock.awake.now(self.http.io).nanoseconds + 60 * std.time.ns_per_s;
        }
    }
    if (req.callback) |callback| callback(&response, req.data);
}

// Only replay awards recovered at login. rcheevos manages retries for
// unlocks earned in this process. Rebuild using the current token and age.
pub fn recoverAward(self: *Client, now: i96) !void {
    if (self.worker != null or self.sync.recovered.items.len == 0 or now < self.sync.retry_at) return;
    const login_info = self.credentials() orelse return;
    const award = self.sync.recovered.items[0];
    for (self.queue.items) |queued| {
        if (queued.award) |other| if (other.id == award.id) return;
    }
    var raw: c.rc_api_request_t = undefined;
    try award.initRequest(&raw, login_info, std.Io.Clock.real.now(self.http.io).toSeconds());
    defer c.rc_api_destroy_request(&raw);
    try self.enqueue(&raw, null, null);
    const req = self.queue.pop().?;
    req.award = award;
    self.queue.insertAssumeCapacity(0, req);
}

/// Called from the desktop event loop even while paused.
pub fn poll(self: *Client) void {
    const io = self.http.io;
    const now = std.Io.Clock.awake.now(io).nanoseconds;
    self.retryDue(now);
    if (self.worker) |*f| {
        if (self.queue.items[0].done.load(.acquire) or now >= self.deadline) {
            f.cancel(io);
            self.worker = null;
            self.finish();
        }
    }
    c.rc_client_idle(self.handle);
    self.sync.pump(io, false);
    self.recoverAward(now) catch {
        self.sync.retry_at = now + 60 * std.time.ns_per_s;
    };
    if (self.worker == null and self.queue.items.len != 0) {
        self.deadline = now + 20 * std.time.ns_per_s;
        self.worker = io.concurrent(Request.run, .{ self.queue.items[0], &self.http }) catch null;
        if (self.worker == null) self.finish();
    }
}

// Feed the same callbacks used by the HTTPS worker. Tests never contact RA.
pub fn mock(self: *Client, expected: []const u8, response: []const u8) !void {
    try std.testing.expect(self.queue.items.len != 0);
    const req = self.queue.items[0];
    try std.testing.expectStringStartsWith(req.post, expected);
    req.body = .fixed(try self.http.allocator.alloc(u8, response.len + 1));
    try req.body.writeAll(response);
    try req.body.writeByte(0);
    req.code = 200;
    self.finish();
}

const badge = @import("achievement_cache.zig").badge;

pub fn markup(self: *Client, w: *std.Io.Writer) !void {
    try w.writeAll("<header><div class=account>");
    const user = c.rc_client_get_user_info(self.handle);
    if (user != null) try escaped(w, std.mem.span(user.*.username)) else try w.writeAll("RetroAchievements");
    try w.writeAll(if (self.hardcore()) " · Hardcore" else " · Softcore");
    if (self.retry_at != null) {
        try w.writeAll("<span class='connection offline'>Offline <button id=retry>Retry</button></span>");
    } else if (self.reconnecting()) {
        try w.writeAll("<span class=connection>Reconnecting…</span>");
    } else if (self.disconnected) {
        try w.writeAll("<span class='connection offline'>Offline</span>");
    } else if (user != null and !self.login_failed) {
        try w.writeAll("<span class='connection online'>Online</span>");
    }
    try w.writeAll("</div>");
    if (self.sync.failed) try w.writeAll("<p role=alert>Keychain unavailable. Pending unlocks may not survive quitting.</p>");
    if (self.sync.recovered.items.len != 0) try w.print("<p role=status>Pending unlocks · {d}</p>", .{self.sync.recovered.items.len});
    if (self.keychain_warning) |message| {
        try w.writeAll("<p role=alert>");
        try escaped(w, message);
        try w.writeAll("</p>");
    }
    if (self.cache.offline) |html| return w.writeAll(html);
    if (!self.ready or !std.mem.eql(u8, self.status, "Tracking achievements")) {
        try w.writeAll("<p role=status>");
        try escaped(w, self.status);
        try w.writeAll("</p>");
    }
    const game = c.rc_client_get_game_info(self.handle);
    if (!self.ready or game == null) return w.writeAll("</header>");
    var url: [512]u8 = undefined;
    try w.writeAll("<div class=game>");
    if (c.rc_client_game_get_image_url(game, &url, url.len) == c.RC_OK) try badge(w, std.mem.sliceTo(&url, 0));
    try w.writeAll("<div><h1>");
    try escaped(w, std.mem.span(game.*.title));
    try w.writeAll("</h1>");
    var presence: [512]u8 = @splat(0);
    if (c.rc_client_get_rich_presence_message(self.handle, &presence, presence.len) > 0) {
        try w.writeAll("<p class=presence>");
        try escaped(w, std.mem.sliceTo(&presence, 0));
        try w.writeAll("</p>");
    }
    try w.writeAll("</div></div>");
    var summary: c.rc_client_user_game_summary_t = .{};
    c.rc_client_get_user_game_summary(self.handle, &summary);
    if (summary.num_core_achievements == 0) {
        try w.writeAll("</header>");
        return self.boards.markup(self.handle, w);
    }
    try w.print("<div class=totals><b>{d} of {d} unlocked</b><span>{d} / {d} pts</span></div><progress aria-label='Achievements unlocked' value='{d}' max='{d}'></progress></header>", .{
        summary.num_unlocked_achievements, summary.num_core_achievements, summary.points_unlocked, summary.points_core, summary.num_unlocked_achievements, summary.num_core_achievements,
    });
    try self.boards.markup(self.handle, w);
    const list = c.rc_client_create_achievement_list(self.handle, c.RC_CLIENT_ACHIEVEMENT_CATEGORY_CORE, c.RC_CLIENT_ACHIEVEMENT_LIST_GROUPING_PROGRESS);
    if (list == null) return;
    defer c.rc_client_destroy_achievement_list(list);
    const is_hardcore = self.hardcore();
    for (0..list.*.num_buckets) |i| {
        const bucket = list.*.buckets[i];
        try w.writeAll("<section><h2>");
        try escaped(w, std.mem.span(bucket.label));
        try w.writeAll("</h2>");
        for (0..bucket.num_achievements) |j| {
            const ach = bucket.achievements[j];
            const earned = ach.*.state == c.RC_CLIENT_ACHIEVEMENT_STATE_UNLOCKED;
            try w.print("<article id='a{d}' data-state='{s}'>", .{ ach.*.id, if (earned) @as([]const u8, "earned") else "locked" });
            if (c.rc_client_achievement_get_image_url(ach, ach.*.state, &url, url.len) == c.RC_OK) try badge(w, std.mem.sliceTo(&url, 0));
            try w.writeAll("<div class=info><b>");
            try escaped(w, std.mem.span(ach.*.title));
            try w.writeAll("</b><p>");
            try escaped(w, std.mem.span(ach.*.description));
            try w.writeAll("</p>");
            try @import("achievement_cache.zig").Details.from(ach, is_hardcore).markup(w);
            if (!earned and ach[0].measured_progress[0] != 0) {
                try w.print("<div class=measure><progress aria-label='Progress' max=100 value='{d:.1}'></progress>", .{ach.*.measured_percent});
                try escaped(w, std.mem.sliceTo(ach.*.measured_progress[0..], 0));
                try w.writeAll("</div>");
            }
            try w.print("</div><span class=points>{d} pts</span></article>", .{ach.*.points});
        }
        try w.writeAll("</section>");
    }
}
