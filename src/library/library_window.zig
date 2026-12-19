//! AppKit owns the modal event loop. WebKit displays a script-free, read-only shelf.
const std = @import("std");
const objc = @import("objc");
const index = @import("library.zig");
const Appearance = @import("../desktop/appearance.zig");
const Host = @import("../desktop/windows/web_dialog.zig").Host;
const Bridge = @import("library_bridge.zig");
const page = @import("library_page.zig");
const Gamepad = @import("../desktop/gamepad.zig");
const picker = @import("folder_picker.zig");
const input = @import("libzaza").input;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Rect = objc.core_graphics.Rect;

fn class(comptime name: []const u8) *objc.objc.Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

fn rect(x: f64, y: f64, w: f64, h: f64) Rect {
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

fn defaults() *Id {
    return send(class("NSUserDefaults"), "standardUserDefaults", *Id, .{});
}

fn pref(key: [:0]const u8) ?[]const u8 {
    const value = send(defaults(), "stringForKey:", ?*Id, .{string(key)}) orelse return null;
    return std.mem.span(send(value, "UTF8String", [*:0]const u8, .{}));
}

fn setPref(key: [:0]const u8, value: [:0]const u8) void {
    send(defaults(), "setObject:forKey:", void, .{ string(value), string(key) });
}

const Source = @import("library_archive.zig").Source;
pub fn libraryFolder() ?[]const u8 {
    return pref("ZazaLibraryFolder");
}

pub fn cacheRoot(temp: std.mem.Allocator) !?[]const u8 {
    const manager = send(class("NSFileManager"), "defaultManager", *Id, .{});
    const urls = send(manager, "URLsForDirectory:inDomains:", *Id, .{ @as(usize, 13), @as(usize, 1) }); // User caches directory.
    const cache_url = send(urls, "firstObject", ?*objc.foundation.URL, .{});
    return if (cache_url) |url| try std.fs.path.join(temp, &.{ std.mem.span(url.fileSystemRepresentation()), "Zaza", "Library" }) else null;
}

fn sourceFor(arena: std.mem.Allocator, folder: []const u8, entry: index.Entry) !Source {
    return .{ .path = try std.fs.path.join(arena, &.{ folder, entry.archive_path orelse entry.path }), .member = if (entry.member) |m| try arena.dupe(u8, m) else null };
}

pub const Launch = struct {
    sources: []const Source,
    resume_hash: ?[]const u8 = null,
    pair_key: ?[:0]const u8 = null,
    pair_value: [:0]const u8,

    pub fn remember(launch: Launch) void {
        if (launch.pair_key) |key| setPref(key, launch.pair_value);
    }
};

const Choice = union(enum) { close, folder: picker.Mode, rescan, launch: Launch };

pub fn choose(arena: std.mem.Allocator, io: std.Io, gamepad: *const Gamepad, mode: picker.Mode, context: anytype, comptime settings: fn (@TypeOf(context), ?*Host, ?[32]u8, ?[]const u8) anyerror!void, comptime details: fn (@TypeOf(context), *Host, index.Entry, ?Source, ?Source) anyerror!void) !?Launch {
    const key = "ZazaLibraryFolder";
    var folder = if (pref(key)) |saved| try arena.dupeZ(u8, saved) else try picker.choose(arena, io, gamepad, mode, null) orelse return null;
    while (true) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const choice = try browse(temp.allocator(), arena, io, folder, gamepad, context, settings, details);
        switch (choice) {
            .close => return null,
            .launch => |launch| return launch,
            .rescan => {},
            .folder => |source| if (try picker.choose(arena, io, gamepad, source, folder)) |new| {
                folder = new;
            },
        }
    }
}

extern "c" fn pthread_set_qos_class_self_np(c_uint, c_int) c_int;

