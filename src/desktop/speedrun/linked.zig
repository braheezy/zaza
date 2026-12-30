//! Account-specific final times and submission metadata for the active route.
const std = @import("std");
const Community = @import("community.zig");
const Account = @import("account.zig");
const Profiles = @import("profiles.zig");
const Linked = @This();
const a = std.heap.page_allocator;

const Target = struct { link: Profiles.Link, user: ?Account.Identity };
const Result = struct {
    pb: ?Community.PersonalBest = null,
    metadata: ?Community.ReviewMetadata = null,
    pb_status: []const u8 = "",
    metadata_status: []const u8 = "",
    fetched_at: ?i64 = null,
};

job: ?*Job = null,
future: ?std.Io.Future(void) = null,
deadline: i96 = 0,
retry_at: i96 = 0,
revision: u64 = 0,
status: []const u8 = "",
refresh_requested: bool = false,

fn sameUser(first: ?Account.Identity, second: ?Account.Identity) bool {
    if (first == null or second == null) return first == null and second == null;
    return std.mem.eql(u8, first.?.id, second.?.id);
}

pub fn sync(self: *Linked, io: std.Io, now: i96, link: ?Profiles.Link, user: ?Account.Identity) void {
    const route = link orelse {
        if (self.job != null) self.clear(io);
        return;
    };
    if (self.job) |job| {
        const target = job.target.value;
        if (target.link.matches(route) and sameUser(target.user, user) and !self.refresh_requested) return;
    }
    self.clear(io);
    self.refresh_requested = false;
    const job = Job.create(.{ .link = route, .user = user }) catch {
        self.status = "Could not prepare the linked category request.";
        return;
    };
    self.job = job;
    if (now < self.retry_at) {
        self.status = "Speedrun.com rate limit reached. Refresh in a minute.";
        return;
    }
    self.future = io.concurrent(Job.run, .{ job, io }) catch {
        self.status = "Could not start the linked category request. Refresh to retry.";
        return;
    };
    self.deadline = now + 30 * std.time.ns_per_s;
}

pub fn refresh(self: *Linked) void {
    if (self.future == null) self.refresh_requested = true;
}

pub fn poll(self: *Linked, io: std.Io, now: i96) void {
    const job = self.job orelse return;
    const future = if (self.future) |*value| value else return;
    if (!job.done.load(.acquire)) {
        if (now < self.deadline) return;
        future.cancel(io);
        if (job.result) |data| data.deinit();
        job.result = null;
        self.status = "Linked category request timed out. Refresh to retry.";
    } else {
        future.await(io);
        if (job.rate_limited) self.retry_at = now + 60 * std.time.ns_per_s;
        if (job.result == null) self.status = "Could not load the linked category. Refresh to retry.";
    }
    self.future = null;
    self.revision +%= 1;
}

fn clear(self: *Linked, io: std.Io) void {
    if (self.future) |*future| future.cancel(io);
    if (self.job) |job| job.destroy();
    self.future = null;
    self.job = null;
    self.status = "";
    self.revision +%= 1;
}

pub fn deinit(self: *Linked, io: std.Io) void {
    self.clear(io);
    self.* = .{};
}

pub fn result(self: *const Linked) ?Result {
    if (self.future != null) return null;
    const job = self.job orelse return null;
    return if (job.result) |data| data.value else null;
}

pub fn metadata(self: *const Linked, link: Profiles.Link) ?Community.ReviewMetadata {
    const job = self.job orelse return null;
    if (!job.target.value.link.matches(link)) return null;
    const data = self.result() orelse return null;
    return data.metadata;
}

pub fn snapshot(self: *const Linked) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .busy = self.future != null,
        .result = self.result(),
        .status = self.status,
    }, .{});
}

const Job = struct {
    target: std.json.Parsed(Target),
    result: ?std.json.Parsed(Result) = null,
    done: std.atomic.Value(bool) = .init(false),
    rate_limited: bool = false,

    fn create(target: Target) !*Job {
        const bytes = try std.json.Stringify.valueAlloc(a, target, .{});
        defer a.free(bytes);
        const parsed = try std.json.parseFromSlice(Target, a, bytes, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();
        const job = try a.create(Job);
        job.* = .{ .target = parsed };
        return job;
    }

    fn destroy(self: *Job) void {
        self.target.deinit();
        if (self.result) |data| data.deinit();
        a.destroy(self);
    }

    fn run(self: *Job, io: std.Io) void {
        defer self.done.store(true, .release);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var client: Community.Client = .{ .http = .{ .allocator = a, .io = io } };
        defer client.http.deinit();
        const target = self.target.value;
        var data: Result = .{};
        if (target.user) |user| {
            data.pb = Community.personalBest(scratch, &client, user.id, target.link) catch |err| failed: {
                if (err == error.Canceled) return;
                self.rate_limited = err == error.CommunityRateLimited;
                data.pb_status = if (self.rate_limited) "Speedrun.com rate limit reached." else "Could not load verified PB.";
                break :failed null;
            };
            if (data.pb == null and data.pb_status.len == 0) data.pb_status = "No verified PB for this route.";
        } else data.pb_status = "Connect Speedrun.com to see your verified PB.";
        if (!self.rate_limited) {
            data.metadata = Community.reviewMetadata(scratch, &client, target.link) catch |err| failed: {
                if (err == error.Canceled) return;
                self.rate_limited = err == error.CommunityRateLimited;
                data.metadata_status = if (self.rate_limited) "Speedrun.com rate limit reached." else "Could not load submission requirements.";
                break :failed null;
            };
        }
        if (data.metadata == null and data.metadata_status.len == 0) data.metadata_status = "Refresh category requirements to prepare a draft.";
        data.fetched_at = std.Io.Clock.real.now(io).toSeconds();
        const bytes = std.json.Stringify.valueAlloc(scratch, data, .{}) catch return;
        self.result = std.json.parseFromSlice(Result, a, bytes, .{ .allocate = .alloc_always }) catch null;
    }
};
