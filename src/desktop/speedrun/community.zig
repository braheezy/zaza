//! Public Speedrun.com browsing. All HTTP requests run in a background job;
//! the UI owns an immutable, per-cartridge cache of the last successful view.
const std = @import("std");
const Profiles = @import("profiles.zig");
const Community = @This();
const Allocator = std.mem.Allocator;
const a = std.heap.page_allocator;
const base = "https://www.speedrun.com/api/v1/";
const limit = 8 * 1024 * 1024;
const page_size = 20;
const top = 10;

const Game = struct {
    id: []const u8,
    name: []const u8,
    link: []const u8,
    year: ?i64 = null,
    platforms: []const []const u8 = &.{},
    emulators_allowed: ?bool = null,
    default_time: []const u8 = "",
};
const Category = struct {
    id: []const u8,
    name: []const u8,
    link: []const u8,
    rules: []const u8,
    per_level: bool,
    miscellaneous: bool,
};
const Level = struct { id: []const u8, name: []const u8, rules: []const u8 };
const Choice = struct { id: []const u8, label: []const u8, rules: []const u8 };
const Variable = struct { id: []const u8, name: []const u8, choices: []const Choice, mandatory: bool = false, user_defined: bool = false };
const Filter = struct { id: []const u8, value: []const u8 };
const Record = struct { place: u32, players: []const u8, seconds: f64, link: []const u8 };
const Board = struct {
    link: []const u8,
    timing: []const u8,
    records: []const Record = &.{},
    variables: []const Variable = &.{},
};
const State = struct {
    query: []const u8 = "",
    searched: bool = false,
    matches: []const Game = &.{},
    game: ?Game = null,
    categories: []const Category = &.{},
    levels: []const Level = &.{},
    category: ?Category = null,
    level: ?Level = null,
    filters: []const Filter = &.{},
    board: ?Board = null,
    fetched_at: ?i64 = null,
};

pub const Action = enum { community_search, community_game, community_category, community_level, community_filter, community_refresh, community_profile };
pub const Request = struct { action: Action, text: []const u8 = "", value: []const u8 = "", link: ?Profiles.Link = null };

cache_path: ?[]u8 = null,
suggested: []u8 = &.{},
parsed: ?std.json.Parsed(State) = null,
job: ?*Job = null,
future: ?std.Io.Future(void) = null,
deadline: i96 = 0,
retry_at: i96 = 0,
revision: u64 = 0,
status: []const u8 = "",

fn suggestedTitle(title: []const u8) []const u8 {
    var name = title;
    for ([_][]const u8{ "Zaza - ", "Zaza — " }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) name = name[prefix.len..];
    }
    if (std.mem.indexOf(u8, name, " · ")) |end| name = name[0..end];
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(name), ".gba")) name = name[0 .. name.len - 4];
    if (std.mem.indexOf(u8, name, " (")) |end| name = name[0..end];
    return std.mem.trim(u8, name, " \t");
}

pub fn init(self: *Community, io: std.Io, root: []const u8, rom: [32]u8, title: []const u8) !void {
    if (self.cache_path != null) return;
    const path = try std.fmt.allocPrint(a, "{s}/Speedruns/{x}.community.json", .{ root, &rom });
    errdefer a.free(path);
    const suggestion = try a.dupe(u8, suggestedTitle(title));
    self.* = .{ .cache_path = path, .suggested = suggestion };
    if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(limit))) |bytes| {
        defer a.free(bytes);
        self.parsed = std.json.parseFromSlice(State, a, bytes, .{ .allocate = .alloc_always }) catch {
            self.status = "Could not read the saved community results. Search again to refresh.";
            return;
        };
    } else |err| {
        if (err != error.FileNotFound) self.status = "Could not read the saved community results.";
    }
}

fn view(self: *const Community) State {
    return if (self.parsed) |data| data.value else .{ .query = self.suggested };
}

pub fn deinit(self: *Community, io: std.Io) void {
    if (self.future) |*future| future.cancel(io);
    if (self.job) |job| job.destroy();
    if (self.parsed) |data| data.deinit();
    if (self.cache_path) |path| a.free(path);
    if (self.suggested.len != 0) a.free(self.suggested);
    self.* = .{};
}

pub fn snapshot(self: *const Community, allocator: Allocator) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .view = self.view(),
        .busy = self.job != null,
        .status = self.status,
    }, .{});
}

pub fn selection(self: *const Community, allocator: Allocator) !Profiles.Link {
    const state = self.view();
    const game = state.game orelse return error.InvalidCommunitySelection;
    const category = state.category orelse return error.InvalidCommunitySelection;
    const board = state.board orelse return error.InvalidCommunitySelection;
    if (category.per_level and state.level == null) return error.InvalidCommunitySelection;
    const filters = try allocator.alloc(Profiles.Filter, state.filters.len);
    for (state.filters, filters) |filter, *result| {
        const variable = findById(Variable, board.variables, filter.id) orelse return error.InvalidCommunitySelection;
        const choice = findById(Choice, variable.choices, filter.value) orelse return error.InvalidCommunitySelection;
        result.* = .{ .id = filter.id, .value = filter.value, .name = variable.name, .label = choice.label };
    }
    return .{
        .game_id = game.id,
        .game_name = game.name,
        .category_id = category.id,
        .category_name = category.name,
        .level_id = if (state.level) |level| level.id else null,
        .level_name = if (state.level) |level| level.name else null,
        .filters = filters,
        .timing = board.timing,
    };
}

