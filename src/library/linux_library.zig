const std = @import("std");
const gtk = @import("../desktop/windows/gtk.zig");
const Web = @import("../desktop/windows/web_dialog.zig");
const Settings = @import("../desktop/linux_settings.zig");
const Prefs = @import("../desktop/preferences.zig");
const index = @import("library.zig");
const page = @import("library_page.zig");
const Catalog = @import("catalog.zig");
const shelf = @import("shelf.zig");
const action = @import("library_action.zig");
const cover = @import("library_cover.zig");
const Profile = @import("../desktop/linux_backup.zig");
const Sessions = @import("../desktop/linux_sessions.zig");
const Last = @import("../desktop/last_session.zig");
const Source = @import("library_archive.zig").Source;
const Allocator = std.mem.Allocator;
const gba = @import("libzaza");

pub const Game = struct {
    path: []const u8,
    rom: []const u8,
    hash: []const u8,
    sources: []const Source,
    checkpoint: ?Last = null,
    resume_game: bool = false,

    pub fn title(game: Game, a: Allocator) ![:0]const u8 {
        const base = game.sources[0].name();
        return switch (game.sources.len) {
            1 => std.fmt.allocPrintSentinel(a, "Zaza - {s}", .{base}, 0),
            2 => std.fmt.allocPrintSentinel(a, "Zaza - {s} · {s}", .{ base, game.sources[1].name() }, 0),
            else => std.fmt.allocPrintSentinel(a, "Zaza - {s} · {s} (+{d})", .{ base, game.sources[1].name(), game.sources.len - 2 }, 0),
        };
    }
};

fn save(key: []const u8, value: ?[]const u8) !void {
    try Prefs.user.save(&.{.{ .rom = null, .key = key, .value = value }});
}

fn keyFor(a: Allocator, name: []const u8, entry: index.Entry) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}.{s}", .{ name, entry.content_hash });
}

fn source(a: Allocator, folder: []const u8, entry: index.Entry) !Source {
    return .{ .path = try std.fs.path.join(a, &.{ folder, entry.archive_path orelse entry.path }), .member = entry.member };
}

fn launch(a: Allocator, io: std.Io, folder: []const u8, entries: []const index.Entry, base: usize, patches: []const usize) !Game {
    const sources = try a.alloc(Source, patches.len + 1);
    sources[0] = try source(a, folder, entries[base]);
    for (patches, 1..) |i, position| sources[position] = try source(a, folder, entries[i]);
    for (sources) |*item| {
        if (item.member) |member| item.member = try a.dupe(u8, member);
    }
    const primary = if (patches.len > 0) patches[0] else base;
    const game = try load(a, io, sources, try a.dupe(u8, entries[primary].content_hash));
    if (patches.len != 0) try save(try keyFor(a, "base", entries[patches[0]]), entries[base].content_hash);
    return game;
}

fn load(a: Allocator, io: std.Io, sources: []const Source, known_hash: ?[]const u8) !Game {
    var rom: []const u8 = try sources[0].read(io, a, gba.max_rom_size);
    var hash = known_hash;
    for (sources[1..]) |patch| {
        rom = try apply(a, io, rom, patch, &hash);
    }
    try gba.validateRom(rom);
    return .{ .path = sources[sources.len - 1].name(), .rom = rom, .hash = hash orelse index.fingerprint(rom, try a.create([40]u8)), .sources = sources };
}

fn apply(a: Allocator, io: std.Io, rom: []const u8, patch: Source, primary: *?[]const u8) ![]const u8 {
    const data = patch.read(io, std.heap.page_allocator, 64 * 1024 * 1024) catch |err| switch (err) {
        error.StreamTooLong => return error.PatchTooLarge,
        else => return err,
    };
    defer std.heap.page_allocator.free(data);
    if (primary.* == null) primary.* = index.fingerprint(data, try a.create([40]u8));
    return Last.applyPatch(a, rom, data);
}

pub fn patched(a: Allocator, io: std.Io, current: []const u8, sources: []const Source, hash: []const u8, path: []const u8) !Game {
    const patch: Source = .{ .path = path };
    var primary: ?[]const u8 = if (sources.len == 1) null else try a.dupe(u8, hash);
    const image = try apply(a, io, current, patch, &primary);
    try gba.validateRom(image);
    const recipe = try Last.Cartridge.capture(a, io, sources, patch, .{});
    return .{ .path = recipe.sources[sources.len].name(), .rom = image, .hash = primary.?, .sources = recipe.sources };
}

