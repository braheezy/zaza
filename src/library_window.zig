//! AppKit owns the modal event loop. WebKit displays a script-free, read-only shelf.
const std = @import("std");
const objc = @import("objc");
const index = @import("library.zig");
const Bridge = @import("library_bridge.zig");
const page = @import("library_page.zig");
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

fn folderPicker() ?[]const u8 {
    const panel = send(class("NSOpenPanel"), "openPanel", *Id, .{});
    send(panel, "setCanChooseDirectories:", void, .{true});
    send(panel, "setCanChooseFiles:", void, .{false});
    send(panel, "setPrompt:", void, .{string("Use Library Folder")});
    if (send(panel, "runModal", isize, .{}) != 1) return null;
    const url = send(panel, "URL", *objc.foundation.URL, .{});
    return std.mem.span(url.fileSystemRepresentation());
}

pub const Launch = struct {
    rom: [:0]const u8,
    patch: ?[:0]const u8 = null,
    pair_key: ?[:0]const u8 = null,
    relative_rom: [:0]const u8,

    pub fn remember(launch: Launch) void {
        if (launch.pair_key) |key| setPref(key, launch.relative_rom);
    }
};

const Choice = union(enum) { close, folder, rescan, launch: Launch };

pub fn choose(arena: std.mem.Allocator, io: std.Io) !?Launch {
    const key = "ZazaLibraryFolder";
    var folder = try arena.dupeZ(u8, pref(key) orelse folderPicker() orelse return null);
    while (true) {
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const choice = try browse(temp.allocator(), arena, io, folder);
        switch (choice) {
            .close => return null,
            .launch => |launch| return launch,
            .rescan => {},
            .folder => if (folderPicker()) |new| {
                folder = try arena.dupeZ(u8, new);
            },
        }
    }
}

const Scan = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror![]index.Entry = undefined,

    fn run(scan: *Scan) void {
        scan.result = index.scan(scan.arena, scan.io, scan.folder, &scan.cancel);
        scan.done.store(true, .release);
    }
};

fn load(web: *Id, html: [:0]const u8) void {
    const origin = send(class("NSURL"), "URLWithString:", *Id, .{string("https://library.zaza.invalid/")});
    _ = send(web, "loadHTMLString:baseURL:", ?*Id, .{ string(html), origin });
}

