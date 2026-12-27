const std = @import("std");
const c = @import("rcheevos");
const escaped = @import("../library/library_page.zig").escaped;
const Notice = @import("fps.zig").Achievement;
const Boards = @This();

selected: u32 = 0,
near: bool = false,
pending: ?*c.rc_client_async_handle_t = null,
scores: [*c]c.rc_client_leaderboard_entry_list_t = null,
attempts: std.ArrayList(u32) = .empty,
last: ?Result = null,

const Result = struct {
    id: u32,
    score: [c.RC_CLIENT_LEADERBOARD_DISPLAY_SIZE]u8,
    best: [c.RC_CLIENT_LEADERBOARD_DISPLAY_SIZE]u8,
    rank: u32,
    total: u32,
};

fn clearSelection(self: *Boards, handle: *c.rc_client_t) void {
    if (self.pending) |request| c.rc_client_abort_async(handle, request);
    if (self.scores != null) c.rc_client_destroy_leaderboard_entry_list(self.scores);
    self.pending = null;
    self.scores = null;
    self.selected = 0;
}

pub fn clear(self: *Boards, handle: *c.rc_client_t, a: std.mem.Allocator) void {
    self.clearSelection(handle);
    self.attempts.deinit(a);
    self.* = .{};
}

pub fn fetch(self: *Boards, handle: *c.rc_client_t, id: u32, near: bool) void {
    if (id == 0 or c.rc_client_get_leaderboard_info(handle, id) == null) return;
    if (self.selected == id and self.near == near and self.pending != null) return;
    self.clearSelection(handle);
    self.selected = id;
    self.near = near;
    self.pending = if (near)
        c.rc_client_begin_fetch_leaderboard_entries_around_user(handle, id, 10, fetched, self)
    else
        c.rc_client_begin_fetch_leaderboard_entries(handle, id, 1, 10, fetched, self);
}

fn fetched(result: c_int, _: [*c]const u8, list: [*c]c.rc_client_leaderboard_entry_list_t, _: ?*c.rc_client_t, data: ?*anyopaque) callconv(.c) void {
    const self: *Boards = @ptrCast(@alignCast(data.?));
    self.pending = null;
    if (result == c.RC_OK) self.scores = list else if (list != null) c.rc_client_destroy_leaderboard_entry_list(list);
}

pub fn attempt(self: *Boards, a: std.mem.Allocator, id: u32, started: bool) void {
    if (std.mem.indexOfScalar(u32, self.attempts.items, id)) |i| _ = self.attempts.orderedRemove(i);
    if (started) self.attempts.append(a, id) catch {};
}

pub fn tracker(self: *Boards, handle: *c.rc_client_t) ?Notice {
    while (self.attempts.getLastOrNull()) |id| {
        const board = c.rc_client_get_leaderboard_info(handle, id);
        if (board != null and board.*.state == c.RC_CLIENT_LEADERBOARD_STATE_TRACKING and board.*.tracker_value != null) {
            var notice: Notice = .{ .kind = .status };
            Notice.label(&notice.title, std.mem.span(board.*.title));
            Notice.label(&notice.detail, std.mem.span(board.*.tracker_value));
            return notice;
        }
        _ = self.attempts.pop();
    }
    return null;
}

pub fn record(self: *Boards, handle: *c.rc_client_t, event: c.rc_client_event_t) Notice {
    const result = event.leaderboard_scoreboard.*;
    self.last = .{ .id = result.leaderboard_id, .score = result.submitted_score, .best = result.best_score, .rank = result.new_rank, .total = result.num_entries };
    if (self.selected == result.leaderboard_id) self.fetch(handle, self.selected, self.near);
    var notice: Notice = .{ .kind = .status };
    var buf: [80]u8 = undefined;
    Notice.label(&notice.title, std.mem.span(event.leaderboard.*.title));
    Notice.label(&notice.detail, std.fmt.bufPrint(&buf, "{s}  Rank {d}/{d}", .{ std.mem.sliceTo(&result.submitted_score, 0), result.new_rank, result.num_entries }) catch unreachable);
    return notice;
}

pub fn markup(self: *Boards, handle: *c.rc_client_t, w: *std.Io.Writer) !void {
    const list = c.rc_client_create_leaderboard_list(handle, c.RC_CLIENT_LEADERBOARD_LIST_GROUPING_TRACKING);
    if (list == null) return;
    defer c.rc_client_destroy_leaderboard_list(list);
    for (0..list.*.num_buckets) |i| {
        const bucket = list.*.buckets[i];
        if (bucket.num_leaderboards == 0) continue;
        try w.writeAll("<section class=boards><h2>");
        const label = std.mem.span(bucket.label);
        try escaped(w, if (std.mem.eql(u8, label, "Inactive")) "Leaderboards" else label);
        try w.writeAll("</h2>");
        for (0..bucket.num_leaderboards) |j| {
            const board = bucket.leaderboards[j].*;
            try w.print("<article id='b{d}' data-board='{d}'><b>", .{ board.id, board.id });
            try escaped(w, std.mem.span(board.title));
            try w.writeAll("</b><p>");
            if (board.description != null) try escaped(w, std.mem.span(board.description));
            try w.writeAll("</p><p class=score>");
            if (board.state == c.RC_CLIENT_LEADERBOARD_STATE_TRACKING and board.tracker_value != null) {
                try w.writeAll("Live · ");
                try escaped(w, std.mem.span(board.tracker_value));
            } else if (board.state == c.RC_CLIENT_LEADERBOARD_STATE_DISABLED) {
                try w.writeAll("Unsupported");
            } else try w.writeAll(if (board.lower_is_better != 0) "Lower is better" else "Higher is better");
            try w.writeAll("</p>");
            if (self.last) |last| if (last.id == board.id) {
                try w.writeAll("<p>Last ");
                try escaped(w, std.mem.sliceTo(&last.score, 0));
                try w.writeAll(" · Best ");
                try escaped(w, std.mem.sliceTo(&last.best, 0));
                try w.print(" · Rank {d}/{d}</p>", .{ last.rank, last.total });
            };
            const open = self.selected == board.id;
            try w.print("<button data-view=top aria-pressed='{}'>Top 10</button><button data-view=near aria-pressed='{}'>Near me</button>", .{ open and !self.near, open and self.near });
            if (open) try self.table(w);
            try w.writeAll("</article>");
        }
        try w.writeAll("</section>");
    }
}

fn table(self: *Boards, w: *std.Io.Writer) !void {
    if (self.pending != null) return w.writeAll("<p>Loading scores…</p>");
    if (self.scores == null) return w.writeAll("<p>Couldn’t load scores. Select a view to retry.</p>");
    const list = self.scores.*;
    if (list.num_entries == 0) return w.writeAll("<p>No scores yet.</p>");
    if (self.near and list.user_index < 0) try w.writeAll("<p>You haven’t ranked yet.</p>");
    try w.writeAll("<table><thead><tr><th>Rank</th><th>Player</th><th>Score</th></tr></thead><tbody>");
    for (0..list.num_entries) |i| {
        const entry = list.entries[i];
        try w.print("<tr data-me='{}'><td>{d}</td><td>", .{ list.user_index == @as(i32, @intCast(i)), entry.rank });
        try escaped(w, std.mem.span(entry.user));
        try w.writeAll("</td><td>");
        try escaped(w, std.mem.sliceTo(&entry.display, 0));
        try w.writeAll("</td></tr>");
    }
    try w.writeAll("</tbody></table>");
}
