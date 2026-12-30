//! Speedrun.com account credentials are independent of ROMs and route profiles.
const std = @import("std");
const Vault = @import("../achievement_keychain.zig");
const Account = @This();
const a = std.heap.page_allocator;
pub const auth_url = "https://www.speedrun.com/settings/api";
const max_key_length = 250;
pub const Identity = struct { id: []const u8, name: []const u8 };
const Profile = struct { id: []const u8, names: struct { international: []const u8 } };
const Response = struct { data: Profile };
const Verified = std.json.Parsed(Response);
const Verify = *const fn (std.Io, []const u8) anyerror!Verified;
const Operation = enum { restore, connect, disconnect };
const Saved = enum { unknown, none, present };

initialized: bool = false,
session: ?Session = null,
saved: Saved = .unknown,
status: []const u8 = "",
revision: u64 = 0,
retry_at: i96 = 0,
job: ?*Job = null,
future: ?std.Io.Future(void) = null,

const Session = struct {
    key: [:0]u8,
    profile: Verified,

    fn deinit(self: Session) void {
        erase(self.key);
        self.profile.deinit();
    }
};

fn erase(key: [:0]u8) void {
    std.crypto.secureZero(u8, key);
    a.free(key);
}

fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > max_key_length) return false;
    for (key) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

pub fn identity(self: *const Account) ?Identity {
    const session = self.session orelse return null;
    const user = session.profile.value.data;
    return .{ .id = user.id, .name = user.names.international };
}

pub fn snapshot(self: *const Account) ![]u8 {
    const profile = if (self.session) |session| session.profile.value.data else null;
    return std.json.Stringify.valueAlloc(a, .{
        .busy = self.job != null,
        .connected = profile != null,
        .name = if (profile) |user| user.names.international else "",
        .status = self.status,
        .can_forget = self.initialized and self.saved != .none,
        .can_restore = self.initialized and self.saved != .none and profile == null,
    }, .{});
}

pub fn restore(self: *Account, io: std.Io) void {
    if (!self.initialized) self.start(io, .restore, "");
}

pub fn start(self: *Account, io: std.Io, op: Operation, input: []const u8) void {
    self.startWith(io, op, input, Vault.system, verify) catch {
        self.status = "Could not start the account request. Try again.";
        self.revision +%= 1;
    };
}

fn startWith(self: *Account, io: std.Io, op: Operation, input: []const u8, backend: Vault.Backend, authenticate: Verify) !void {
    if (self.job != null) return;
    if (self.session != null and op != .disconnect) return;
    self.revision +%= 1;
    if (op != .disconnect and std.Io.Clock.awake.now(io).nanoseconds < self.retry_at) {
        self.status = "Speedrun.com rate limit reached. Try again in a minute.";
        return;
    }
    const key = std.mem.trim(u8, input, " \t\r\n");
    if (op == .connect and !validKey(key)) {
        self.status = "Paste the alphanumeric API key from Speedrun.com.";
        return;
    }
    const job = try a.create(Job);
    job.* = .{ .op = op, .saved = self.saved };
    errdefer job.destroy();
    if (op == .connect) job.key = try a.dupeZ(u8, key);
    self.future = try io.concurrent(Job.run, .{ job, io, backend, authenticate });
    self.job = job;
    self.initialized = true;
    if (op == .disconnect) {
        if (self.session) |session| session.deinit();
        self.session = null;
    }
    self.status = switch (op) {
        .restore => "Checking saved account…",
        .connect => "Connecting to Speedrun.com…",
        .disconnect => "Disconnecting…",
    };
}

pub fn poll(self: *Account, io: std.Io, now: i96) void {
    const job = self.job orelse return;
    if (!job.done.load(.acquire)) return;
    self.future.?.await(io);
    self.future = null;
    self.job = null;
    defer job.destroy();
    self.saved = job.saved;
    self.status = job.status;
    if (job.rate_limited) self.retry_at = now + 60 * std.time.ns_per_s;
    if (job.profile) |profile| {
        self.session = .{ .key = job.key.?, .profile = profile };
        job.key = null;
        job.profile = null;
    }
    self.revision +%= 1;
}

pub fn deinit(self: *Account, io: std.Io) void {
    if (self.job) |job| {
        self.future.?.cancel(io);
        job.destroy();
    }
    if (self.session) |session| session.deinit();
    self.* = .{};
}

