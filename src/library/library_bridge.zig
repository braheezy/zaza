//! Per-window AppKit transport for library actions. Callbacks run on the modal UI thread.
const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const Class = objc.objc.Class;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Action = @import("library_action.zig").Action;
const Bridge = @This();

pub const ControllerCommand = enum { previous, next, up, down, play, start, back, collection, sort, favorite, menu };

pub fn controllerCommand(web: *Id, command: ControllerCommand) void {
    const source = switch (command) {
        inline else => |tag| "globalThis.libraryController?.('" ++ @tagName(tag) ++ "')",
    };
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    send(web, "evaluateJavaScript:inFrame:inContentWorld:completionHandler:", void, .{ string(source), @as(?*Id, null), world, @as(?*Id, null) });
}

pub fn sendBatch(self: *Bridge, web: *Id, html: []const u8, finished: bool) !void {
    var js: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer js.deinit();
    try js.writer.writeAll("globalThis.libraryBatch(");
    try std.json.Stringify.value(html, .{}, &js.writer);
    try js.writer.print(",{s})", .{if (finished) "true" else "false"});
    try js.writer.writeByte(0);
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    self.batch_ready = false;
    send(web, "evaluateJavaScript:inFrame:inContentWorld:completionHandler:", void, .{ string(@ptrCast(js.written().ptr)), @as(?*Id, null), world, @as(?*Id, null) });
}

io: std.Io,
profile_root: []const u8,
catalog: @import("catalog.zig"),
pending: ?Action = null,
batch_ready: bool = false,
entries: []@import("library.zig").Entry = &.{},

extern "objc" fn sel_registerName([*:0]const u8) *anyopaque;
extern "objc" fn objc_lookUpClass([*:0]const u8) ?*Class;
extern "objc" fn objc_allocateClassPair(*Class, [*:0]const u8, usize) ?*Class;
extern "objc" fn objc_registerClassPair(*Class) void;
extern "objc" fn class_addMethod(*Class, *anyopaque, *const anyopaque, [*:0]const u8) bool;
extern "objc" fn objc_setAssociatedObject(*Id, *const anyopaque, ?*Id, usize) void;
extern "objc" fn objc_getAssociatedObject(*Id, *const anyopaque) ?*Id;

var context_key: u8 = 0;

fn class(comptime name: []const u8) *Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

fn receive(handler: *Id, _: *anyopaque, _: *Id, message: *Id) callconv(.c) void {
    const context = objc_getAssociatedObject(handler, &context_key) orelse return;
    const self = send(context, "pointerValue", *Bridge, .{});

    const frame = send(message, "frameInfo", *Id, .{});
    if (!send(frame, "isMainFrame", bool, .{})) return;
    const body = send(message, "body", *Id, .{});
    if (!send(body, "isKindOfClass:", bool, .{class("NSString")})) return;
    const n = send(body, "lengthOfBytesUsingEncoding:", usize, .{@as(usize, 4)}); // UTF-8
    if (n > 2048) return;
    const bytes = send(body, "UTF8String", ?[*]const u8, .{}) orelse return;
    if (std.mem.eql(u8, bytes[0..n], "{\"action\":\"batch_ready\"}")) {
        self.batch_ready = true;
        return;
    }
    if (std.mem.startsWith(u8, bytes[0..n], "collections:")) {
        const web = send(message, "webView", ?*Id, .{}) orelse return;
        self.collections(web, bytes["collections:".len..n]);
        return;
    }
    const action = Action.decode(bytes[0..n]) orelse return;
    if (action == .add_favorite or action == .remove_favorite) {
        const favorite = action == .add_favorite;
        const row = if (favorite) action.add_favorite else action.remove_favorite;
        if (row >= self.entries.len) return;
        const hash = self.entries[row].content_hash;
        @import("library_preferences.zig").setFavorite(hash, favorite);
        for (self.entries) |*other| {
            if (std.mem.eql(u8, hash, other.content_hash)) other.favorite = favorite;
        }
        return;
    }
    if (action == .choose_cover) {
        const choice = action.choose_cover;
        if (choice.row >= self.entries.len) return;
        const entry = self.entries[choice.row];
        if (entry.kind != .patch or choice.id > entry.cover_images.len) return;
        var buf: [64]u8 = undefined;
        const key = string(std.fmt.bufPrintZ(&buf, "ZazaCover:{s}", .{entry.content_hash}) catch return);
        const prefs = send(class("NSUserDefaults"), "standardUserDefaults", *Id, .{});
        const name = if (choice.id > 0) @import("library_cover.zig").imageName(entry.cover_images[choice.id - 1]) else null;
        if (name) |value| {
            const owned = std.heap.page_allocator.dupeZ(u8, value) catch return;
            defer std.heap.page_allocator.free(owned);
            send(prefs, "setObject:forKey:", void, .{ string(owned), key });
        } else send(prefs, "removeObjectForKey:", void, .{key});
        for (self.entries) |*other| {
            if (other.kind == .patch and std.mem.eql(u8, entry.content_hash, other.content_hash)) other.setCover(name);
        }
        return;
    }
    if (action == .assign_rhdn) {
        const match = action.assign_rhdn;
        if (match.row >= self.entries.len) return;
        const patch = self.entries[match.row];
        if (patch.kind != .patch) return;
        const hash = patch.content_hash;
        const prefs = send(class("NSUserDefaults"), "standardUserDefaults", *Id, .{});
        var buf: [64]u8 = undefined;
        const key = string(std.fmt.bufPrintZ(&buf, "ZazaRHDN:{s}", .{hash}) catch return);
        if (match.id == 0) send(prefs, "removeObjectForKey:", void, .{key}) else send(prefs, "setInteger:forKey:", void, .{ @as(isize, match.id), key });
        for (self.entries) |*entry| {
            if (entry.kind == .patch and std.mem.eql(u8, entry.content_hash, hash)) entry.rhdn_id = match.id;
        }
        return;
    }
    if (self.pending == null) self.pending = action;
}