pub fn website(self: *const Community) ![]const u8 {
    const state = self.view();
    const link = if (state.board) |board| board.link else if (state.category) |category| category.link else if (state.game) |game| game.link else return error.NoCommunityGame;
    if (!validLink(link)) return error.InvalidCommunityLink;
    return link;
}

pub fn start(self: *Community, io: std.Io, request: Request) !void {
    if (self.cache_path == null) return error.CommunityUnavailable;
    if (self.job != null) return error.CommunityRequestInProgress;
    const now = std.Io.Clock.awake.now(io).nanoseconds;
    if (now < self.retry_at) return error.CommunityRateLimited;
    if (request.text.len > 256 or request.value.len > 256) return error.InvalidCommunitySelection;
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const request_text = try a.dupe(u8, request.text);
    errdefer a.free(request_text);
    const value = try a.dupe(u8, request.value);
    errdefer a.free(value);
    const link = if (request.link) |selected_link| link: {
        const bytes = try std.json.Stringify.valueAlloc(a, selected_link, .{});
        defer a.free(bytes);
        break :link try std.json.parseFromSlice(Profiles.Link, a, bytes, .{ .allocate = .alloc_always });
    } else null;
    errdefer if (link) |parsed| parsed.deinit();
    job.* = .{ .state = self.view(), .action = request.action, .text = request_text, .value = value, .link = link };
    self.future = try io.concurrent(Job.run, .{ job, io });
    self.job = job;
    self.deadline = now + 20 * std.time.ns_per_s;
    self.status = "";
    self.revision +%= 1;
}

pub fn poll(self: *Community, io: std.Io, now: i96) void {
    const job = self.job orelse return;
    if (!job.done.load(.acquire) and now < self.deadline) return;
    const timed_out = !job.done.load(.acquire);
    if (timed_out) self.future.?.cancel(io) else self.future.?.await(io);
    self.future = null;
    self.job = null;
    defer job.destroy();
    self.revision +%= 1;
    if (timed_out) {
        self.status = "Speedrun.com request timed out. Try again.";
        return;
    }
    if (job.failure) |err| {
        self.status = switch (err) {
            error.CommunityRateLimited => "Speedrun.com rate limit reached. Try again in a minute.",
            error.CommunityForbidden => "Speedrun.com declined this request.",
            error.InvalidCommunitySelection => "Choose a game, category, or value from the list.",
            error.CommunityNotFound => "This leaderboard is unavailable. Choose another category or level.",
            else => "Could not load Speedrun.com data. Try again.",
        };
        if (err == error.CommunityRateLimited) self.retry_at = now + 60 * std.time.ns_per_s;
        return;
    }
    const bytes = job.result orelse return;
    const parsed = std.json.parseFromSlice(State, a, bytes, .{ .allocate = .alloc_always }) catch {
        self.status = "Could not read the community results.";
        return;
    };
    if (self.parsed) |old| old.deinit();
    self.parsed = parsed;
    self.store(io, bytes) catch {
        self.status = "Could not save the community results for offline use.";
    };
}

fn store(self: *const Community, io: std.Io, bytes: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, self.cache_path.?, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

const Job = struct {
    state: State,
    action: Action,
    text: []u8,
    value: []u8,
    link: ?std.json.Parsed(Profiles.Link),
    result: ?[]u8 = null,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn destroy(self: *Job) void {
        if (self.result) |bytes| a.free(bytes);
        a.free(self.text);
        a.free(self.value);
        if (self.link) |parsed| parsed.deinit();
        a.destroy(self);
    }

    fn run(self: *Job, io: std.Io) void {
        defer self.done.store(true, .release);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var client: Client = .{ .http = .{ .allocator = a, .io = io } };
        defer client.http.deinit();
        const next = perform(arena.allocator(), self.state, .{ .action = self.action, .text = self.text, .value = self.value, .link = if (self.link) |parsed| parsed.value else null }, &client, std.Io.Clock.real.now(io).toSeconds()) catch |err| {
            self.failure = err;
            return;
        };
        const bytes = std.json.Stringify.valueAlloc(a, next, .{}) catch |err| {
            self.failure = err;
            return;
        };
        if (bytes.len > limit) {
            a.free(bytes);
            self.failure = error.StreamTooLong;
            return;
        }
        self.result = bytes;
    }
};

pub const Client = struct {
    http: std.http.Client,

    pub fn fetch(self: *Client, allocator: Allocator, path: []const u8) !std.json.Value {
        const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, path });
        const bytes = try a.alloc(u8, limit);
        defer a.free(bytes);
        var writer: std.Io.Writer = .fixed(bytes);
        const response = try self.http.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .redirect_behavior = .unhandled,
            .response_writer = &writer,
            .headers = .{ .user_agent = .{ .override = "Zaza desktop speedrun client" } },
        });
        if (@intFromEnum(response.status) == 420) return error.CommunityRateLimited;
        switch (response.status) {
            .ok => {},
            .too_many_requests => return error.CommunityRateLimited,
            .forbidden, .unauthorized => return error.CommunityForbidden,
            .not_found => return error.CommunityNotFound,
            else => return error.CommunityRequestFailed,
        }
        return std.json.parseFromSliceLeaky(std.json.Value, allocator, writer.buffered(), .{ .allocate = .alloc_always });
    }
};

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