const Scan = struct {
    discoveries: index.Discoveries = .{},
    arena: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
    cache_root: ?[]const u8,
    profile_root: []const u8,
    sessions: std.StringHashMapUnmanaged(void) = .empty,
    playtimes: @import("playtime.zig").Totals = .empty,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror![]index.Entry = undefined,

    fn run(scan: *Scan) void {
        _ = pthread_set_qos_class_self_np(0x11, 0); // QOS_CLASS_UTILITY
        var cache = if (scan.cache_root) |root| index.Cache.open(scan.arena, scan.io, root, scan.folder) catch null else null;
        scan.playtimes = @import("playtime.zig").load(scan.arena, scan.io, scan.profile_root) catch |err| missing: {
            std.log.warn("loading library playtime: {s}", .{@errorName(err)});
            break :missing .empty;
        };
        scan.sessions = @import("../desktop/last_session.zig").games(scan.arena, scan.io, scan.profile_root) catch .empty;
        scan.result = index.scanProgressively(scan.arena, scan.io, scan.folder, &scan.cancel, if (cache) |*c| c else null, &scan.discoveries);
        scan.done.store(true, .release);
    }
};

fn load(web: *Id, html: [:0]const u8) !void {
    const origin = send(class("NSURL"), "URLWithString:", *Id, .{string("https://library.zaza.invalid/")});
    try Appearance.load(web, html.ptr, origin);
}