fn collections(self: *Bridge, web: *Id, json: []const u8) void {
    const Groups = @import("collections.zig");
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = std.json.parseFromSliceLeaky(Groups.Request, a, json, .{}) catch return;
    const hash = if (req.row) |i| (if (i < self.entries.len) self.entries[i].content_hash else null) else null;
    const store = &@import("../desktop/preferences.zig").user;
    var message: ?[]const u8 = null;
    const groups = Groups.apply(a, store, req, hash) catch |err| failed: {
        message = switch (err) {
            error.CollectionExists => "A collection with that name already exists.",
            error.InvalidCollectionName => "Choose a shorter, nonempty collection name.",
            error.CollectionMissing, error.PreferencesChanged => "Collections changed in another window. Try again.",
            else => "Could not read or save collections.",
        };
        break :failed Groups.apply(a, store, .{ .op = .list }, null) catch null;
    };
    const js = std.fmt.allocPrintSentinel(a, "globalThis.libraryCollectionsReply?.({f},{f})", .{
        std.json.fmt(groups, .{}), std.json.fmt(message, .{}),
    }, 0) catch return;
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    send(web, "evaluateJavaScript:inFrame:inContentWorld:completionHandler:", void, .{ string(js), @as(?*Id, null), world, @as(?*Id, null) });
}

// Requests address a catalog asset or scanned face. The page cannot supply a filesystem path.
fn startArt(handler: *Id, _: *anyopaque, _: *Id, task: *Id) callconv(.c) void {
    deliverArt(handler, task) catch {
        const failure = send(class("NSError"), "errorWithDomain:code:userInfo:", *Id, .{ string("NSURLErrorDomain"), @as(isize, -1100), @as(?*Id, null) });
        send(task, "didFailWithError:", void, .{failure});
    };
}

fn deliverArt(handler: *Id, task: *Id) !void {
    const context = objc_getAssociatedObject(handler, &context_key) orelse return error.NoLibrary;
    const self = send(context, "pointerValue", *Bridge, .{});
    const request = send(task, "request", *Id, .{});
    const url = send(request, "URL", *Id, .{});
    const absolute = send(url, "absoluteString", *Id, .{});
    const address = std.mem.span(send(absolute, "UTF8String", [*:0]const u8, .{}));
    const catalog_prefix = "zaza-art://catalog/";
    if (std.mem.startsWith(u8, address, catalog_prefix)) {
        const path = address[catalog_prefix.len..];
        const label = std.mem.startsWith(u8, path, "labels/") and std.mem.endsWith(u8, path, ".jpg");
        const data = if (label)
            try self.catalog.labelBytes(self.io, std.heap.page_allocator, path["labels/".len .. path.len - 4])
        else
            try self.catalog.imageBytes(std.heap.page_allocator, path);
        defer std.heap.page_allocator.free(data);
        const bytes = send(class("NSData"), "dataWithBytes:length:", *Id, .{ data.ptr, data.len });
        return finishArt(task, url, bytes, if (label) string("image/jpeg") else string("image/png"));
    }
    const prefix = "zaza-art://library/";
    if (!std.mem.startsWith(u8, address, prefix)) return error.BadAddress;
    const route = address[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, route, '/') orelse return error.BadAddress;
    const row = try std.fmt.parseInt(usize, route[0..slash], 10);
    if (row >= self.entries.len) return error.BadRow;
    const entry = self.entries[row];
    const key = route[slash + 1 ..];
    const cover = @import("library_cover.zig");
    var bytes: *Id = undefined;
    var mime: *objc.foundation.String = undefined;
    if (entry.can_continue and std.mem.eql(u8, key, "session")) {
        const a = std.heap.page_allocator;
        const path = try @import("../desktop/last_session.zig").gamePath(a, self.profile_root, entry.content_hash, .png);
        defer a.free(path);
        const data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(256 * 1024));
        defer a.free(data);
        bytes = send(class("NSData"), "dataWithBytes:length:", *Id, .{ data.ptr, data.len });
        mime = string("image/png");
    } else if (std.mem.startsWith(u8, key, "cover-")) {
        const i = try std.fmt.parseInt(usize, key[6..], 10);
        if (i >= entry.cover_images.len) return error.MissingArt;
        const src = entry.cover_images[i];
        const data = try src.read(self.io, std.heap.page_allocator, cover.max_bytes);
        defer std.heap.page_allocator.free(data);
        bytes = send(class("NSData"), "dataWithBytes:length:", *Id, .{ data.ptr, data.len });
        mime = string(cover.mime(src.name()) orelse return error.MissingArt);
    } else {
        const face = std.meta.stringToEnum(@import("library.zig").Face, key) orelse return error.BadFace;
        const path = entry.overrides.get(face) orelse return error.MissingArt;
        bytes = send(class("NSData"), "dataWithContentsOfFile:options:error:", ?*Id, .{ string(path), @as(usize, 1), @as(?*Id, null) }) orelse return error.MissingArt;
        mime = string(cover.mime(path) orelse return error.MissingArt);
    }
    finishArt(task, url, bytes, mime);
}

