const std = @import("std");
const Theme = @import("../palette.zig");
const gtk = @import("gtk.zig");
const O = gtk.Object;
const world = "zaza";
const alloc = std.heap.page_allocator;
var parent: ?O = null;
pub fn currentWindow() ?O {
    return parent;
}

pub var gamepad: ?*const @import("../linux_gamepad.zig").Listener = null;

pub const Host = struct {
    window: O,
    web: O,
    manager: O,
    closed: bool = false,
    message: ?[:0]u8 = null,
    dropped: ?[]u8 = null,
    handler: c_ulong = 0,
    termination_handler: c_ulong = 0,
    timer: c_uint = 0,
    shelf: bool = false,
    outputs: ?*@import("../linux_audio_outputs.zig") = null,
    controller_session: ?u32 = null,
    last_physical: ?u64 = null,
    previous_buttons: u10 = 0,
    previous: ?O,
    confirm_close: bool = false,
    standalone: bool = false,

    fn close(_: O, self: *Host) callconv(.c) c_int {
        if (self.confirm_close) {
            self.evalPage("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',cancelable:true}))");
            return 1;
        }
        self.closed = true;
        return 1;
    }
    fn terminated(_: O, _: c_int, self: *Host) callconv(.c) void {
        std.log.err("The WebKit process stopped unexpectedly", .{});
        self.closed = true;
    }
    fn receive(_: O, value: O, self: *Host) callconv(.c) void {
        const raw = gtk.api.jsc_value_to_string(value);
        defer gtk.api.g_free(raw);
        if (self.message == null) self.message = alloc.dupeZ(u8, std.mem.span(raw)) catch {
            self.closed = true;
            return;
        };
    }

    pub fn init(self: *Host, title: [:0]const u8, width: c_int, height: c_int, script: [:0]const u8) !void {
        return self.create(title, width, height, script, false);
    }

    /// Independent windows must not become parents of subsequent modal dialogs.
    pub fn initStandalone(self: *Host, title: [:0]const u8, width: c_int, height: c_int, script: [:0]const u8) !void {
        return self.create(title, width, height, script, true);
    }

    fn create(self: *Host, title: [:0]const u8, width: c_int, height: c_int, script: [:0]const u8, standalone: bool) !void {
        try gtk.init();
        const api = gtk.api;
        const web = api.webkit_web_view_new();
        const win = api.gtk_window_new();
        const manager = api.webkit_web_view_get_user_content_manager(web);
        self.* = .{ .web = web, .window = win, .manager = manager, .previous = if (standalone) null else parent, .standalone = standalone };
        if (!standalone) parent = win;
        errdefer self.deinit();
        api.gtk_window_set_child(win, web);
        api.gtk_window_set_title(win, title);
        api.gtk_window_set_icon_name(win, "zaza");
        api.gtk_window_set_default_size(win, width, height);
        if (self.previous) |p| {
            api.gtk_window_set_transient_for(win, p);
            api.gtk_window_set_modal(win, 1);
        }
        _ = gtk.connect(win, "close-request", @ptrCast(&close), self);
        self.termination_handler = gtk.connect(web, "web-process-terminated", @ptrCast(&terminated), self);
        self.handler = gtk.connect(manager, "script-message-received::zaza", @ptrCast(&receive), self);
        if (api.webkit_user_content_manager_register_script_message_handler(manager, "zaza", world) == 0) return error.MessageHandlerUnavailable;
        // Top frame only, document start. Shelf HTML has no script permission.
        const js = api.webkit_user_script_new_for_world(script.ptr, 1, 0, world, null, null);
        defer api.webkit_user_script_unref(js);
        api.webkit_user_content_manager_add_script(manager, js);
    }
    pub fn acceptFiles(self: *Host) void {
        const api = gtk.api;
        const target = api.gtk_drop_target_new(api.gdk_file_list_get_type(), 1); // GDK_ACTION_COPY
        api.gtk_event_controller_set_propagation_phase(target, 1); // Capture before WebKit.
        _ = gtk.connect(target, "drop", @ptrCast(&drop), self);
        api.gtk_widget_add_controller(self.window, target);
    }
    fn drop(_: O, value: O, _: f64, _: f64, self: *Host) callconv(.c) c_int {
        if (!self.shelf or self.dropped != null or self.message != null) return 0;
        const files = gtk.api.gdk_file_list_get_files(gtk.api.g_value_get_boxed(value) orelse return 0) orelse return 0;
        if (files.next != null) return 0;
        const path = gtk.api.g_file_get_path(files.file) orelse return 0;
        defer gtk.api.g_free(path);
        if (@import("linux_drop").kind(std.mem.span(path)) == null) return 0;
        self.dropped = alloc.dupe(u8, std.mem.span(path)) catch return 0;
        return 1;
    }
    pub fn deinit(self: *Host) void {
        if (!self.standalone) parent = self.previous;
        if (self.timer != 0) _ = gtk.api.g_source_remove(self.timer);
        gtk.api.g_signal_handler_disconnect(self.web, self.termination_handler);
        gtk.api.g_signal_handler_disconnect(self.manager, self.handler);
        gtk.api.gtk_window_destroy(self.window);
        if (self.message) |m| alloc.free(m);
        if (self.dropped) |path| alloc.free(path);
    }
    pub fn load(self: *Host, html: [*:0]const u8, origin: ?[*:0]const u8) void {
        self.shelf = origin != null;
        if (!self.standalone and self.timer == 0 and (gamepad != null or self.outputs != null)) self.timer = gtk.api.g_timeout_add(20, @ptrCast(&poll), self);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const styled = style(a, html) catch html;
        gtk.api.webkit_web_view_load_html(self.web, styled, origin);
        gtk.api.gtk_window_present(self.window);
    }
    fn style(a: std.mem.Allocator, html: [*:0]const u8) ![*:0]const u8 {
        const themes = try Theme.catalog(a);
        const css = try Theme.css(a, themes.get(Theme.preference()) orelse .{});
        return (try std.fmt.allocPrintSentinel(a, "{s}<style id=zaza-appearance>{s}</style>", .{ std.mem.span(html), css }, 0)).ptr;
    }

    pub fn theme(self: *Host, palette: Theme.Palette) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        self.evalPage(try std.fmt.allocPrintSentinel(a, "document.getElementById('zaza-appearance')?.replaceChildren({f})", .{std.json.fmt(try Theme.css(a, palette), .{})}, 0));
    }

    fn updateOutputs(self: *Host) !void {
        const outputs = self.outputs orelse return;
        if (!outputs.changed.load(.acquire)) return;
        try outputs.refresh();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        self.evalPage(try std.fmt.allocPrintSentinel(a, "updateOutputs({f})", .{std.json.fmt(try outputs.items(a), .{})}, 0));
    }

    fn poll(self: *Host) callconv(.c) c_int {
        self.updateOutputs() catch |err| std.log.warn("Refreshing audio outputs ({s})", .{@errorName(err)});
        const pad = gamepad orelse return 1;
        const buttons = pad.sample();
        const pressed = buttons & ~self.previous_buttons;
        self.previous_buttons = buttons;
        const focused = parent == self.window and gtk.api.gtk_window_is_active(self.window) != 0;
        const Button = @import("libzaza").input.Button;
        inline for (comptime std.enums.values(Button)) |button| {
            if (focused and pressed & button.mask() != 0) {
                const command = comptime switch (button) {
                    .left => "previous",
                    .right => "next",
                    .a => "play",
                    .b => "back",
                    .l => "collection",
                    .r => "sort",
                    .select => "favorite",
                    else => @tagName(button),
                };
                if (self.shelf) self.eval("globalThis.libraryController?.('" ++ command ++ "')") else self.evalPage("globalThis.dialogGamepad?.('" ++ @tagName(button) ++ "')");
            }
        }
        // Dispatch navigation first. A binding capture consumes the press
        // before updateController can finish the assignment and clear it.
        if (self.controller_session) |session| {
            const held = if (focused) pad.physical.load(.acquire) else 0;
            const connected = pad.connected.load(.acquire);
            const state = @as(u64, held) | (@as(u64, @intFromBool(connected)) << 32) | (@as(u64, @intFromBool(focused)) << 33);
            if (self.last_physical != state) {
                var buffer: [256]u8 = undefined;
                const name: ?[]const u8 = if (connected) "Linux game controller" else null;
                const js = std.fmt.bufPrintZ(&buffer, "updateController({f})", .{std.json.fmt(.{ .session = session, .held = held, .focused = focused, .name = name, .apple = false }, .{})}) catch return 1;
                self.evalPage(js);
                self.last_physical = state;
            }
        }
        return 1;
    }
    pub fn evalPage(self: *Host, js: [:0]const u8) void {
        gtk.api.webkit_web_view_evaluate_javascript(self.web, js.ptr, @intCast(js.len), null, null, null, null, null);
    }
    pub fn eval(self: *Host, js: [:0]const u8) void {
        gtk.api.webkit_web_view_evaluate_javascript(self.web, js.ptr, @intCast(js.len), world, null, null, null, null);
    }
    pub fn next(self: *Host) ?[:0]u8 {
        while (!self.closed and self.message == null and self.dropped == null) _ = gtk.api.g_main_context_iteration(null, 1);
        const msg = self.message;
        self.message = null;
        return msg;
    }
};