fn browse(temp: std.mem.Allocator, result: std.mem.Allocator, io: std.Io, folder: [:0]const u8, gamepad: *const Gamepad, context: anytype, comptime settings: fn (@TypeOf(context), ?*Host, ?[32]u8, ?[]const u8) anyerror!void, comptime details: fn (@TypeOf(context), *Host, index.Entry, ?Source, ?Source) anyerror!void) !Choice {
    const bounds = rect(0, 0, 1080, 720);
    const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{
        bounds, @as(usize, 11), @as(usize, 2), false,
    });
    defer panel.release();
    @import("../desktop/player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string("Game Library")});
    const content = send(panel, "contentView", *Id, .{});
    var bridge: Bridge = .{ .io = io, .profile_root = context.storage.root, .catalog = try @import("catalog.zig").open(io) };
    defer bridge.catalog.close();
    const config = @import("../desktop/windows/web_dialog.zig").newConfiguration();
    defer config.release();
    try bridge.install(config);
    defer Bridge.uninstall(config);
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ bounds, config });
    defer web.release();
    var theme_view: Appearance.View = undefined;
    theme_view.attach(web);
    defer theme_view.detach();
    send(web, "setAutoresizingMask:", void, .{@as(usize, 18)});
    send(content, "addSubview:", void, .{web});
    _ = send(panel, "makeFirstResponder:", bool, .{web});
    @import("../desktop/interface_size.zig").sizePanel(panel, web);
    try load(web, try page.renderShelf(temp, folder, &.{}, null, true));
    const app = objc.app_kit.Application.sharedApplication();
    const session = send(app, "beginModalSessionForWindow:", *Id, .{panel});
    defer {
        send(app, "endModalSession:", void, .{session});
        send(panel, "orderOut:", void, .{@as(?*Id, null)});
    }

    var host = Host{ .panel = panel, .web = web, .session = session, .pad = gamepad };
    const cache_root = try cacheRoot(temp);
    var worker_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer worker_arena.deinit();
    var job: Scan = .{ .arena = worker_arena.allocator(), .io = io, .folder = folder, .cache_root = cache_root, .profile_root = context.storage.root };
    const thread = try std.Thread.spawn(.{}, Scan.run, .{&job});
    defer {
        job.cancel.store(true, .release);
        thread.join();
    }
    var entries: ?[]index.Entry = null;
    var selecting: ?usize = null;
    var order: @import("library_action.zig").PatchOrder = .{};
    var dirty = false;
    var stream = ShelfStream{};
    var finished = false;
    var previous = (Gamepad.Layout{}).map(gamepad.physical().held);
    while (true) {
        const pool = send(class("NSAutoreleasePool"), "new", *Id, .{});
        defer send(pool, "drain", void, .{});
        if (host.closed or send(app, "runModalSession:", isize, .{session}) != -1002 or !send(panel, "isVisible", bool, .{})) return .close;
        const until = send(class("NSDate"), "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, 1.0 / 60.0)});
        send(send(class("NSRunLoop"), "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{until});
        const buttons = (Gamepad.Layout{}).map(gamepad.physical().held);
        const pressed = buttons.buttons & ~previous.buttons;
        const menu = buttons.library and !previous.library;
        previous = buttons;
        if (menu and pressed == 0 and Gamepad.focused(panel)) Bridge.controllerCommand(web, .menu);
        if (pressed != 0 and Gamepad.focused(panel)) {
            if (entries == null and pressed & input.Button.b.mask() != 0) return .close;
            // Back takes priority over a simultaneous confirmation.
            const Binding = struct { input.Button, Bridge.ControllerCommand };
            for ([_]Binding{
                .{ .b, .back },        .{ .start, .start }, .{ .a, .play }, .{ .select, .favorite },
                .{ .l, .collection },  .{ .r, .sort },      .{ .up, .up },  .{ .down, .down },
                .{ .left, .previous }, .{ .right, .next },
            }) |binding| {
                if (pressed & binding[0].mask() != 0) {
                    Bridge.controllerCommand(web, binding[1]);
                    break;
                }
            }
        }
        if (!finished and bridge.batch_ready) {
            finished = stream.advance(temp, &job, &bridge, web) catch |err| {
                std.log.warn("library scan: {s}", .{@errorName(err)});
                try load(web, "<body style='background:var(--background);color:var(--text);font:16px -apple-system;padding:32px'>This folder could not be scanned. <button data-action=choose_folder>Choose another folder…</button></body>");
                entries = &.{};
                bridge.entries = &.{};
                bridge.pending = null;
                finished = true;
                continue;
            };
            entries = stream.rows.items;
            if (stream.rows.items.len != 0 or finished) {
                if (!stream.remembered_folder) setPref("ZazaLibraryFolder", folder);
                stream.remembered_folder = true;
            }
        }
        if (dirty) {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const base_picker: ?page.BasePicker = if (selecting) |row| .{
                .row = row,
                .hint = try bridge.catalog.hackBase(a, entries.?[row].rhdn_id, entries.?[row].screenshot),
            } else null;
            try load(web, try page.render(a, folder, entries.?, base_picker));
            dirty = false;
        }
        const action = bridge.pending orelse continue;
        bridge.pending = null;
        const row = switch (action) {
            .choose_cover, .assign_rhdn, .add_favorite, .remove_favorite => unreachable, // Handled immediately in the bridge.
            .choose_folder => return .{ .folder = .desktop },
            .choose_folder_controller => return .{ .folder = .controller },
            .close => return .close,
            .rescan => return .rescan,
            .open_rom, .open_replay, .sessions, .players => continue, // macOS uses the native File menu.
            .settings => {
                settings(context, &host, null, null) catch |err|
                    @import("../desktop/macos_menu.zig").showError("Couldn’t open settings", "Settings", err);
                previous = (Gamepad.Layout{}).map(gamepad.physical().held);
                continue;
            },
            .back => {
                selecting = null;
                order.len = 0;
                dirty = true;
                continue;
            },
            .launch_order => |requested| valid: {
                if (!finished or selecting != null) continue;
                const games = entries orelse continue;
                for (requested.rows[0..requested.len], 0..) |i, pos| {
                    if (i >= games.len or games[i].kind != .patch) break;
                    for (requested.rows[0..pos]) |earlier| {
                        if (std.mem.eql(u8, games[earlier].content_hash, games[i].content_hash)) break;
                    } else continue;
                    break;
                } else {
                    order = requested;
                    break :valid order.rows[0];
                }
                continue;
            },
            .extract_patch, .game_details, .choose_patch_base, .launch_game, .continue_game => |i| if (selecting == null) i else continue,
            .select_base => |i| if (selecting != null) i else continue,
        };
        if (entries == null or row >= entries.?.len) continue;
        const selected = entries.?[row];
        if (!finished and selected.kind == .patch) continue;
        if (action == .continue_game) {
            if (!selected.can_continue) continue;
            const sources = try result.alloc(Source, 1);
            sources[0] = try sourceFor(result, folder, selected);
            return .{ .launch = .{ .sources = sources, .resume_hash = try result.dupe(u8, selected.content_hash), .pair_value = "" } };
        }
        if (action == .extract_patch) {
            if (selected.kind != .patch or selected.member == null) continue;
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
            var loose = index.extractPatch(a, io, folder, selected) catch |err| {
                @import("../desktop/macos_menu.zig").showError("Couldn’t extract patch", selected.path, err);
                send(web, "evaluateJavaScript:inFrame:inContentWorld:completionHandler:", void, .{ string("globalThis.libraryExtracted(null)"), @as(?*Id, null), world, @as(?*Id, null) });
                continue;
            };
            const new_row = for (stream.rows.items, 0..) |item, i| {
                if (std.mem.eql(u8, item.path, loose.path)) break i;
            } else append: {
                loose.path = try temp.dupe(u8, loose.path);
                try stream.rows.append(temp, loose);
                entries = stream.rows.items;
                bridge.entries = stream.rows.items;
                break :append stream.rows.items.len - 1;
            };
            var html: std.Io.Writer.Allocating = .init(a);
            try page.article(&html.writer, stream.rows.items, new_row, false);
            const payload = try std.json.Stringify.valueAlloc(a, html.written(), .{});
            const script = try std.fmt.allocPrintSentinel(a, "globalThis.libraryExtracted({s})", .{payload}, 0);
            send(web, "evaluateJavaScript:inFrame:inContentWorld:completionHandler:", void, .{ string(script), @as(?*Id, null), world, @as(?*Id, null) });
            continue;
        }
        if (action == .game_details) {
            var detail_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer detail_arena.deinit();
            const a = detail_arena.allocator();
            const source = try sourceFor(a, folder, selected);
            const rom = if (selected.kind == .rom) source else if (selected.base_row) |i|
                try sourceFor(a, folder, entries.?[i])
            else
                null;
            details(context, &host, selected, rom, if (selected.kind == .patch) source else null) catch |err|
                @import("../desktop/macos_menu.zig").showError("Couldn’t open game details", selected.path, err);
            previous = (Gamepad.Layout{}).map(gamepad.physical().held);
            continue;
        }
        if (action == .choose_patch_base and selected.kind != .patch) continue;
        if (action == .select_base) {
            if (selected.kind != .rom) continue;
            const hack = entries.?[selecting.?];
            if (hack.format.checksBase() and !std.meta.eql(hack.source_info, selected.source_info)) continue;
        }
        var base = row;
        var patch = selecting;
        if (selected.kind == .patch) {
            patch = row;
            const known = selected.base_row;
            if (action == .choose_patch_base or known == null) {
                selecting = row;
                dirty = true;
                continue;
            }
            base = known.?;
        }

        var sources: std.ArrayList(Source) = .empty;
        try sources.append(result, try sourceFor(result, folder, entries.?[base]));
        if (order.len > 0) {
            for (order.rows[0..order.len]) |i| try sources.append(result, try sourceFor(result, folder, entries.?[i]));
        } else if (patch) |i| try sources.append(result, try sourceFor(result, folder, entries.?[i]));
        return .{ .launch = .{
            .sources = sources.items,
            .pair_value = if (patch != null) try pairValue(result, entries.?[base]) else "",
            .pair_key = if (patch) |i| try pairKey(result, entries.?[i].content_hash) else null,
        } };
    }
}

const ShelfStream = struct {
    rows: std.ArrayList(index.Entry) = .empty,
    enriched: usize = 0,
    next_delivery: i96 = 0,
    remembered_folder: bool = false,

    fn advance(self: *ShelfStream, temp: std.mem.Allocator, job: *Scan, bridge: *Bridge, web: *Id) !bool {
        const batch_size = 48;
        var batch: [batch_size]index.Entry = undefined;
        const done = job.done.load(.acquire);
        const final = if (done) try job.result else null;
        const now = std.Io.Clock.awake.now(job.io).nanoseconds;
        if (!done and now < self.next_delivery) return false;
        const first = self.rows.items.len;
        const count = job.discoveries.copy(job.io, first, &batch);
        var html: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer html.deinit();
        if (count != 0) {
            self.next_delivery = now + 100 * std.time.ns_per_ms;
            try self.rows.appendSlice(temp, batch[0..count]);
            bridge.entries = self.rows.items;
            for (self.rows.items[first..], first..) |*entry, i| {
                // The worker finishes the immutable totals before publishing its first row.
                entry.can_continue = job.sessions.contains(entry.content_hash);
                entry.playtime_ms = job.playtimes.get(entry.content_hash) orelse 0;
                @import("library_preferences.zig").load(entry);
                try page.article(&html.writer, self.rows.items, i, false);
            }
        } else if (final) |all| {
            // Keep discovery IDs stable. Only patches and custom art need a second delivery.
            const end = @min(all.len, self.enriched + batch_size);
            for (all[self.enriched..end], self.enriched..) |complete, i| {
                const entry = &self.rows.items[i];
                entry.overrides = complete.overrides;
                entry.cover_images = complete.cover_images;
                entry.screenshot = complete.screenshot;
                if (entry.kind == .patch) {
                    try resolvePatch(temp, job.folder, self.rows.items, entry);
                } else if (std.meta.eql(entry.overrides, index.Overrides.initFill(null))) continue;
                try page.article(&html.writer, self.rows.items, i, false);
            }
            self.enriched = end;
        }
        const finished = if (final) |all| self.enriched == all.len else false;
        if (finished or html.written().len != 0) try bridge.sendBatch(web, html.written(), finished);
        return finished;
    }
};

fn resolvePatch(temp: std.mem.Allocator, folder: []const u8, entries: []index.Entry, entry: *index.Entry) !void {
    var buf: [64]u8 = undefined;
    const key = try std.fmt.bufPrintZ(&buf, "ZazaRHDN:{s}", .{entry.content_hash});
    entry.rhdn_id = std.math.cast(u32, send(defaults(), "integerForKey:", isize, .{string(key)})) orelse 0;
    entry.setCover(pref(try std.fmt.bufPrintZ(&buf, "ZazaCover:{s}", .{entry.content_hash})));
    const pair_key = try pairKey(temp, entry.content_hash);
    if (pref(pair_key)) |saved| {
        entry.base_row = index.baseByFingerprint(entries, saved);
    } else {
        const legacy = try std.fmt.allocPrintSentinel(temp, "ZazaLibraryBase:{s}/{s}", .{ folder, entry.path }, 0);
        const saved_path = pref(legacy);
        entry.base_row = index.pairedBase(entries, entry.*, saved_path);
        if (saved_path != null and entry.base_row != null) {
            setPref(pair_key, try pairValue(temp, entries[entry.base_row.?]));
            send(defaults(), "removeObjectForKey:", void, .{string(legacy)});
        }
    }
}

fn pairKey(arena: std.mem.Allocator, hash: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "ZazaPatchBase:{s}", .{hash}, 0);
}

fn pairValue(arena: std.mem.Allocator, base: index.Entry) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}\n{s}", .{ base.content_hash, base.path }, 0);
}
