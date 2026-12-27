//! Read-only panel data. Never feed a cached set or unlock into rc_client.
const std = @import("std");
const c = @import("rcheevos");
const escaped = @import("../library/library_page.zig").escaped;
const Cache = @This();
const Allocator = std.mem.Allocator;
const limit = 8 * 1024 * 1024;

pub const Details = struct {
    rarity: ?f32 = null,
    unlocked: ?i64 = null,

    pub fn from(ach: *const c.rc_client_achievement_t, hardcore: bool) Details {
        const rate = if (hardcore) ach.rarity_hardcore else ach.rarity;
        return .{
            .rarity = if (rate >= 0 and rate <= 100) rate else null,
            .unlocked = if (ach.state == c.RC_CLIENT_ACHIEVEMENT_STATE_UNLOCKED and ach.unlock_time > 0) ach.unlock_time else null,
        };
    }

    pub fn markup(self: Details, w: *std.Io.Writer) !void {
        if (self.rarity == null and self.unlocked == null) return;
        try w.writeAll("<div class=details>");
        if (self.rarity) |rate| {
            try w.writeAll("<span title='Share of players who earned this achievement'>");
            if (rate > 0 and rate < 0.01) try w.writeAll("&lt;0.01") else try w.print("{d:.2}", .{rate});
            try w.writeAll("% earned</span>");
        }
        if (self.unlocked) |seconds| try w.print("<time data-seconds='{d}'></time>", .{seconds});
        try w.writeAll("</div>");
    }
};

const Row = struct {
    id: u32,
    title: []const u8,
    description: []const u8,
    points: u32,
    earned: bool,
    image: []const u8,
    details: Details = .{},
};
const List = struct { title: []const u8, rows: []const Row };

action: enum { none, save, read } = .none,
account: [32]u8 = undefined,
offline: ?[]u8 = null,
write: ?std.Io.Future(void) = null,

pub fn identify(self: *Cache, username: []const u8) void {
    std.crypto.hash.Blake3.hash(username, &self.account, .{});
}

pub fn clear(self: *Cache, a: Allocator, io: std.Io) void {
    if (self.write) |*job| job.await(io);
    if (self.offline) |html| a.free(html);
    self.* = .{ .account = self.account };
}

pub fn update(self: *Cache, a: Allocator, io: std.Io, root: []const u8, rom: [32]u8, handle: *c.rc_client_t) !void {
    if (self.action == .none) return;
    defer self.action = .none;
    if (self.write) |*job| {
        job.await(io);
        self.write = null;
    }
    const path = try std.fmt.allocPrint(a, "{s}/cache/achievements/{x}-{x}{s}.json", .{ root, self.account, rom, if (c.rc_client_get_hardcore_enabled(handle) != 0) @as([]const u8, "-hardcore") else "" });
    defer a.free(path);
    if (self.action == .read) {
        self.offline = try read(a, io, path);
        return;
    }
    const bytes = try snapshot(a, handle);
    errdefer a.free(bytes);
    const dest = try a.dupe(u8, path);
    errdefer a.free(dest);
    self.write = try io.concurrent(save, .{ a, io, dest, bytes });
}

fn snapshot(a: Allocator, handle: *c.rc_client_t) ![]u8 {
    const game = c.rc_client_get_game_info(handle);
    if (game == null) return error.NoGame;
    const list = c.rc_client_create_achievement_list(handle, c.RC_CLIENT_ACHIEVEMENT_CATEGORY_CORE, c.RC_CLIENT_ACHIEVEMENT_LIST_GROUPING_PROGRESS);
    if (list == null) return error.NoList;
    defer c.rc_client_destroy_achievement_list(list);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const hardcore = c.rc_client_get_hardcore_enabled(handle) != 0;
    var rows: std.ArrayList(Row) = .empty;
    for (0..list.*.num_buckets) |i| {
        const bucket = list.*.buckets[i];
        for (0..bucket.num_achievements) |j| {
            const ach = bucket.achievements[j];
            var url: [512]u8 = undefined;
            try rows.append(tmp, .{
                .id = ach.*.id,
                .title = std.mem.span(ach.*.title),
                .description = std.mem.span(ach.*.description),
                .points = ach.*.points,
                .details = Details.from(ach, hardcore),
                .earned = ach.*.state == c.RC_CLIENT_ACHIEVEMENT_STATE_UNLOCKED,
                .image = if (c.rc_client_achievement_get_image_url(ach, ach.*.state, &url, url.len) == c.RC_OK)
                    try tmp.dupe(u8, std.mem.sliceTo(&url, 0))
                else
                    "",
            });
        }
    }
    return std.json.Stringify.valueAlloc(a, List{ .title = std.mem.span(game.*.title), .rows = rows.items }, .{});
}

fn save(a: Allocator, io: std.Io, path: []u8, bytes: []u8) void {
    defer a.free(path);
    defer a.free(bytes);
    if (bytes.len > limit) return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, std.fs.path.dirname(path).?) catch return;
    var file = cwd.createFileAtomic(io, path, .{ .replace = true }) catch return;
    defer file.deinit(io);
    file.file.writeStreamingAll(io, bytes) catch return;
    file.replace(io) catch return;
}

pub fn badge(w: *std.Io.Writer, url: []const u8) !void {
    try w.writeAll("<span class=badge>");
    if (std.mem.startsWith(u8, url, "https://media.retroachievements.org/")) {
        try w.writeAll("<img loading=lazy alt='' src='");
        try escaped(w, url);
        try w.writeAll("'>");
    }
    try w.writeAll("</span>");
}

fn read(a: Allocator, io: std.Io, path: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, tmp, .limited(limit));
    const list = try std.json.parseFromSliceLeaky(List, tmp, bytes, .{});
    var html: std.Io.Writer.Allocating = .init(a);
    errdefer html.deinit();
    const w = &html.writer;
    try w.writeAll("<p role=alert>Cached list · Tracking unavailable</p><h1>");
    try escaped(w, list.title);
    var earned: usize = 0;
    for (list.rows) |row| earned += @intFromBool(row.earned);
    try w.print("</h1><p>{d} of {d} unlocked</p></header><section><h2>Achievements</h2>", .{ earned, list.rows.len });
    for (list.rows) |row| {
        try w.print("<article id='a{d}' data-state='{s}'>", .{ row.id, if (row.earned) @as([]const u8, "earned") else "locked" });
        try badge(w, row.image);
        try w.writeAll("<div class=info><b>");
        try escaped(w, row.title);
        try w.writeAll("</b><p>");
        try escaped(w, row.description);
        try w.writeAll("</p>");
        try row.details.markup(w);
        try w.print("</div><span class=points>{d} pts</span></article>", .{row.points});
    }
    try w.writeAll("</section>");
    return html.toOwnedSlice();
}