const Job = struct {
    op: Operation,
    saved: Saved,
    key: ?[:0]u8 = null,
    profile: ?Verified = null,
    status: []const u8 = "",
    rate_limited: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    fn destroy(self: *Job) void {
        if (self.key) |key| erase(key);
        if (self.profile) |profile| profile.deinit();
        a.destroy(self);
    }

    fn run(self: *Job, io: std.Io, backend: Vault.Backend, authenticate: Verify) void {
        defer self.done.store(true, .release);
        var vault: Vault = .{ .service = .speedrun, .entry = "APIKey", .io = io, .op = .read };
        if (self.op == .disconnect) {
            vault.op = .remove;
            backend(&vault) catch {
                self.saved = .unknown;
                self.status = "Disconnected. Could not remove the saved key. Retry forgetting it.";
                return;
            };
            self.saved = .none;
            self.status = "Disconnected.";
            return;
        }
        if (self.op == .restore) {
            backend(&vault) catch {
                if (vault.data) |key| erase(key);
                self.saved = .unknown;
                self.status = "Credential store unavailable. You can connect for this session.";
                return;
            };
            self.key = vault.data;
            self.saved = if (self.key != null) .present else .none;
        }
        const key = self.key orelse return;
        const profile = if (validKey(key)) authenticate(io, key) else error.InvalidApiKey;
        self.profile = profile catch |err| {
            self.status = switch (err) {
                error.InvalidApiKey => "API key invalid or revoked. Connect with a new key.",
                error.AccountRateLimited => "Speedrun.com rate limit reached. Try again in a minute.",
                error.AccountTimeout => "Speedrun.com account request timed out. Try again.",
                else => "Could not verify the Speedrun.com account. Try again.",
            };
            self.rate_limited = err == error.AccountRateLimited;
            if (err == error.InvalidApiKey and self.op == .restore) {
                vault.data = null;
                vault.op = .remove;
                backend(&vault) catch {
                    self.status = "Saved API key invalid or revoked. Could not remove it from the credential store.";
                    return;
                };
                self.saved = .none;
            }
            return;
        };
        if (self.op == .connect) {
            vault.op = .save;
            vault.data = key;
            backend(&vault) catch {
                self.saved = .unknown;
                self.status = "Connected for this session. Could not save the key in the credential store.";
                return;
            };
            self.saved = .present;
        }
        self.status = "Connected. API key saved in the credential store.";
    }
};

fn parseProfile(bytes: []const u8) !Verified {
    const parsed = try std.json.parseFromSlice(Response, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    errdefer parsed.deinit();
    const user = parsed.value.data;
    if (user.id.len == 0 or user.id.len > 32 or user.names.international.len == 0 or user.names.international.len > 256) return error.InvalidProfile;
    for (user.id) |ch| if (!std.ascii.isAlphanumeric(ch)) return error.InvalidProfile;
    return parsed;
}

fn fetchProfile(io: std.Io, key: []const u8) !Verified {
    return fetchProfileAt(io, key, "https://www.speedrun.com/api/v1/profile");
}

fn fetchProfileAt(io: std.Io, key: []const u8, url: []const u8) !Verified {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const bytes = try a.alloc(u8, 64 * 1024);
    defer a.free(bytes);
    var writer: std.Io.Writer = .fixed(bytes);
    const response = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .{ .override = "Zaza desktop speedrun client" } },
        // Redirects are disabled so the key is sent only to this endpoint.
        .extra_headers = &.{ .{ .name = "X-API-Key", .value = key }, .{ .name = "Accept", .value = "application/json" } },
        .response_writer = &writer,
    });
    return switch (response.status) {
        .ok => parseProfile(writer.buffered()),
        .unauthorized, .forbidden => error.InvalidApiKey,
        .too_many_requests => error.AccountRateLimited,
        else => error.AccountRequestFailed,
    };
}

fn timeout(io: std.Io) void {
    io.sleep(.fromSeconds(20), .awake) catch {};
}

fn verify(io: std.Io, key: []const u8) !Verified {
    const Outcome = union(enum) { profile: anyerror!Verified, expired: void };
    var events: [2]Outcome = undefined;
    var race = std.Io.Select(Outcome).init(io, &events);
    defer while (race.cancel()) |event| {
        if (event == .profile) {
            if (event.profile) |profile| profile.deinit() else |_| {}
        }
    };
    try race.concurrent(.profile, fetchProfile, .{ io, key });
    try race.concurrent(.expired, timeout, .{io});
    return switch (try race.await()) {
        .profile => |result| result,
        .expired => error.AccountTimeout,
    };
}