pub fn direct(a: Allocator, io: std.Io, path: []const u8) !Game {
    const rom = try @import("../cartridge/cartridge.zig").loadRom(io, a, path);
    return .{ .path = path, .rom = rom, .hash = index.fingerprint(rom, try a.create([40]u8)), .sources = try a.dupe(Source, &.{.{ .path = path }}) };
}

pub fn openRequest(a: Allocator, io: std.Io, root: []const u8, request: Sessions.Request) !Game {
    return switch (request) {
        .resume_last => (try resumeLast(a, io, root, false)) orelse unreachable,
        .rom => |path| try direct(a, io, path),
    };
}

pub fn resumeLast(a: Allocator, io: std.Io, root: []const u8, automatic: bool) !?Game {
    const checkpoint = Last.read(a, io, root) catch |err| {
        if (automatic and err == error.FileNotFound) return null;
        return err;
    };
    if (automatic and checkpoint.meta.stopped) return null;
    var game = try load(a, io, checkpoint.meta.cartridge.sources, null);
    game.checkpoint = checkpoint;
    return game;
}

const Art = struct {
    root: []const u8,
    web: gtk.Object,
    catalog: Catalog,
    entries: []const index.Entry,
    io: std.Io,
    const Image = struct { data: []const u8, mime: [:0]const u8 };
    fn read(self: Art, a: Allocator, address: []const u8) !Image {
        const catalog_prefix = "zaza-art://catalog/";
        if (std.mem.startsWith(u8, address, catalog_prefix)) {
            const path = address[catalog_prefix.len..];
            if (std.mem.startsWith(u8, path, "labels/") and std.mem.endsWith(u8, path, ".jpg"))
                return .{ .data = try self.catalog.labelBytes(self.io, a, path[7 .. path.len - 4]), .mime = "image/jpeg" };
            return .{ .data = try self.catalog.imageBytes(a, path), .mime = cover.mime(path) orelse "image/png" };
        }
        const prefix = "zaza-art://library/";
        if (!std.mem.startsWith(u8, address, prefix)) return error.InvalidAddress;
        const route = address[prefix.len..];
        const slash = std.mem.indexOfScalar(u8, route, '/') orelse return error.InvalidAddress;
        const row = try std.fmt.parseInt(usize, route[0..slash], 10);
        if (row >= self.entries.len) return error.InvalidAddress;
        const e = self.entries[row];
        const key = route[slash + 1 ..];
        if (e.can_continue and std.mem.eql(u8, key, "session")) {
            const path = try Last.gamePath(a, self.root, e.content_hash, .png);
            return .{ .mime = "image/png", .data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(256 * 1024)) };
        }
        const src: Source = if (std.mem.startsWith(u8, key, "cover-")) blk: {
            const i = try std.fmt.parseInt(usize, key[6..], 10);
            if (i >= e.cover_images.len) return error.MissingArt;
            break :blk e.cover_images[i];
        } else .{ .path = e.overrides.get(std.meta.stringToEnum(index.Face, key) orelse return error.MissingArt) orelse return error.MissingArt };
        return .{ .mime = cover.mime(src.name()) orelse return error.MissingArt, .data = try src.read(self.io, a, cover.max_bytes) };
    }
    // WebKit owns the scheme for the lifetime of its default context.
    var registered = false;
    var current: ?Art = null;
    fn request(req: gtk.Object, _: ?gtk.Object) callconv(.c) void {
        const api = gtk.api;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var image: Image = .{ .data = "", .mime = "image/png" };
        if (current) |art| if (api.webkit_uri_scheme_request_get_web_view(req) == art.web) {
            image = art.read(arena.allocator(), std.mem.span(api.webkit_uri_scheme_request_get_uri(req))) catch image;
        };
        const bytes = api.g_bytes_new(image.data.ptr, image.data.len);
        defer api.g_bytes_unref(bytes);
        const stream = api.g_memory_input_stream_new_from_bytes(bytes);
        defer api.g_object_unref(stream);
        api.webkit_uri_scheme_request_finish(req, stream, @intCast(image.data.len), image.mime.ptr);
    }
};