pub fn validLink(link: []const u8) bool {
    return std.mem.startsWith(u8, link, "https://www.speedrun.com/") or std.mem.startsWith(u8, link, "https://speedrun.com/");
}

fn field(value: std.json.Value, key: []const u8) std.json.Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn text(value: std.json.Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn str(value: std.json.Value, key: []const u8) []const u8 {
    return text(field(value, key));
}

fn array(value: std.json.Value) []const std.json.Value {
    return if (value == .array) value.array.items else &.{};
}

fn requiredArray(value: std.json.Value) ![]const std.json.Value {
    return if (value == .array) value.array.items else error.InvalidCommunityResponse;
}

fn boolean(value: std.json.Value) ?bool {
    return if (value == .bool) value.bool else null;
}

fn integer(value: std.json.Value) ?i64 {
    return if (value == .integer) value.integer else null;
}

fn number(value: std.json.Value) ?f64 {
    const n: f64 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return null,
    };
    return if (std.math.isFinite(n) and n >= 0) n else null;
}

fn gameFrom(allocator: Allocator, item: std.json.Value) !Game {
    const id = str(item, "id");
    const name = str(field(item, "names"), "international");
    if (!validId(id) or name.len == 0) return error.InvalidCommunityResponse;
    const platforms = array(field(field(item, "platforms"), "data"));
    var names: std.ArrayList([]const u8) = .empty;
    for (platforms) |platform| {
        const label = str(platform, "name");
        if (label.len != 0) try names.append(allocator, label);
    }
    const ruleset = field(item, "ruleset");
    return .{
        .id = id,
        .name = name,
        .link = str(item, "weblink"),
        .year = integer(field(item, "released")),
        .platforms = names.items,
        .emulators_allowed = boolean(field(ruleset, "emulators-allowed")),
        .default_time = str(ruleset, "default-time"),
    };
}

fn matchesFrom(allocator: Allocator, data: std.json.Value) ![]const Game {
    const items = try requiredArray(data);
    var results: std.ArrayList(Game) = .empty;
    for (items[0..@min(page_size, items.len)]) |item| {
        const game = gameFrom(allocator, item) catch |err| switch (err) {
            error.InvalidCommunityResponse => continue,
            else => return err,
        };
        try results.append(allocator, game);
    }
    return results.items;
}

fn categoryFrom(item: std.json.Value) !Category {
    const id = str(item, "id");
    const name = str(item, "name");
    const kind = str(item, "type");
    if (!validId(id) or name.len == 0 or !(std.mem.eql(u8, kind, "per-game") or std.mem.eql(u8, kind, "per-level"))) return error.InvalidCommunityResponse;
    return .{ .id = id, .name = name, .link = str(item, "weblink"), .rules = str(item, "rules"), .per_level = std.mem.eql(u8, kind, "per-level"), .miscellaneous = boolean(field(item, "miscellaneous")) orelse false };
}

fn detailsFrom(allocator: Allocator, next: *State, item: std.json.Value) !void {
    next.game = try gameFrom(allocator, item);
    const categories = try requiredArray(field(field(item, "categories"), "data"));
    var cats: std.ArrayList(Category) = .empty;
    for (categories) |category| {
        const result = categoryFrom(category) catch continue;
        try cats.append(allocator, result);
    }
    next.categories = cats.items;
    var levels: std.ArrayList(Level) = .empty;
    for (array(field(field(item, "levels"), "data"))) |level| {
        const id = str(level, "id");
        const name = str(level, "name");
        if (validId(id) and name.len != 0) try levels.append(allocator, .{ .id = id, .name = name, .rules = str(level, "rules") });
    }
    next.levels = levels.items;
    next.category = null;
    next.level = null;
    next.filters = &.{};
    next.board = null;
    next.fetched_at = null;
}

fn playersFrom(allocator: Allocator, players: []const std.json.Value, names: []const std.json.Value) ![]const u8 {
    var joined: std.Io.Writer.Allocating = .init(allocator);
    for (players) |player| {
        var name = str(player, "name");
        const id = str(player, "id");
        if (name.len == 0 and id.len != 0) {
            for (names) |candidate| {
                if (std.mem.eql(u8, str(candidate, "id"), id)) {
                    name = str(field(candidate, "names"), "international");
                    break;
                }
            }
        }
        if (name.len == 0) name = "Unknown runner";
        if (joined.written().len != 0) try joined.writer.writeAll(", ");
        try joined.writer.writeAll(name);
    }
    return if (joined.written().len == 0) "Unknown runner" else joined.written();
}

