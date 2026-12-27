//! Durable Softcore awards. Only rcheevos-generated award requests enter
//! the vault. Never restore credentials or progress from the browsing cache.
const std = @import("std");
const c = @import("rcheevos");
const Vault = @import("achievement_keychain.zig");
const Sync = @This();
const a = std.heap.page_allocator;

pub const Award = struct {
    id: u32,
    hash: [32]u8,
    earned: i64,

    pub fn parse(post: []const u8, now: i64) ?Award {
        if (!std.mem.startsWith(u8, post, "r=awardachievement&")) return null;
        var fields = std.mem.tokenizeScalar(u8, post, '&');
        var id: u32 = 0;
        var hash: []const u8 = "";
        var casual = false;
        var elapsed: u32 = 0;
        while (fields.next()) |field| {
            if (std.mem.startsWith(u8, field, "a=")) id = std.fmt.parseInt(u32, field[2..], 10) catch return null;
            if (std.mem.startsWith(u8, field, "o=")) elapsed = std.fmt.parseInt(u32, field[2..], 10) catch return null;
            if (std.mem.startsWith(u8, field, "m=")) hash = field[2..];
            if (std.mem.eql(u8, field, "h=0")) casual = true;
        }
        if (id == 0 or hash.len != 32 or !casual) return null;
        for (hash) |ch| if (!std.ascii.isHex(ch)) return null;
        return .{ .id = id, .hash = hash[0..32].*, .earned = now - elapsed };
    }

    // The URL and POST data can point into raw.buffer. Keep the request at
    // the same address until the queue has copied both strings.
    pub fn initRequest(self: Award, raw: *c.rc_api_request_t, login: Vault.Login, now: i64) !void {
        const hash = self.hash ++ .{0};
        const result = c.rc_api_init_award_achievement_request(raw, &.{
            .username = login.username.ptr,
            .api_token = login.token.ptr,
            .achievement_id = self.id,
            .game_hash = @ptrCast(&hash),
            .hardcore = 0,
            .seconds_since_unlock = std.math.lossyCast(u32, now -| self.earned),
        });
        if (result != c.RC_OK) return error.InvalidAward;
    }

    pub fn accepted(self: Award, response: *const c.rc_api_server_response_t) bool {
        if (response.http_status_code != 200) return false;
        var result: c.rc_api_award_achievement_response_t = undefined;
        defer c.rc_api_destroy_award_achievement_response(&result);
        if (c.rc_api_process_award_achievement_server_response(&result, response) != c.RC_OK or result.response.succeeded == 0) return false;
        // rcheevos also accepts the server's "User already has..." response.
        return result.awarded_achievement_id == self.id or (result.awarded_achievement_id == 0 and result.response.error_message != null and
            std.mem.startsWith(u8, std.mem.span(result.response.error_message), "User already has"));
    }
};

const Change = union(enum) { restore, add: Award, remove: Award };

backend: ?Vault.Backend = null,
root: ?[]u8 = null,
account: [32]u8 = undefined,
changes: std.ArrayList(Change) = .empty,
worker: ?std.Io.Future(anyerror![]Award) = null,
done: std.atomic.Value(bool) = .init(false),
recovered: std.ArrayList(Award) = .empty,
retry_at: i96 = 0,
failed: bool = false,

pub fn enable(self: *Sync, root: []const u8, backend: Vault.Backend) void {
    if (self.backend != null) return;
    self.root = a.dupe(u8, root) catch {
        self.failed = true;
        return;
    };
    self.backend = backend;
}

pub fn change(self: *Sync, io: std.Io, op: Change) void {
    if (self.backend == null) return;
    self.changes.append(a, op) catch {
        self.failed = true;
        return;
    };
    self.pump(io, false);
}

pub fn pump(self: *Sync, io: std.Io, closing: bool) void {
    while (self.changes.items.len != 0) {
        if (self.worker == null) {
            self.done.store(false, .release);
            self.worker = io.concurrent(run, .{ self, io, self.changes.items[0] }) catch {
                self.failed = true;
                return;
            };
        }
        if (!closing and !self.done.load(.acquire)) return;
        const result = self.worker.?.await(io);
        self.worker = null;
        _ = self.changes.orderedRemove(0);
        const records = result catch {
            self.failed = true;
            continue;
        };
        defer a.free(records);
        self.recovered.appendSlice(a, records) catch {
            self.failed = true;
        };
    }
}

pub fn deinit(self: *Sync, io: std.Io) void {
    self.pump(io, true);
    self.changes.deinit(a);
    self.recovered.deinit(a);
    if (self.root) |root| a.free(root);
}

fn run(self: *Sync, io: std.Io, op: Change) anyerror![]Award {
    defer self.done.store(true, .release);
    // Serialize read-modify-write across player windows. The file contains no data.
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.root.?, .{});
    defer dir.close(io);
    const lock = try dir.createFile(io, "achievement-sync.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    var buf: [96]u8 = undefined;
    const entry = try std.fmt.bufPrintZ(&buf, "PendingAwards-{x}", .{self.account});
    const backend = self.backend.?;
    var job: Vault = .{ .io = io, .op = .read, .entry = entry };
    defer if (job.data) |data| a.free(data);
    try backend(&job);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var items: std.ArrayList(Award) = .empty;
    if (job.data) |data| try items.appendSlice(tmp, try std.json.parseFromSliceLeaky([]Award, tmp, data, .{}));
    if (op == .restore) return a.dupe(Award, items.items);
    switch (op) {
        .restore => unreachable,
        .add => |award| {
            for (items.items) |item| if (item.id == award.id) return &.{};
            try items.append(tmp, award);
        },
        .remove => |award| {
            for (items.items, 0..) |item, i| {
                if (item.id == award.id) {
                    _ = items.swapRemove(i);
                    break;
                }
            } else return &.{};
        },
    }
    var save: Vault = .{ .io = io, .op = if (items.items.len == 0) .remove else .save, .entry = entry };
    if (save.op == .save) {
        const bytes = try std.json.Stringify.valueAlloc(tmp, items.items, .{});
        if (bytes.len > 256 * 1024) return error.QueueFull;
        save.data = try tmp.dupeZ(u8, bytes);
    }
    try backend(&save);
    return &.{};
}