// A scan owns its arena until the worker finishes. Only the UI thread calls GTK.
const Scan = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror![]index.Entry = undefined,

    fn run(self: *Scan, a: Allocator, io: std.Io, folder: []const u8, root: []const u8) void {
        var cache = index.Cache.open(a, io, root, folder) catch null;
        self.result = index.scan(a, io, folder, &self.cancel, if (cache) |*c| c else null);
        self.done.store(true, .release);
    }

    fn wait(host: *Web.Host, a: Allocator, io: std.Io, folder: []const u8, root: []const u8) !?[]index.Entry {
        var job: Scan = .{};
        const worker = try std.Thread.spawn(.{}, run, .{ &job, a, io, folder, root });
        defer worker.join();
        defer job.cancel.store(true, .release);
        // Show feedback on large folders. The gamepad timer also wakes this loop.
        host.load("<!doctype html><meta charset=utf-8><style>" ++ @embedFile("../desktop/appearance.css") ++ "body{font:16px system-ui;margin:28px}</style><p role=status>Checking game folder…</p>", null);
        while (!job.done.load(.acquire)) {
            if (host.closed) return null;
            _ = gtk.api.g_main_context_iteration(null, 1);
        }
        return try job.result;
    }
};

pub fn savedFolder(a: Allocator) !?[]const u8 {
    const hex = Prefs.user.get(null, "library_folder") orelse return null;
    if (hex.len % 2 != 0) return null;
    const path = std.fmt.hexToBytes(try a.alloc(u8, hex.len / 2), hex) catch return null;
    return if (std.fs.path.isAbsolute(path) and std.mem.indexOfScalar(u8, path, 0) == null) path else null;
}