fn boardFrom(allocator: Allocator, item: std.json.Value) !Board {
    const timing = str(item, "timing");
    // The API returns the actual sorting timing, which need not be RTA.
    if (!std.mem.eql(u8, timing, "realtime") and !std.mem.eql(u8, timing, "realtime_noloads") and !std.mem.eql(u8, timing, "ingame")) return error.InvalidCommunityResponse;
    const timing_key = try std.fmt.allocPrint(allocator, "{s}_t", .{timing});
    const names = array(field(field(item, "players"), "data"));
    const runs = try requiredArray(field(item, "runs"));
    var records: std.ArrayList(Record) = .empty;
    for (runs[0..@min(runs.len, top * 2)]) |row| {
        const place = integer(field(row, "place")) orelse continue;
        if (place < 1 or place > std.math.maxInt(u32)) continue;
        const run = field(row, "run");
        const seconds = number(field(field(run, "times"), timing_key)) orelse continue;
        try records.append(allocator, .{ .place = @intCast(place), .players = try playersFrom(allocator, array(field(run, "players")), names), .seconds = seconds, .link = str(run, "weblink") });
    }
    var variables: std.ArrayList(Variable) = .empty;
    for (array(field(field(item, "variables"), "data"))) |variable| {
        const id = str(variable, "id");
        const name = str(variable, "name");
        const values = field(field(variable, "values"), "values");
        if (!validId(id) or name.len == 0) continue;
        const mandatory = boolean(field(variable, "mandatory")) orelse false;
        const user_defined = boolean(field(variable, "user-defined")) orelse false;
        var choices: std.ArrayList(Choice) = .empty;
        if (values == .object) {
            var it = values.object.iterator();
            while (it.next()) |entry| {
                const label = str(entry.value_ptr.*, "label");
                if (validId(entry.key_ptr.*) and label.len != 0) try choices.append(allocator, .{ .id = entry.key_ptr.*, .label = label, .rules = str(entry.value_ptr.*, "rules") });
            }
        }
        if (choices.items.len != 0 or mandatory or user_defined) try variables.append(allocator, .{ .id = id, .name = name, .choices = choices.items, .mandatory = mandatory, .user_defined = user_defined });
    }
    return .{ .link = str(item, "weblink"), .timing = timing, .records = records.items, .variables = variables.items };
}

fn findById(comptime T: type, items: []const T, id: []const u8) ?T {
    if (!validId(id)) return null;
    for (items) |item| if (std.mem.eql(u8, item.id, id)) return item;
    return null;
}

fn boardPath(allocator: Allocator, state: State) ![]const u8 {
    const game = state.game orelse return error.InvalidCommunitySelection;
    const category = state.category orelse return error.InvalidCommunitySelection;
    if (!validId(game.id) or !validId(category.id)) return error.InvalidCommunitySelection;
    var path: std.Io.Writer.Allocating = .init(allocator);
    if (category.per_level) {
        const level = state.level orelse return error.InvalidCommunitySelection;
        if (!validId(level.id)) return error.InvalidCommunitySelection;
        try path.writer.print("leaderboards/{s}/level/{s}/{s}", .{ game.id, level.id, category.id });
    } else try path.writer.print("leaderboards/{s}/category/{s}", .{ game.id, category.id });
    try path.writer.print("?top={d}&embed=players,variables", .{top});
    for (state.filters) |filter| {
        if (!validId(filter.id) or !validId(filter.value)) return error.InvalidCommunitySelection;
        try path.writer.print("&var-{s}={s}", .{ filter.id, filter.value });
    }
    return path.written();
}

fn updateBoard(allocator: Allocator, state: *State, client: anytype, now: i64) !void {
    const response = try client.fetch(allocator, try boardPath(allocator, state.*));
    state.board = try boardFrom(allocator, field(response, "data"));
    state.fetched_at = now;
}

fn matchesLink(state: State, link: Profiles.Link) bool {
    const game = state.game orelse return false;
    const category = state.category orelse return false;
    if (state.board == null or !std.mem.eql(u8, game.id, link.game_id) or !std.mem.eql(u8, category.id, link.category_id)) return false;
    const level_id = if (state.level) |level| level.id else "";
    if (!std.mem.eql(u8, level_id, link.level_id orelse "") or state.filters.len != link.filters.len) return false;
    for (link.filters) |filter| {
        const selected = findById(Filter, state.filters, filter.id) orelse return false;
        if (!std.mem.eql(u8, selected.value, filter.value)) return false;
    }
    return true;
}