fn finishArt(task: *Id, url: *Id, bytes: *Id, mime: *objc.foundation.String) void {
    const length = send(bytes, "length", usize, .{});
    const response = send(send(class("NSURLResponse"), "alloc", *Id, .{}), "initWithURL:MIMEType:expectedContentLength:textEncodingName:", *Id, .{ url, mime, length, @as(?*Id, null) });
    defer response.release();
    send(task, "didReceiveResponse:", void, .{response});
    send(task, "didReceiveData:", void, .{bytes});
    send(task, "didFinish", void, .{});
}

// Each local read completes in startArt, with no outstanding asynchronous callback.
fn stopArt(_: *Id, _: *anyopaque, _: *Id, _: *Id) callconv(.c) void {}

fn handlerClass() !*Class {
    const name = "ZazaLibraryMessageHandler";
    if (objc_lookUpClass(name)) |cls| return cls;
    const cls = objc_allocateClassPair(class("NSObject"), name, 0) orelse return error.BridgeUnavailable;
    if (!class_addMethod(cls, sel_registerName("userContentController:didReceiveScriptMessage:"), &receive, "v@:@@")) return error.BridgeUnavailable;
    if (!class_addMethod(cls, sel_registerName("webView:startURLSchemeTask:"), &startArt, "v@:@@")) return error.BridgeUnavailable;
    if (!class_addMethod(cls, sel_registerName("webView:stopURLSchemeTask:"), &stopArt, "v@:@@")) return error.BridgeUnavailable;
    objc_registerClassPair(cls);
    return cls;
}

pub fn install(self: *Bridge, config: *Id) !void {
    const controller = send(config, "userContentController", *Id, .{});
    const handler = send(try handlerClass(), "new", *Id, .{});
    defer handler.release();
    const context = send(class("NSValue"), "valueWithPointer:", *Id, .{self});
    objc_setAssociatedObject(handler, &context_key, context, 1); // retain nonatomic
    send(config, "setURLSchemeHandler:forURLScheme:", void, .{ handler, string("zaza-art") });
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    send(controller, "addScriptMessageHandler:contentWorld:name:", void, .{ handler, world, string("zaza") });
    // Only the injected main-frame script sees the message handler. Shelf markup needs no script permission.
    const script =
        \\if (location.origin === 'https://library.zaza.invalid') {
        \\  document.addEventListener('click', event => {
        \\    const button = event.target.closest('button[data-action]');
        \\    if (!button) return;
        \\    const message = { action: button.dataset.action };
        \\    if (button.hasAttribute('data-row')) message.row = Number(button.dataset.row);
        \\    window.webkit.messageHandlers.zaza.postMessage(JSON.stringify(message));
        \\  });
        \\}
    ;
    var source: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer source.deinit();
    try source.writer.writeAll(script ++ "\nconst rhdnCatalog = ");
    try self.catalog.writeHackList(&source.writer);
    try source.writer.writeAll(";\n" ++ @embedFile("library_collections.js") ++ "\n" ++ @embedFile("library_carousel.js") ++ "\n" ++
        @embedFile("library_controller.js"));
    const js = try source.toOwnedSliceSentinel(0);
    defer std.heap.page_allocator.free(js);
    const user_script = send(send(class("WKUserScript"), "alloc", *Id, .{}), "initWithSource:injectionTime:forMainFrameOnly:inContentWorld:", *Id, .{ string(js), @as(isize, 0), true, world });
    defer user_script.release();
    send(controller, "addUserScript:", void, .{user_script});
}

pub fn uninstall(config: *Id) void {
    const controller = send(config, "userContentController", *Id, .{});
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    send(controller, "removeScriptMessageHandlerForName:contentWorld:", void, .{ string("zaza"), world });
}