pub fn choose(a: Allocator, io: std.Io, profile: Profile) !?Game {
    const root = profile.paths.root;
    const LinuxWeb = @import("../desktop/windows/linux_web.zig");
    var pad: @import("../desktop/linux_gamepad.zig").Listener = .{};
    pad.start() catch |err| std.log.warn("Gamepad unavailable ({s})", .{@errorName(err)});
    defer pad.close();
    LinuxWeb.gamepad = &pad;
    defer LinuxWeb.gamepad = null;
    const saved = try savedFolder(a);
    var folder = saved orelse try gtk.folder(a, null) orelse return null;
    var remember = saved == null;
    const catalog = try Catalog.open(io);
    defer catalog.close();
    const script = try shelf.javascript(catalog);
    defer std.heap.page_allocator.free(script);
    var host: Web.Host = undefined;
    try host.init("Zaza", 1060, 740, script);
    defer host.deinit();
    host.acceptFiles();
    const Players = @import("../desktop/linux_players.zig");
    Players.start(io, root, "Game Library");
    defer Players.stop();
    const player_timer = gtk.api.g_timeout_add(80, @ptrCast(&Players.present), host.window);
    defer _ = gtk.api.g_source_remove(player_timer);
    if (!Art.registered) {
        gtk.api.webkit_web_context_register_uri_scheme(gtk.api.webkit_web_view_get_context(host.web), "zaza-art", @ptrCast(&Art.request), null, null);
        Art.registered = true;
    }
    scan: while (true) {
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer pool.deinit();
        const temp = pool.allocator();
        const entries = (Scan.wait(&host, temp, io, folder, root) catch |err| {
            try Settings.showError(err);
            folder = try gtk.folder(a, host.window) orelse return null;
            remember = true;
            continue;
        }) orelse return null;
        if (remember) {
            // Hex preserves paths with comment delimiters or newlines in the INI file.
            try save("library_folder", try std.fmt.allocPrint(temp, "{x}", .{folder}));
            remember = false;
        }
        const sessions = try Last.games(temp, io, root);
        const totals = try @import("playtime.zig").load(temp, io, root);
        for (entries) |*entry| {
            entry.can_continue = sessions.contains(entry.content_hash);
            entry.favorite = Prefs.user.number(null, try keyFor(temp, "favorite", entry.*)) == 1;
            entry.last_played = std.fmt.parseInt(i64, Prefs.user.get(null, try keyFor(temp, "played", entry.*)) orelse "0", 10) catch 0;
            entry.playtime_ms = totals.get(entry.content_hash) orelse 0;
            if (entry.kind == .patch) {
                if (Prefs.user.get(null, try keyFor(temp, "rhdn", entry.*))) |value| entry.rhdn_id = std.fmt.parseInt(u32, value, 10) catch 0;
                entry.base_row = index.pairedBase(entries, entry.*, null);
                if (!entry.format.checksBase()) if (Prefs.user.get(null, try keyFor(temp, "base", entry.*))) |hash| {
                    entry.base_row = index.baseByFingerprint(entries, try std.fmt.allocPrint(temp, "{s}\n", .{hash}));
                };
                if (Prefs.user.get(null, try keyFor(temp, "cover", entry.*))) |value| {
                    if (try Profile.decodeCover(temp, value)) |name| {
                        entry.setCover(name);
                    } else {
                        const id = std.fmt.parseInt(usize, value, 10) catch 0;
                        if (id > 0 and id <= entry.cover_images.len) entry.chosen_cover = id - 1;
                    }
                }
            }
        }
        Art.current = .{ .root = root, .web = host.web, .catalog = catalog, .io = io, .entries = entries };
        defer Art.current = null;
        var selecting: ?usize = null;
        var order: action.PatchOrder = .{};
        var dirty = true;
        while (true) {
            var iteration = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer iteration.deinit();
            const scratch = iteration.allocator();
            if (dirty) {
                const html = try page.render(scratch, folder, entries, if (selecting) |i| .{ .row = i } else null);
                const styled = try std.fmt.allocPrintSentinel(scratch, "{s}<style>{s}</style>", .{ html, @embedFile("../desktop/appearance.css") }, 0);
                host.load(styled, "https://library.zaza.invalid/");
                dirty = false;
            }
            const msg = host.next() orelse {
                const path = host.dropped orelse return null;
                host.dropped = null;
                defer std.heap.page_allocator.free(path);
                if (gtk.launchDrop(io, scratch, path, false) catch |err| {
                    try Settings.showError(err);
                    continue;
                }) continue;
                return direct(a, io, try a.dupe(u8, path)) catch |err| {
                    try Settings.showError(err);
                    continue;
                };
            };
            defer std.heap.page_allocator.free(msg);
            const prefix = "collections:";
            if (std.mem.startsWith(u8, msg, prefix)) {
                host.eval(try shelf.collections(scratch, entries, msg[prefix.len..]));
                continue;
            }
            const act = action.Action.decode(msg) orelse continue;
            const row = switch (act) {
                .close => return null,
                .rescan => continue :scan,
                .choose_folder, .choose_folder_controller => {
                    folder = try gtk.folder(a, host.window) orelse continue;
                    remember = true;
                    continue :scan;
                },
                .players => {
                    Players.choose(io) catch |err| try Settings.showError(err);
                    continue;
                },
                .open_replay => {
                    gtk.openReplay(io, scratch, host.window) catch |err| try Settings.showError(err);
                    continue;
                },
                .open_rom, .sessions => {
                    const request = (if (act == .open_rom) try Sessions.openRom(a, host.window) else try Sessions.choose(a, io, root)) orelse continue;
                    return openRequest(a, io, root, request) catch |err| {
                        try Settings.showError(err);
                        continue;
                    };
                },
                .settings => {
                    try Settings.edit(profile);
                    continue :scan;
                },
                .back => {
                    selecting = null;
                    order.len = 0;
                    dirty = true;
                    continue;
                },
                .add_favorite, .remove_favorite => |i| {
                    if (i >= entries.len) continue;
                    const fav = act == .add_favorite;
                    try save(try keyFor(scratch, "favorite", entries[i]), if (fav) "1" else null);
                    for (entries) |*e| if (std.mem.eql(u8, e.content_hash, entries[i].content_hash)) {
                        e.favorite = fav;
                    };
                    continue;
                },
                inline .assign_rhdn, .choose_cover => |v, tag| {
                    if (v.row >= entries.len or entries[v.row].kind != .patch) continue;
                    const e = &entries[v.row];
                    if (tag == .choose_cover and v.id > e.cover_images.len) continue;
                    if (tag == .choose_cover) {
                        const name = if (v.id == 0) null else cover.imageName(e.cover_images[v.id - 1]);
                        try save(try keyFor(scratch, "cover", e.*), if (name) |text| try std.fmt.allocPrint(scratch, "hex:{x}", .{text}) else null);
                        e.setCover(name);
                    } else {
                        try save(try keyFor(scratch, "rhdn", e.*), try std.fmt.allocPrint(scratch, "{d}", .{v.id}));
                        e.rhdn_id = v.id;
                    }
                    continue;
                },
                .game_details => |i| {
                    if (i >= entries.len) continue;
                    const entry = entries[i];
                    const patch = if (entry.kind == .patch) try source(scratch, folder, entry) else null;
                    const base = if (patch == null) i else entry.base_row;
                    const rom = if (base) |row_index| try source(scratch, folder, entries[row_index]) else null;
                    const files = @import("game_files.zig").collectWithLayout(scratch, io, root, entry.content_hash, rom, patch, profile.paths.layout) catch |err| {
                        try Settings.showError(err);
                        continue;
                    };
                    try @import("../desktop/linux_files.zig").show(scratch, io, entry, files);
                    continue;
                },
                .extract_patch => |i| {
                    if (i >= entries.len or entries[i].kind != .patch or entries[i].member == null) continue;
                    _ = index.extractPatch(scratch, io, folder, entries[i]) catch |err| {
                        try Settings.showError(err);
                        continue;
                    };
                    continue :scan;
                },
                .launch_order => |value| blk: {
                    for (value.rows[0..value.len]) |i| if (i >= entries.len or entries[i].kind != .patch) continue :scan;
                    order = value;
                    break :blk value.rows[0];
                },
                .select_base => |i| if (selecting != null) i else continue,
                .launch_game, .choose_patch_base, .continue_game => |i| if (selecting == null) i else continue,
            };
            if (row >= entries.len) continue;
            const entry = entries[row];
            var base = row;
            if (entry.kind == .patch) {
                if (selecting != null) continue;
                if (act != .launch_order) {
                    order.rows[0] = row;
                    order.len = 1;
                }
                if (act == .choose_patch_base or entry.base_row == null) {
                    selecting = row;
                    dirty = true;
                    continue;
                }
                base = entry.base_row.?;
            } else if (selecting == null) order.len = 0;
            var game = launch(a, io, folder, entries, base, order.rows[0..order.len]) catch |err| {
                try Settings.showError(err);
                continue;
            };
            game.resume_game = act == .continue_game;
            return game;
        }
    }
}

