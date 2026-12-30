//! Direct HTTPS split-file downloads. A completed request carries the route
//! revision and profile it was started for, so the host can reject stale data.
const std = @import("std");
const Download = @This();
const a = std.heap.page_allocator;
const max_file = 32 * 1024 * 1024;

pub const Ticket = struct { profile: u32, revision: u64, route_only: bool };
pub const Result = struct { ticket: Ticket, bytes: ?[]u8 = null, failure: ?anyerror = null };

job: ?*Job = null,
future: ?std.Io.Future(void) = null,
deadline: i96 = 0,

pub fn busy(self: *const Download) bool {
    return self.job != null;
}

fn validateUrl(url: []const u8) !void {
    if (url.len == 0 or url.len > 4096) return error.InvalidSplitUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidSplitUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or uri.host.?.isEmpty() or uri.user != null or uri.password != null) return error.InvalidSplitUrl;
    for (url) |ch| if (ch < 0x20 or ch == 0x7f) return error.InvalidSplitUrl;
}

pub fn start(self: *Download, io: std.Io, input: []const u8, ticket: Ticket) !void {
    if (self.busy()) return error.SplitDownloadInProgress;
    const url = std.mem.trim(u8, input, " \t\r\n");
    try validateUrl(url);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const owned = try a.dupe(u8, url);
    errdefer a.free(owned);
    job.* = .{ .url = owned, .ticket = ticket };
    self.future = try io.concurrent(Job.run, .{ job, io });
    self.job = job;
    self.deadline = std.Io.Clock.awake.now(io).nanoseconds + 30 * std.time.ns_per_s;
}

pub fn poll(self: *Download, io: std.Io, now: i96) ?Result {
    const job = self.job orelse return null;
    const complete = job.done.load(.acquire);
    if (!complete and now < self.deadline) return null;
    if (complete) self.future.?.await(io) else self.future.?.cancel(io);
    self.future = null;
    self.job = null;
    defer job.destroy();
    if (!complete) return .{ .ticket = job.ticket, .failure = error.SplitDownloadTimedOut };
    const bytes = job.bytes;
    job.bytes = null;
    return .{ .ticket = job.ticket, .bytes = bytes, .failure = job.failure };
}

pub fn cancel(self: *Download, io: std.Io) void {
    if (self.future) |*future| future.cancel(io);
    if (self.job) |job| job.destroy();
    self.* = .{};
}

const Job = struct {
    url: []u8,
    ticket: Ticket,
    bytes: ?[]u8 = null,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn destroy(self: *Job) void {
        if (self.bytes) |bytes| a.free(bytes);
        a.free(self.url);
        a.destroy(self);
    }

    fn run(self: *Job, io: std.Io) void {
        defer self.done.store(true, .release);
        self.bytes = fetch(io, self.url) catch |err| {
            self.failure = err;
            return;
        };
    }
};

fn fetch(io: std.Io, url: []const u8) ![]u8 {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const buffer = try a.alloc(u8, max_file);
    defer a.free(buffer);
    var writer: std.Io.Writer = .fixed(buffer);
    const response = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &writer,
        .headers = .{ .user_agent = .{ .override = "Zaza desktop split importer" } },
    }) catch |err| switch (err) {
        error.WriteFailed => return error.SplitFileTooLarge,
        else => return err,
    };
    if (response.status != .ok) return error.SplitDownloadFailed;
    if (writer.buffered().len == 0) return error.InvalidSplits;
    return a.dupe(u8, writer.buffered());
}

test "split URL importer accepts direct HTTPS URLs" {
    try validateUrl("https://example.com/routes/Any%25.lss?download=1");
    for ([_][]const u8{ "", "http://example.com/splits.lss", "file:///tmp/splits.lss", "https://user:pass@example.com/splits.lss", "https:///splits.lss" }) |url| {
        try std.testing.expectError(error.InvalidSplitUrl, validateUrl(url));
    }
}