fn perform(allocator: Allocator, old: State, request: Request, client: anytype, now: i64) !State {
    var next = old;
    switch (request.action) {
        .community_search => {
            const query = std.mem.trim(u8, request.text, " \t\r\n");
            if (query.len == 0 or query.len > 256) return error.InvalidCommunitySelection;
            const component = std.Uri.Component{ .raw = query };
            const path = try std.fmt.allocPrint(allocator, "games?name={f}&max={d}&embed=platforms", .{ std.fmt.alt(component, .formatEscaped), page_size });
            const response = try client.fetch(allocator, path);
            next.query = query;
            next.searched = true;
            next.matches = try matchesFrom(allocator, field(response, "data"));
        },
        .community_game => {
            const game = findById(Game, old.matches, request.text) orelse return error.InvalidCommunitySelection;
            const path = try std.fmt.allocPrint(allocator, "games/{s}?embed=categories,levels,platforms", .{game.id});
            const response = try client.fetch(allocator, path);
            try detailsFrom(allocator, &next, field(response, "data"));
            if (!std.mem.eql(u8, next.game.?.id, game.id)) return error.InvalidCommunityResponse;
        },
        .community_category => {
            if (old.game == null) return error.InvalidCommunitySelection;
            next.category = findById(Category, old.categories, request.text) orelse return error.InvalidCommunitySelection;
            next.level = null;
            next.filters = &.{};
            next.board = null;
            next.fetched_at = null;
            if (!next.category.?.per_level) try updateBoard(allocator, &next, client, now);
        },
        .community_level => {
            const category = old.category orelse return error.InvalidCommunitySelection;
            if (!category.per_level) return error.InvalidCommunitySelection;
            next.level = findById(Level, old.levels, request.text) orelse return error.InvalidCommunitySelection;
            next.filters = &.{};
            try updateBoard(allocator, &next, client, now);
        },
        .community_filter => {
            const board = old.board orelse return error.InvalidCommunitySelection;
            const variable = findById(Variable, board.variables, request.text) orelse return error.InvalidCommunitySelection;
            if (request.value.len != 0 and findById(Choice, variable.choices, request.value) == null) return error.InvalidCommunitySelection;
            var filters: std.ArrayList(Filter) = .empty;
            for (old.filters) |filter| if (!std.mem.eql(u8, filter.id, variable.id)) try filters.append(allocator, filter);
            if (request.value.len != 0) try filters.append(allocator, .{ .id = variable.id, .value = request.value });
            next.filters = filters.items;
            try updateBoard(allocator, &next, client, now);
        },
        .community_refresh => try updateBoard(allocator, &next, client, now),
        .community_profile => {
            const link = request.link orelse return error.InvalidCommunitySelection;
            if (!validId(link.game_id) or !validId(link.category_id)) return error.InvalidCommunitySelection;
            if (matchesLink(old, link)) return old;
            const path = try std.fmt.allocPrint(allocator, "games/{s}?embed=categories,levels,platforms", .{link.game_id});
            const response = try client.fetch(allocator, path);
            try detailsFrom(allocator, &next, field(response, "data"));
            if (!std.mem.eql(u8, next.game.?.id, link.game_id)) return error.InvalidCommunityResponse;
            const matches = try allocator.alloc(Game, 1);
            matches[0] = next.game.?;
            next.matches = matches;
            next.query = next.game.?.name;
            next.searched = true;
            next.category = findById(Category, next.categories, link.category_id) orelse return error.InvalidCommunitySelection;
            if (next.category.?.per_level) next.level = findById(Level, next.levels, link.level_id orelse return error.InvalidCommunitySelection) orelse return error.InvalidCommunitySelection;
            const filters = try allocator.alloc(Filter, link.filters.len);
            for (link.filters, filters) |filter, *result| result.* = .{ .id = filter.id, .value = filter.value };
            next.filters = filters;
            try updateBoard(allocator, &next, client, now);
        },
    }
    return next;
}

// Recorded-shape responses use synthetic game and runner data so tests are
// deterministic and exercise the same request and normalization path offline.
const search_response =
    \\{"data":[{"id":"game123","names":{"international":"Test & Game"},"weblink":"https://www.speedrun.com/test","released":2004,
    \\"platforms":{"data":[{"name":"Game Boy Advance"}]},"ruleset":{"emulators-allowed":true,"default-time":"ingame"}}]}
;
const game_response =
    \\{"data":{"id":"game123","names":{"international":"Test & Game"},"weblink":"https://www.speedrun.com/test",
    \\"ruleset":{"emulators-allowed":true,"default-time":"ingame"},"platforms":{"data":[{"name":"Game Boy Advance"}]},
    \\"categories":{"data":[{"id":"cat1","name":"Any%","type":"per-game","rules":"Finish the game","weblink":"https://www.speedrun.com/test#any"},
    \\{"id":"cat2","name":"Individual stage","type":"per-level","miscellaneous":true,"rules":"Stage rules","weblink":"https://www.speedrun.com/test"}]},
    \\"levels":{"data":[{"id":"level1","name":"First stage","rules":"Level rules"}]}}}
;
const board_response =
    \\{"data":{"weblink":"https://www.speedrun.com/test#any","timing":"ingame",
    \\"runs":[{"place":1,"run":{"weblink":"https://www.speedrun.com/test/runs/run1","times":{"primary_t":99,"ingame_t":80.5},"players":[{"rel":"user","id":"user1"},{"rel":"guest","name":"Guest runner"}]}}],
    \\"players":{"data":[{"id":"user1","names":{"international":"Test runner"}}]},
    \\"variables":{"data":[{"id":"var1","name":"Difficulty","values":{"values":{"hard":{"label":"Hard","rules":"Hard mode rules"},"easy":{"label":"Easy"}}}}]}}}
;
const empty_board_response =
    \\{"data":{"weblink":"https://www.speedrun.com/test","timing":"realtime","runs":[],"players":{"data":[]},"variables":{"data":[]}}}
;

