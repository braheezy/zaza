//! AppKit owns the modal event loop. WebKit displays a script-free, read-only shelf.
const std = @import("std");
const objc = @import("objc");
const index = @import("library.zig");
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
fn sourceFor(arena: std.mem.Allocator, folder: []const u8, entry: index.Entry) !Source {
    return .{ .path = try std.fs.path.join(arena, &.{ folder, entry.archive_path orelse entry.path }), .member = if (entry.member) |m| try arena.dupe(u8, m) else null };
}

pub const Launch = struct {
    rom: Source,
    patch: ?Source = null,
    pair_key: ?[:0]const u8 = null,
    pair_value: [:0]const u8,

    pub fn remember(launch: Launch) void {
        if (launch.pair_key) |key| setPref(key, launch.pair_value);
    }
};

const Choice = union(enum) { close, folder: picker.Mode, rescan, launch: Launch };

pub fn choose(arena: std.mem.Allocator, io: std.Io, gamepad: *const Gamepad, mode: picker.Mode, context: anytype, comptime details: fn (@TypeOf(context), index.Entry, ?Source, ?Source) anyerror!void) !?Launch {
    const key = "ZazaLibraryFolder";
    var folder = if (pref(key)) |saved| try arena.dupeZ(u8, saved) else try picker.choose(arena, io, gamepad, mode, null) orelse return null;
    while (true) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const choice = try browse(temp.allocator(), arena, io, folder, gamepad, context, details);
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

const Scan = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
    cache_root: ?[]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror![]index.Entry = undefined,

    fn run(scan: *Scan) void {
        var cache = if (scan.cache_root) |root| index.Cache.open(scan.arena, scan.io, root, scan.folder) catch null else null;
        scan.result = index.scan(scan.arena, scan.io, scan.folder, &scan.cancel, if (cache) |*c| c else null);
        scan.done.store(true, .release);
    }
};

fn load(web: *Id, html: [:0]const u8) void {
    const origin = send(class("NSURL"), "URLWithString:", *Id, .{string("https://library.zaza.invalid/")});
    _ = send(web, "loadHTMLString:baseURL:", ?*Id, .{ string(html), origin });
}