fn browse(temp: std.mem.Allocator, result: std.mem.Allocator, io: std.Io, folder: [:0]const u8) !Choice {
    const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{
        rect(0, 0, 820, 560), @as(usize, 11), @as(usize, 2), false,
    });
    defer panel.release();
    send(panel, "setReleasedWhenClosed:", void, .{false});
    send(panel, "setTitle:", void, .{string("Game Library")});
    send(panel, "center", void, .{});
    const content = send(panel, "contentView", *Id, .{});
    var bridge: Bridge = .{};
    const config = send(class("WKWebViewConfiguration"), "new", *Id, .{});
    defer config.release();
    try bridge.install(config);
    defer Bridge.uninstall(config);
    const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ rect(0, 0, 820, 518), config });
    defer web.release();
    send(web, "setAutoresizingMask:", void, .{@as(usize, 18)});
    send(content, "addSubview:", void, .{web});
    const search = send(send(class("NSSearchField"), "alloc", *Id, .{}), "initWithFrame:", *Id, .{rect(12, 528, 796, 23)});
    defer search.release();
    send(search, "setPlaceholderString:", void, .{string("Search games and ROM hacks")});
    send(search, "setAutoresizingMask:", void, .{@as(usize, 10)});
    send(content, "addSubview:", void, .{search});
    load(web, "<body style='background:#191b20;color:#eee;font:18px -apple-system;padding:32px'>Scanning your game folder…</body>");
    const app = objc.app_kit.Application.sharedApplication();
    const session = send(app, "beginModalSessionForWindow:", *Id, .{panel});
    defer {
        send(app, "endModalSession:", void, .{session});
        send(panel, "orderOut:", void, .{@as(?*Id, null)});
    }

    var job: Scan = .{ .arena = temp, .io = io, .folder = folder };
    const thread = try std.Thread.spawn(.{}, Scan.run, .{&job});
    defer {
        job.cancel.store(true, .release);
        thread.join();
    }
    var entries: ?[]index.Entry = null;
    var selecting: ?usize = null;
    var dirty = true;
    var previous_query: std.ArrayList(u8) = .empty;
    defer previous_query.deinit(std.heap.page_allocator);
    while (true) {
        const pool = send(class("NSAutoreleasePool"), "new", *Id, .{});
        defer send(pool, "drain", void, .{});
        if (send(app, "runModalSession:", isize, .{session}) != -1002 or !send(panel, "isVisible", bool, .{})) return .close;
        const until = send(class("NSDate"), "dateWithTimeIntervalSinceNow:", *Id, .{@as(f64, 0.05)});
        send(send(class("NSRunLoop"), "currentRunLoop", *Id, .{}), "runUntilDate:", void, .{until});
        if (!job.done.load(.acquire)) continue;
        if (entries == null) {
            entries = job.result catch {
                load(web, "<body style='background:#191b20;color:white;font:16px -apple-system;padding:32px'>This folder could not be scanned. <button data-action=choose_folder>Choose another folder…</button></body>");
                entries = &.{};
                dirty = false;
                continue;
            };
            for (entries.?) |*entry| {
                if (entry.kind != .patch) continue;
                const key = try pairKey(temp, folder, entry.path);
                if (index.pairedBase(entries.?, entry.*, pref(key))) |base| entry.base_title = entries.?[base].title;
            }
            setPref("ZazaLibraryFolder", folder);
        }
        const text = send(search, "stringValue", *Id, .{});
        const query = std.mem.span(send(text, "UTF8String", [*:0]const u8, .{}));
        if (dirty or !std.mem.eql(u8, previous_query.items, query)) {
            const html = try page.render(std.heap.page_allocator, folder, entries.?, selecting, query);
            defer std.heap.page_allocator.free(html);
            load(web, html);
            previous_query.clearRetainingCapacity();
            try previous_query.appendSlice(std.heap.page_allocator, query);
            dirty = false;
        }
        const action = bridge.pending orelse continue;
        bridge.pending = null;
        const row = switch (action) {
            .choose_folder => return .folder,
            .rescan => return .rescan,
            .back => {
                selecting = null;
                dirty = true;
                continue;
            },
            .choose_patch_base, .launch_game => |i| if (selecting == null) i else continue,
            .select_base => |i| if (selecting != null) i else continue,
        };
        if (row >= entries.?.len) continue;
        const selected = entries.?[row];
        if (action == .choose_patch_base and selected.kind != .patch) continue;
        if (action == .select_base and selected.kind != .rom) continue;
        var base = row;
        var patch = selecting;
        if (selected.kind == .patch) {
            patch = row;
            const key = try pairKey(temp, folder, selected.path);
            const known = index.pairedBase(entries.?, selected, pref(key));
            if (action == .choose_patch_base or known == null) {
                selecting = row;
                send(search, "setStringValue:", void, .{string("")});
                dirty = true;
                continue;
            }
            base = known.?;
        }
        const relative = entries.?[base].path;
        return .{ .launch = .{
            .rom = try std.fmt.allocPrintSentinel(result, "{s}/{s}", .{ folder, relative }, 0),
            .relative_rom = try result.dupeZ(u8, relative),
            .patch = if (patch) |i| try std.fmt.allocPrintSentinel(result, "{s}/{s}", .{ folder, entries.?[i].path }, 0) else null,
            .pair_key = if (patch) |i| try pairKey(result, folder, entries.?[i].path) else null,
        } };
    }
}

fn pairKey(arena: std.mem.Allocator, folder: []const u8, path: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "ZazaLibraryBase:{s}/{s}", .{ folder, path }, 0);
}