test "Speedrun.com discovery searches, selects categories and levels, filters and remembers results" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const Exchange = struct { path: []const u8, response: []const u8 };
    const exchanges = [_]Exchange{
        .{ .path = "games?name=Test%20%26%20Game&max=20&embed=platforms", .response = search_response },
        .{ .path = "games/game123?embed=categories,levels,platforms", .response = game_response },
        .{ .path = "leaderboards/game123/category/cat1?top=10&embed=players,variables", .response = board_response },
        .{ .path = "leaderboards/game123/category/cat1?top=10&embed=players,variables&var-var1=hard", .response = board_response },
        .{ .path = "leaderboards/game123/category/cat1?top=10&embed=players,variables", .response = board_response },
        .{ .path = "leaderboards/game123/level/level1/cat2?top=10&embed=players,variables", .response = empty_board_response },
        .{ .path = "games?name=Missing&max=20&embed=platforms", .response = "{\"data\":[]}" },
        .{ .path = "games/game123?embed=categories,levels,platforms", .response = game_response },
        .{ .path = "leaderboards/game123/category/cat1?top=10&embed=players,variables&var-var1=hard", .response = board_response },
    };
    const Mock = struct {
        index: usize = 0,
        fn fetch(self: *@This(), alloc: Allocator, path: []const u8) !std.json.Value {
            const exchange = exchanges[self.index];
            self.index += 1;
            try std.testing.expectEqualStrings(exchange.path, path);
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, exchange.response, .{});
        }
    };
    var mock: Mock = .{};
    var state = try perform(scratch, .{}, .{ .action = .community_search, .text = "Test & Game" }, &mock, 100);
    try std.testing.expectEqual(@as(usize, 1), state.matches.len);
    try std.testing.expect(state.game == null); // Confirmation comes from the player.
    try std.testing.expectEqualStrings("Game Boy Advance", state.matches[0].platforms[0]);
    state = try perform(scratch, state, .{ .action = .community_game, .text = "game123" }, &mock, 101);
    try std.testing.expectEqual(@as(usize, 2), state.categories.len);
    state = try perform(scratch, state, .{ .action = .community_category, .text = "cat1" }, &mock, 102);
    try std.testing.expectEqualStrings("Finish the game", state.category.?.rules);
    try std.testing.expectEqualStrings("ingame", state.board.?.timing);
    try std.testing.expectEqual(@as(f64, 80.5), state.board.?.records[0].seconds);
    try std.testing.expectEqualStrings("Test runner, Guest runner", state.board.?.records[0].players);
    try std.testing.expectError(error.InvalidCommunitySelection, perform(scratch, state, .{ .action = .community_filter, .text = "var1", .value = "invalid" }, &mock, 103));
    state = try perform(scratch, state, .{ .action = .community_filter, .text = "var1", .value = "hard" }, &mock, 104);
    try std.testing.expectEqualStrings("hard", state.filters[0].value);
    state = try perform(scratch, state, .{ .action = .community_filter, .text = "var1" }, &mock, 105);
    try std.testing.expectEqual(@as(usize, 0), state.filters.len);
    state = try perform(scratch, state, .{ .action = .community_category, .text = "cat2" }, &mock, 106);
    try std.testing.expect(state.board == null);
    try std.testing.expect(state.level == null);
    state = try perform(scratch, state, .{ .action = .community_level, .text = "level1" }, &mock, 107);
    try std.testing.expectEqualStrings("Level rules", state.level.?.rules);
    try std.testing.expectEqual(@as(usize, 0), state.board.?.records.len);
    state = try perform(scratch, state, .{ .action = .community_search, .text = "Missing" }, &mock, 108);
    try std.testing.expect(state.searched and state.matches.len == 0);
    try std.testing.expectEqualStrings("game123", state.game.?.id);
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Speedruns");
    const root = try tmp.dir.realPathFileAlloc(io, ".", scratch);
    const bytes = try std.json.Stringify.valueAlloc(scratch, state, .{});
    const hash: [32]u8 = @splat(1);
    var community: Community = .{};
    try community.init(io, root, hash, "Zaza - Test (USA).gba");
    try std.testing.expectEqualStrings("Test", community.view().query);
    try community.store(io, bytes);
    community.deinit(io);
    try community.init(io, root, hash, "Test");
    defer community.deinit(io);
    try std.testing.expectEqualStrings("cat2", community.view().category.?.id);
    try std.testing.expectEqualStrings("level1", community.view().level.?.id);
    try std.testing.expectEqual(@as(?i64, 107), community.view().fetched_at);
    try std.testing.expectEqualStrings("https://www.speedrun.com/test", try community.website());
    const linked = try community.selection(scratch);
    try std.testing.expectEqualStrings("level1", linked.level_id.?);
    try std.testing.expectEqualStrings("cat2", linked.category_id);
    try std.testing.expect(matchesLink(community.view(), linked));
    const cached = try perform(scratch, community.view(), .{ .action = .community_profile, .link = linked }, &mock, 109);
    try std.testing.expectEqual(@as(?i64, 107), cached.fetched_at);
    const another: Profiles.Link = .{
        .game_id = "game123",
        .game_name = "Test & Game",
        .category_id = "cat1",
        .category_name = "Any%",
        .timing = "ingame",
        .filters = &.{.{ .id = "var1", .value = "hard", .name = "Difficulty", .label = "Hard" }},
    };
    const restored = try perform(scratch, cached, .{ .action = .community_profile, .link = another }, &mock, 110);
    try std.testing.expect(matchesLink(restored, another));
    try std.testing.expectEqualStrings("hard", restored.filters[0].value);
    try std.testing.expectEqual(exchanges.len, mock.index);

    try std.testing.expect(!validLink("https://www.speedrun.com.evil.invalid/test"));
    try std.testing.expect(!validId("../../other"));
}

pub const PersonalBest = struct { seconds: f64, link: []const u8, date: []const u8 };
pub const Option = struct { id: []const u8, name: []const u8 };
pub const ReviewMetadata = struct {
    website: []const u8,
    rules: []const u8,
    level_rules: []const u8,
    emulators_allowed: ?bool,
    require_video: bool,
    run_times: []const []const u8,
    platforms: []const Option,
    regions: []const Option,
    variables: []const Variable,
};