pub const title_script =
    \\document.addEventListener('DOMContentLoaded', () => {
    \\  if (!document.querySelector('title')) document.head.append(document.createElement('title'));
    \\  const title = document.querySelector('title');
    \\  new MutationObserver(() => window.webkit.messageHandlers.zaza.postMessage(title.textContent))
    \\    .observe(title, {childList:true,subtree:true,characterData:true});
    \\});
;
pub const dialog_script = title_script ++
    \\document.addEventListener('keydown', event => {
    \\  if (event.key === 'Escape' && !event.defaultPrevented && !document.querySelector('dialog[open]'))
    \\    document.title = 'cancel';
    \\});
;
pub const Size = struct { width: c_int, height: c_int };

pub fn run(a: std.mem.Allocator, title: [:0]const u8, size: Size, html: [*:0]const u8, prefix: []const u8) !?[:0]u8 {
    var host: Host = undefined;
    try host.init(title, size.width, size.height, dialog_script);
    defer host.deinit();
    return dialog(&host, a, html, prefix);
}

pub fn dialog(host: *Host, a: std.mem.Allocator, html: [*:0]const u8, prefix: []const u8) !?[:0]u8 {
    const styled = try std.fmt.allocPrintSentinel(alloc, "{s}<style>{s}</style><script>{s}</script>", .{ std.mem.span(html), @embedFile("../appearance.css"), @embedFile("dialog_gamepad.js") }, 0);
    defer alloc.free(styled);
    host.load(styled, null);
    while (host.next()) |msg| {
        defer alloc.free(msg);
        if (std.mem.eql(u8, msg, "cancel")) break;
        if (std.mem.startsWith(u8, msg, prefix)) return try a.dupeZ(u8, msg[prefix.len..]);
    }
    return null;
}