test "player patches stack in memory and reopen in the same order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const base = try std.fs.path.join(a, &.{ root, "base.gba" });
    const first = try std.fs.path.join(a, &.{ root, "one.ips" });
    const second = try std.fs.path.join(a, &.{ root, "two.ips" });
    const original = "abcdefgh";
    const ips = "PATCH\x00\x00\x01\x00\x02XYEOF";
    try tmp.dir.writeFile(io, .{ .sub_path = "one.ips", .data = ips });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.ips", .data = "PATCH\x00\x00\x02\x00\x01ZEOF" });
    // The base is deliberately absent on disk until the restore.
    const one = try patched(a, io, original, &.{.{ .path = base }}, "", first);
    try std.testing.expectEqualStrings("aXYdefgh", one.rom);
    const two = try patched(a, io, one.rom, one.sources, one.hash, second);
    try std.testing.expectEqualStrings("aXZdefgh", two.rom);
    try std.testing.expectEqualStrings("Zaza - base.gba · one.ips (+1)", try two.title(a));
    var hash: [40]u8 = undefined;
    try std.testing.expectEqualStrings(index.fingerprint(ips, &hash), two.hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "base.gba", .data = original });
    const reopened = try load(a, io, two.sources, null);
    try std.testing.expectEqualStrings(two.rom, reopened.rom);
    try std.testing.expectEqualStrings(two.hash, reopened.hash);
    try std.testing.expectError(error.InvalidIpsHeader, patched(a, io, two.rom, two.sources, two.hash, base));
    try std.testing.expectEqualStrings("aXZdefgh", two.rom);
}