fn validateLink(link: Profiles.Link) !void {
    if (!validId(link.game_id) or !validId(link.category_id)) return error.InvalidCommunitySelection;
    if (link.level_id) |id| if (!validId(id)) return error.InvalidCommunitySelection;
    if (!std.mem.eql(u8, link.timing, "realtime") and !std.mem.eql(u8, link.timing, "realtime_noloads") and !std.mem.eql(u8, link.timing, "ingame")) return error.InvalidCommunitySelection;
    for (link.filters) |filter| if (!validId(filter.id) or !validId(filter.value)) return error.InvalidCommunitySelection;
}

pub fn personalBest(allocator: Allocator, client: anytype, user: []const u8, link: Profiles.Link) !?PersonalBest {
    try validateLink(link);
    if (!validId(user)) return error.InvalidCommunitySelection;
    const path = try std.fmt.allocPrint(allocator, "users/{s}/personal-bests?game={s}", .{ user, link.game_id });
    const response = try client.fetch(allocator, path);
    const timing = try std.fmt.allocPrint(allocator, "{s}_t", .{link.timing});
    var best: ?PersonalBest = null;
    for (try requiredArray(field(response, "data"))) |row| {
        const run = field(row, "run");
        if (!std.mem.eql(u8, str(run, "game"), link.game_id) or !std.mem.eql(u8, str(run, "category"), link.category_id) or
            !std.mem.eql(u8, str(run, "level"), link.level_id orelse "") or !std.mem.eql(u8, str(field(run, "status"), "status"), "verified")) continue;
        var matches = true;
        for (link.filters) |filter| {
            if (!std.mem.eql(u8, str(field(run, "values"), filter.id), filter.value)) {
                matches = false;
                break;
            }
        }
        if (!matches) continue;
        var played = false;
        for (array(field(run, "players"))) |player| {
            if (std.mem.eql(u8, str(player, "rel"), "user") and std.mem.eql(u8, str(player, "id"), user)) {
                played = true;
                break;
            }
        }
        if (!played) continue;
        const seconds_value = number(field(field(run, "times"), timing)) orelse continue;
        const url = str(run, "weblink");
        if (!validLink(url)) continue;
        if (best == null or seconds_value < best.?.seconds) best = .{ .seconds = seconds_value, .link = url, .date = str(run, "date") };
    }
    return best;
}

fn optionsFrom(allocator: Allocator, data: std.json.Value) ![]const Option {
    var result: std.ArrayList(Option) = .empty;
    for (try requiredArray(field(data, "data"))) |item| {
        const id = str(item, "id");
        const name = str(item, "name");
        if (validId(id) and name.len != 0) try result.append(allocator, .{ .id = id, .name = name });
    }
    return result.items;
}

pub fn reviewMetadata(allocator: Allocator, client: anytype, link: Profiles.Link) !ReviewMetadata {
    try validateLink(link);
    const path = try std.fmt.allocPrint(allocator, "games/{s}?embed=categories,levels,platforms,regions", .{link.game_id});
    const response = try client.fetch(allocator, path);
    const item = field(response, "data");
    var state: State = .{};
    try detailsFrom(allocator, &state, item);
    if (!std.mem.eql(u8, state.game.?.id, link.game_id)) return error.InvalidCommunityResponse;
    state.category = findById(Category, state.categories, link.category_id) orelse return error.InvalidCommunitySelection;
    if (state.category.?.per_level) state.level = findById(Level, state.levels, link.level_id orelse return error.InvalidCommunitySelection) orelse return error.InvalidCommunitySelection else if (link.level_id != null) return error.InvalidCommunitySelection;
    const filters = try allocator.alloc(Filter, link.filters.len);
    for (link.filters, filters) |filter, *result| result.* = .{ .id = filter.id, .value = filter.value };
    state.filters = filters;
    try updateBoard(allocator, &state, client, 0);
    const board = state.board.?;
    // Check the linked values against the current category metadata before preparing a draft.
    for (link.filters) |filter| {
        const variable = findById(Variable, board.variables, filter.id) orelse return error.InvalidCommunitySelection;
        if (findById(Choice, variable.choices, filter.value) == null) return error.InvalidCommunitySelection;
    }
    var times: std.ArrayList([]const u8) = .empty;
    const ruleset = field(item, "ruleset");
    for (array(field(ruleset, "run-times"))) |value| {
        const timing = text(value);
        if (std.mem.eql(u8, timing, "realtime") or std.mem.eql(u8, timing, "realtime_noloads") or std.mem.eql(u8, timing, "ingame")) try times.append(allocator, timing);
    }
    const website_link = if (validLink(board.link)) board.link else state.game.?.link;
    if (!validLink(website_link)) return error.InvalidCommunityLink;
    return .{
        .website = website_link,
        .rules = state.category.?.rules,
        .level_rules = if (state.level) |level| level.rules else "",
        .emulators_allowed = state.game.?.emulators_allowed,
        .require_video = boolean(field(ruleset, "require-video")) orelse false,
        .run_times = times.items,
        .platforms = try optionsFrom(allocator, field(item, "platforms")),
        .regions = try optionsFrom(allocator, field(item, "regions")),
        .variables = board.variables,
    };
}