const TestVault = struct {
    fn available(job: *Vault) !void {
        try std.testing.expectEqual(Vault.Service.speedrun, job.service);
        try std.testing.expectEqualStrings("APIKey", job.entry);
        switch (job.op) {
            .read => try job.copy("FixtureKey123"),
            .save => try std.testing.expectEqualStrings("FixtureKey123", job.data.?),
            .remove => {},
        }
    }

    fn unavailable(_: *Vault) !void {
        return error.VaultUnavailable;
    }

    fn accepted(_: std.Io, key: []const u8) !Verified {
        try std.testing.expectEqualStrings("FixtureKey123", key);
        return parseProfile(
            \\{"data":{"id":"abc123","names":{"international":"Test Runner","japanese":null},"weblink":"https://www.speedrun.com/user/example"}}
        );
    }

    fn revoked(_: std.Io, _: []const u8) !Verified {
        return error.InvalidApiKey;
    }

    fn limited(_: std.Io, _: []const u8) !Verified {
        return error.AccountRateLimited;
    }

    fn complete(account: *Account, io: std.Io) !void {
        while (account.job != null) {
            account.poll(io, std.Io.Clock.awake.now(io).nanoseconds);
            if (account.job != null) try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
};

test "Speedrun.com account connects, saves, restores and disconnects" {
    const io = std.testing.io;
    var account: Account = .{};
    defer account.deinit(io);
    try account.startWith(io, .connect, " FixtureKey123\n", TestVault.available, TestVault.accepted);
    try TestVault.complete(&account, io);
    try std.testing.expectEqual(Saved.present, account.saved);
    try std.testing.expectEqualStrings("abc123", account.session.?.profile.value.data.id);
    const snapshot_json = try account.snapshot();
    defer a.free(snapshot_json);
    try std.testing.expect(std.mem.indexOf(u8, snapshot_json, "Test Runner") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot_json, "FixtureKey123") == null);
    account.deinit(io);
    try account.startWith(io, .restore, "", TestVault.available, TestVault.accepted);
    try TestVault.complete(&account, io);
    try std.testing.expect(account.session != null);
    try account.startWith(io, .disconnect, "", TestVault.available, TestVault.accepted);
    try std.testing.expect(account.session == null);
    try TestVault.complete(&account, io);
    try std.testing.expectEqual(Saved.none, account.saved);
}

test "Speedrun.com account handles revoked keys, unavailable credentials and rate limits" {
    const io = std.testing.io;
    var account: Account = .{};
    defer account.deinit(io);
    try account.startWith(io, .connect, "injected\r\nheader", TestVault.available, TestVault.accepted);
    try std.testing.expect(account.job == null);
    try std.testing.expect(account.session == null);
    try account.startWith(io, .restore, "", TestVault.available, TestVault.revoked);
    try TestVault.complete(&account, io);
    try std.testing.expectEqual(Saved.none, account.saved);
    try std.testing.expect(account.session == null);
    try account.startWith(io, .connect, "FixtureKey123", TestVault.unavailable, TestVault.accepted);
    try TestVault.complete(&account, io);
    try std.testing.expect(account.session != null);
    try std.testing.expect(std.mem.indexOf(u8, account.status, "this session") != null);
    try account.startWith(io, .disconnect, "", TestVault.unavailable, TestVault.accepted);
    try TestVault.complete(&account, io);
    try std.testing.expect(account.session == null);
    try std.testing.expectEqual(Saved.unknown, account.saved);
    try account.startWith(io, .restore, "", TestVault.available, TestVault.limited);
    try TestVault.complete(&account, io);
    try std.testing.expectEqual(Saved.present, account.saved);
    try std.testing.expect(account.session == null);
    try account.startWith(io, .restore, "", TestVault.available, TestVault.accepted);
    try std.testing.expect(account.job == null);
    try account.startWith(io, .disconnect, "", TestVault.available, TestVault.accepted);
    try TestVault.complete(&account, io);
    try std.testing.expectEqual(Saved.none, account.saved);
}

fn profileFixture(io: std.Io, listener: *std.Io.net.Server, status: std.http.Status) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [8192]u8 = undefined;
    var out: [4096]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try std.testing.expectEqual(std.http.Method.GET, request.head.method);
    try std.testing.expectEqualStrings("/api/v1/profile", request.head.target);
    var headers = request.iterateHeaders();
    var has_key = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "X-API-Key")) {
            try std.testing.expectEqualStrings("FixtureKey123", header.value);
            has_key = true;
        }
    }
    try std.testing.expect(has_key);
    try request.respond(
        \\{"data":{"id":"abc123","names":{"international":"Test Runner"}}}
    , .{ .status = status, .keep_alive = false });
}

test "Speedrun.com profile request transmits the API key and handles authentication responses" {
    const io = std.testing.io;
    for ([_]std.http.Status{ .ok, .forbidden, .too_many_requests, .found }) |status| {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/api/v1/profile", .{listener.socket.address.getPort()});
        defer a.free(url);
        var future = try io.concurrent(profileFixture, .{ io, &listener, status });
        const result = fetchProfileAt(io, "FixtureKey123", url);
        try future.await(io);
        switch (status) {
            .ok => {
                const profile = try result;
                defer profile.deinit();
                try std.testing.expectEqualStrings("Test Runner", profile.value.data.names.international);
            },
            .forbidden => try std.testing.expectError(error.InvalidApiKey, result),
            .too_many_requests => try std.testing.expectError(error.AccountRateLimited, result),
            .found => try std.testing.expectError(error.AccountRequestFailed, result),
            else => unreachable,
        }
    }
}