fn browse(temp: std.mem.Allocator, result: std.mem.Allocator, io: std.Io, folder: [:0]const u8, gamepad: *const Gamepad, context: anytype, comptime details: fn (@TypeOf(context), index.Entry, ?Source, ?Source) anyerror!void) !Choice {
    const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{
        rect(0, 0, 820, 560), @as(usize, 11), @as(usize, 2), false,
    });
    defer panel.release();
    @import("../desktop/player_windows.zig").setFullScreenRole(panel, .auxiliary);
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string("Game Library")});
    const content = send(panel, "contentView", *Id, .{});
    var bridge: Bridge = .{ .io = io };
    const config = @import("../desktop/windows/web_dialog.zig").newConfiguration();
    defer config.release();
    try bridge.install(config);
    defer Bridge.uninstall(config);
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ rect(0, 0, 820, 560), config });
    defer web.release();
    send(web, "setAutoresizingMask:", void, .{@as(usize, 18)});
    send(content, "addSubview:", void, .{web});
    _ = send(panel, "makeFirstResponder:", bool, .{web});
    @import("../desktop/interface_size.zig").sizePanel(panel, web);
    load(web, "<body style='background:#191b20;color:#eee;font:18px -apple-system;padding:32px'>Scanning your game folder…</body>");
    const app = objc.app_kit.Application.sharedApplication();
    const session = send(app, "beginModalSessionForWindow:", *Id, .{panel});
    defer {
        send(app, "endModalSession:", void, .{session});
        send(panel, "orderOut:", void, .{@as(?*Id, null)});
    }

    const manager = send(class("NSFileManager"), "defaultManager", *Id, .{});
    const urls = send(manager, "URLsForDirectory:inDomains:", *Id, .{ @as(usize, 13), @as(usize, 1) }); // User caches directory.
    const cache_url = send(urls, "firstObject", ?*objc.foundation.URL, .{});
    const cache_root = if (cache_url) |url| try std.fs.path.join(temp, &.{ std.mem.span(url.fileSystemRepresentation()), "Zaza", "Library" }) else null;
    var job: Scan = .{ .arena = temp, .io = io, .folder = folder, .cache_root = cache_root };
    const thread = try std.Thread.spawn(.{}, Scan.run, .{&job});
    defer {
        job.cancel.store(true, .release);
        thread.join();
    }
    var entries: ?[]index.Entry = null;
    var selecting: ?usize = null;
    var dirty = true;
    var previous = (Gamepad.Layout{}).map(gamepad.physical().held).buttons;
    while (true) {
        const pool = send(class("NSAutoreleasePool"), "new", *Id, .{});
        defer send(pool, "drain", void, .{});
        if (send(app, "runModalSession:", isize, .{session}) != -1002 or !send(panel, "isVisible", bool, .{})) return .close;
        const until = send(class("NSDate"), "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, 1.0 / 60.0)});
        send(send(class("NSRunLoop"), "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{until});
        const buttons = (Gamepad.Layout{}).map(gamepad.physical().held).buttons;
        const pressed = buttons & ~previous;
        previous = buttons;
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
        if (!job.done.load(.acquire)) {
            if (bridge.pending) |action| {
                if (action == .close) return .close;
            }
            continue;
        }
        if (entries == null) {
            entries = job.result catch {
                load(web, "<body style='background:#191b20;color:white;font:16px -apple-system;padding:32px'>This folder could not be scanned. <button data-action=choose_folder>Choose another folder…</button> or press Down on your controller.</body>");
                entries = &.{};
                dirty = false;
                continue;
            };
            for (entries.?) |*entry| {
                @import("library_preferences.zig").load(entry);
                if (entry.kind != .patch) continue;
                var buf: [64]u8 = undefined;
                const key = try std.fmt.bufPrintZ(&buf, "ZazaRHDN:{s}", .{entry.content_hash});
                entry.rhdn_id = std.math.cast(u32, send(defaults(), "integerForKey:", isize, .{string(key)})) orelse 0;
                entry.setCover(pref(try std.fmt.bufPrintZ(&buf, "ZazaCover:{s}", .{entry.content_hash})));
                const pair_key = try pairKey(temp, entry.content_hash);
                if (pref(pair_key)) |saved| {
                    entry.base_row = index.baseByFingerprint(entries.?, saved);
                } else {
                    const legacy = try std.fmt.allocPrintSentinel(temp, "ZazaLibraryBase:{s}/{s}", .{ folder, entry.path }, 0);
                    const saved_path = pref(legacy);
                    entry.base_row = index.pairedBase(entries.?, entry.*, saved_path);
                    if (saved_path != null and entry.base_row != null) {
                        setPref(pair_key, try pairValue(temp, entries.?[entry.base_row.?]));
                        send(defaults(), "removeObjectForKey:", void, .{string(legacy)});
                    }
                }
            }
            bridge.entries = entries.?;
            setPref("ZazaLibraryFolder", folder);
        }
        if (dirty) {
            const html = try page.render(std.heap.page_allocator, folder, entries.?, selecting);
            defer std.heap.page_allocator.free(html);
            load(web, html);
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
            .back => {
                selecting = null;
                dirty = true;
                continue;
            },
            .game_details, .choose_patch_base, .launch_game => |i| if (selecting == null) i else continue,
            .select_base => |i| if (selecting != null) i else continue,
        };
        if (row >= entries.?.len) continue;
        const selected = entries.?[row];
        if (action == .game_details) {
            var detail_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer detail_arena.deinit();
            const a = detail_arena.allocator();
            const source = try sourceFor(a, folder, selected);
            const rom = if (selected.kind == .rom) source else if (selected.base_row) |i|
                try sourceFor(a, folder, entries.?[i])
            else
                null;
            details(context, selected, rom, if (selected.kind == .patch) source else null) catch |err|
                @import("../desktop/macos_menu.zig").showError("Couldn’t open game details", selected.path, err);
            send(panel, "makeKeyAndOrderFront:", void, .{@as(?*Id, null)});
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

        return .{ .launch = .{
            .rom = try sourceFor(result, folder, entries.?[base]),
            .pair_value = if (patch != null) try pairValue(result, entries.?[base]) else "",
            .patch = if (patch) |i| try sourceFor(result, folder, entries.?[i]) else null,
            .pair_key = if (patch) |i| try pairKey(result, entries.?[i].content_hash) else null,
        } };
    }
}

fn pairKey(arena: std.mem.Allocator, hash: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "ZazaPatchBase:{s}", .{hash}, 0);
}

fn pairValue(arena: std.mem.Allocator, base: index.Entry) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}\n{s}", .{ base.content_hash, base.path }, 0);
}