test "linked profile personal best matches verified runner, category, level, timing and variables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const Mock = struct {
        fn fetch(_: *@This(), alloc: Allocator, path: []const u8) !std.json.Value {
            try std.testing.expectEqualStrings("users/runner1/personal-bests?game=game123", path);
            return std.json.parseFromSliceLeaky(std.json.Value, alloc,
                \\{"data":[
                \\{"run":{"game":"game123","category":"cat1","level":"level1","status":{"status":"verified"},"players":[{"rel":"user","id":"runner1"}],"values":{"var1":"hard"},"times":{"ingame_t":90,"realtime_t":110},"weblink":"https://www.speedrun.com/runs/first"}},
                \\{"run":{"game":"game123","category":"cat1","level":"level1","status":{"status":"verified"},"players":[{"rel":"user","id":"runner1"}],"values":{"var1":"hard"},"times":{"ingame_t":80,"realtime_t":120},"weblink":"https://www.speedrun.com/runs/best","date":"2026-12-01"}},
                \\{"run":{"game":"game123","category":"cat1","level":"level1","status":{"status":"new"},"players":[{"rel":"user","id":"runner1"}],"values":{"var1":"hard"},"times":{"ingame_t":10},"weblink":"https://www.speedrun.com/runs/unverified"}},
                \\{"run":{"game":"game123","category":"cat1","level":null,"status":{"status":"verified"},"players":[{"rel":"user","id":"runner1"}],"values":{"var1":"hard"},"times":{"ingame_t":20},"weblink":"https://www.speedrun.com/runs/full"}},
                \\{"run":{"game":"game123","category":"cat1","level":"level1","status":{"status":"verified"},"players":[{"rel":"user","id":"runner1"}],"values":{"var1":"easy"},"times":{"ingame_t":30},"weblink":"https://www.speedrun.com/runs/easy"}},
                \\{"run":{"game":"game123","category":"cat1","level":"level1","status":{"status":"verified"},"players":[{"rel":"user","id":"runner2"}],"values":{"var1":"hard"},"times":{"ingame_t":40},"weblink":"https://www.speedrun.com/runs/other"}}
                \\]}
            , .{});
        }
    };
    var mock: Mock = .{};
    var link: Profiles.Link = .{ .game_id = "game123", .game_name = "Test", .category_id = "cat1", .category_name = "IL", .level_id = "level1", .timing = "ingame", .filters = &.{.{ .id = "var1", .value = "hard", .name = "Difficulty", .label = "Hard" }} };
    const best = (try personalBest(scratch, &mock, "runner1", link)).?;
    try std.testing.expectEqual(@as(f64, 80), best.seconds);
    try std.testing.expectEqualStrings("https://www.speedrun.com/runs/best", best.link);
    link.timing = "realtime";
    try std.testing.expectEqual(@as(f64, 110), (try personalBest(scratch, &mock, "runner1", link)).?.seconds);
    link.category_id = "cat2";
    try std.testing.expect(try personalBest(scratch, &mock, "runner1", link) == null);
}

test "linked run review loads platform, region, timing and required variables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Mock = struct {
        fn fetch(_: *@This(), alloc: Allocator, path: []const u8) !std.json.Value {
            if (std.mem.eql(u8, path, "games/game123?embed=categories,levels,platforms,regions")) return std.json.parseFromSliceLeaky(std.json.Value, alloc,
                \\{"data":{"id":"game123","names":{"international":"Test"},"weblink":"https://www.speedrun.com/test","ruleset":{"emulators-allowed":true,"require-video":true,"run-times":["ingame","realtime"],"default-time":"ingame"},"platforms":{"data":[{"id":"gba1","name":"Game Boy Advance"}]},"regions":{"data":[{"id":"usa1","name":"USA"}]},"categories":{"data":[{"id":"cat1","name":"Any%","type":"per-game","rules":"Category rules","weblink":"https://www.speedrun.com/test"}]},"levels":{"data":[]}}}
            , .{});
            try std.testing.expectEqualStrings("leaderboards/game123/category/cat1?top=10&embed=players,variables&var-var1=hard", path);
            return std.json.parseFromSliceLeaky(std.json.Value, alloc,
                \\{"data":{"weblink":"https://www.speedrun.com/test","timing":"ingame","runs":[],"variables":{"data":[{"id":"var1","name":"Difficulty","mandatory":true,"values":{"values":{"hard":{"label":"Hard"}}}},{"id":"var2","name":"Version","mandatory":true,"user-defined":true,"values":{"values":{}}}]}}}
            , .{});
        }
    };
    var mock: Mock = .{};
    const info = try reviewMetadata(arena.allocator(), &mock, .{ .game_id = "game123", .game_name = "Test", .category_id = "cat1", .category_name = "Any%", .timing = "ingame", .filters = &.{.{ .id = "var1", .value = "hard", .name = "Difficulty", .label = "Hard" }} });
    try std.testing.expectEqualStrings("gba1", info.platforms[0].id);
    try std.testing.expectEqualStrings("usa1", info.regions[0].id);
    try std.testing.expect(info.require_video and info.emulators_allowed.?);
    try std.testing.expectEqualStrings("ingame", info.run_times[0]);
    try std.testing.expect(info.variables[0].mandatory and info.variables[1].user_defined);
}
