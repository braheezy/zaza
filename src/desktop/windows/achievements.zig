const std = @import("std");
const Client = @import("../achievements.zig");
const Session = @import("../game_session.zig");
const a = std.heap.page_allocator;
const Sound = @import("../achievement_sound.zig");
const Prefs = @import("../preferences.zig");
const mac = @import("builtin").os.tag == .macos;

pub const Credentials = struct {
    user: [:0]u8,
    password: [:0]u8,

    pub fn init(user: []const u8, password: []const u8) !Credentials {
        if (user.len == 0 or password.len == 0) return error.EnterUsernameAndPassword;
        const name = try a.dupeZ(u8, user);
        errdefer a.free(name);
        return .{ .user = name, .password = try a.dupeZ(u8, password) };
    }

    pub fn deinit(self: Credentials) void {
        a.free(self.user);
        std.crypto.secureZero(u8, self.password);
        a.free(self.password);
    }
};

pub fn prompt() !?Credentials {
    return if (@import("builtin").os.tag == .macos)
        @import("../macos_menu.zig").achievementLogin()
    else
        linuxLogin();
}

pub fn signIn(session: *Session, io: std.Io, credentials: Credentials) !void {
    if (session.needsLogin()) {
        const client = try Client.login(session.gpa, io, session.machine, credentials.user, credentials.password);
        session.disconnect();
        session.attachAccount(client);
    }
}

fn linuxLogin() !?Credentials {
    var host: @import("linux_web.zig").Host = undefined;
    // Use WebKit's isolated message handler directly. The generic dialog
    // bridge would put the password in the document title.
    try host.init("RetroAchievements", 410, 300,
        \\document.addEventListener('submit', e => {
        \\  e.preventDefault();
        \\  window.webkit.messageHandlers.zaza.postMessage(document.querySelector('#user').value+'\n'+document.querySelector('#password').value);
        \\});
        \\document.addEventListener('keydown', e => { if(e.key==='Escape') window.webkit.messageHandlers.zaza.postMessage(''); });
    );
    defer host.deinit();
    host.load(
        \\<!doctype html><html lang=en><meta charset=utf-8><meta name=color-scheme content="light dark">
        \\<style>body{font:14px system-ui;margin:22px}input{display:block;width:100%;margin:4px 0 12px}input,button{font:inherit}</style>
        \\<p>Zaza saves a login token in your keyring for automatic sign-in. RetroAchievements receives the ROM hash, activity and unlocks.</p>
        \\<form autocomplete=off><label>Username<input id=user autofocus required></label>
        \\<label>Password<input type=password id=password required></label><button>Sign in</button></form>
    , null);
    const msg = host.next() orelse return null;
    defer a.free(msg);
    defer std.crypto.secureZero(u8, msg);
    const split = std.mem.indexOfScalar(u8, msg, '\n') orelse return null;
    return try Credentials.init(msg[0..split], msg[split + 1 ..]);
}

const document = @embedFile("achievements.html");
const Native = if (@import("builtin").os.tag == .macos) Mac else Linux;

pub const Panel = struct {
    native: Native = undefined,
    visible: bool = false,
    ready: bool = false,
    next_update: i96 = 0,
    last: ?u64 = null,
    settings_action: Command = .none,
    unlocked: bool = false,
    choosing: bool = false,

    pub fn open(self: *Panel, parent: anytype) !void {
        if (!self.visible) {
            try self.native.init(parent);
            self.visible = true;
        }
        self.native.present();
    }

    pub fn close(self: *Panel) void {
        if (!self.visible) return;
        self.native.deinit();
        self.* = .{};
    }

    pub fn poll(self: *Panel, session: *Session, now: i96) void {
        const client = session.achievements orelse return self.close();
        if (client.sound_pending) {
            client.sound_pending = false;
            self.unlocked = true;
        }
        if (!self.visible or self.choosing) return;
        const command = self.native.command(client);
        switch (command) {
            .close => return self.close(),
            .scores => {
                self.native.eval("document.title='ra:ready'");
                self.next_update = 0;
            },
            .retry => {
                self.native.eval("document.title='ra:ready'");
                client.retryNow();
                self.next_update = 0;
            },
            .out => {
                self.native.eval("document.title='ra:ready'");
                session.signOut();
                return;
            },
            .ready => {
                if (!self.ready) self.settings_action = .ready;
                self.ready = true;
            },
            .hardcore, .softcore, .silent, .chime, .custom, .choose, .preview, .low, .medium, .high, .full => {
                self.native.eval("document.title='ra:ready'");
                self.settings_action = command;
            },
            .on => client.overlay_enabled = true,
            .off => {
                client.overlay_enabled = false;
                client.notice_count = 0;
                client.notice_until = 0;
            },
            .none => {},
        }
        if (!self.ready or now < self.next_update) return;
        self.next_update = now + 750 * std.time.ns_per_ms;
        self.refresh(client) catch |err| std.log.warn("Achievement list refresh failed ({s})", .{@errorName(err)});
    }

    // File pickers run a nested UI loop. Always release the game lock first.
    pub fn serviceSettings(self: *Panel, app: anytype) void {
        if (self.choosing or (self.settings_action == .none and !self.unlocked)) return;
        const action = self.settings_action;
        self.settings_action = .none;
        const unlocked = self.unlocked;
        self.unlocked = false;
        const message = self.applySettings(app, action, unlocked) catch |err| switch (err) {
            error.InvalidWav, error.UnsupportedWav => "Choose a mono or stereo PCM or float WAV.",
            error.TooLong, error.StreamTooLong => "Choose a WAV up to 5 seconds and 8 MB.",
            error.NoPlaybackDevice => "Audio output unavailable.",
            error.Muted => "Unmute Zaza to preview the sound.",
            error.FileNotFound, error.NoWav => "WAV unavailable. Choose another file.",
            else => "Couldn’t update settings.",
        };
        if (!self.visible or (action == .none and message.len == 0)) return;
        const settings = Sound.Settings.load();
        const js = std.fmt.allocPrintSentinel(a, "panelSettings({d},{d},{f},{f},{},{})", .{
            @intFromEnum(settings.mode), settings.volume, std.json.fmt(std.fs.path.basename(settings.path.slice()), .{}), std.json.fmt(message, .{}), Prefs.user.hardcore(), Prefs.hardcore_approved,
        }, 0) catch return;
        defer a.free(js);
        self.native.eval(js);
    }

    fn applySettings(self: *Panel, app: anytype, action: Command, unlocked: bool) ![]const u8 {
        switch (action) {
            .hardcore, .softcore => if (Prefs.hardcore_approved) try Prefs.saveNumber(null, "achievement_hardcore", @intFromBool(action == .hardcore)),
            .choose => {
                self.choosing = true;
                defer self.choosing = false;
                const path = if (mac)
                    @import("../macos_menu.zig").chooseFile(.wav) orelse return ""
                else
                    try Linux.gtk.choose(a, self.native.host.window, "Choose Achievement Sound", .wav) orelse return "";
                defer if (!mac) a.free(path);
                try Sound.Settings.choose(path);
            },
            .silent, .chime, .custom => try Prefs.saveNumber(null, "achievement_sound", switch (action) {
                .silent => 0,
                .chime => 1,
                .custom => 2,
                else => unreachable,
            }),
            .low, .medium, .high, .full => try Prefs.saveNumber(null, "achievement_volume", switch (action) {
                .low => 25,
                .medium => 50,
                .high => 75,
                .full => 100,
                else => unreachable,
            }),
            else => {},
        }
        if (action == .silent or action == .chime or action == .custom or action == .choose) {
            if (app.audio) |audio| audio.buffer.notification.invalidate();
        }
        if (!unlocked and action != .preview) return "";
        const settings = Sound.Settings.load();
        if (settings.mode == .off) return "";
        const audio = app.audio orelse return error.NoPlaybackDevice;
        if (audio.buffer.muted.load(.monotonic) or audio.buffer.volume.load(.monotonic) == 0) return error.Muted;
        try audio.buffer.notification.play(&settings, action == .preview);
        if (!mac and app.paused) {
            try audio.player.play();
            app.preview_running = true;
        }
        return "";
    }

    fn refresh(self: *Panel, client: *Client) !void {
        var body: std.Io.Writer.Allocating = .init(a);
        defer body.deinit();
        try client.markup(&body.writer);
        const hash = std.hash.Wyhash.hash(@intFromBool(client.overlay_enabled), body.written());
        if (self.last == hash) return;
        const js = try std.fmt.allocPrintSentinel(a, "updateList({f},{})", .{ std.json.fmt(body.written(), .{}), client.overlay_enabled }, 0);
        defer a.free(js);
        self.native.eval(js);
        self.last = hash;
    }
};

const Command = enum {
    none,
    ready,
    on,
    off,
    close,
    retry,
    scores,
    hardcore,
    softcore,
    silent,
    chime,
    custom,
    choose,
    preview,
    low,
    medium,
    high,
    full,
    out,

    fn parse(msg: []const u8, client: *Client) Command {
        const near = std.mem.startsWith(u8, msg, "ra:near:");
        if (client.ready and (near or std.mem.startsWith(u8, msg, "ra:top:"))) {
            const prefix: []const u8 = if (near) "ra:near:" else "ra:top:";
            const id = std.fmt.parseInt(u32, msg[prefix.len..], 10) catch return .none;
            client.boards.fetch(client.handle, id, near);
            return .scores;
        }
        if (!std.mem.startsWith(u8, msg, "ra:")) return .none;
        return std.meta.stringToEnum(Command, msg[3..]) orelse .none;
    }
};

const Linux = struct {
    const gtk = @import("gtk.zig");
    const web = @import("linux_web.zig");
    host: web.Host,

    fn init(self: *Linux, _: void) !void {
        try self.host.initStandalone("RetroAchievements", 420, 580, web.title_script ++
            \\document.addEventListener('DOMContentLoaded',()=>window.webkit.messageHandlers.zaza.postMessage('ra:ready'));
        );
        self.host.load(document, null);
    }
    fn present(self: *Linux) void {
        gtk.api.gtk_window_present(self.host.window);
    }
    fn command(self: *Linux, client: *Client) Command {
        // Service GTK without waiting or starving Mach's frame loop.
        for (0..12) |_| {
            if (gtk.api.g_main_context_iteration(null, 0) == 0) break;
        }
        if (self.host.closed) return .close;
        const msg = self.host.message orelse return .none;
        self.host.message = null;
        defer a.free(msg);
        return .parse(msg, client);
    }
    fn eval(self: *Linux, js: [:0]const u8) void {
        self.host.evalPage(js);
    }
    fn deinit(self: *Linux) void {
        self.host.deinit();
    }
};

const Mac = struct {
    const objc = @import("objc");
    const Id = objc.objc.Id;
    const send = objc.objc.msgSend;
    const string = objc.foundation.String.stringWithUTF8String;
    const Web = @import("macos_web.zig");
    panel: *Id,
    web: *Id,

    fn class(comptime name: []const u8) *objc.objc.Class {
        return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
    }
    fn init(self: *Mac, parent: *objc.app_kit.Window) !void {
        const bounds: objc.core_graphics.Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 420, .height = 580 } };
        const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ bounds, @as(usize, 1 | 2 | 8), @as(usize, 2), false });
        errdefer panel.release();
        send(panel, "setReleasedWhenClosed:", void, .{false});
        send(panel, "setHidesOnDeactivate:", void, .{false});
        send(panel, "setContentMinSize:", void, .{objc.app_kit.Size{ .width = 300, .height = 260 }});
        send(panel, "setTitle:", void, .{string("RetroAchievements")});
        @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
        const config = Web.newConfiguration();
        defer config.release();
        const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ bounds, config });
        defer web.release();
        send(panel, "setContentView:", void, .{web});
        @import("../interface_size.zig").sizePanel(panel, web);
        Web.placeBeside(panel, parent);
        try @import("../appearance.zig").load(web, document, null);
        self.* = .{ .panel = panel, .web = web };
    }
    fn present(self: *Mac) void {
        send(self.panel, "orderFront:", void, .{@as(?*Id, null)});
    }
    fn command(self: *Mac, client: *Client) Command {
        if (!send(self.panel, "isVisible", bool, .{})) return .close;
        const title = send(self.web, "title", ?*Id, .{}) orelse return .none;
        return .parse(std.mem.span(send(title, "UTF8String", [*:0]const u8, .{})), client);
    }
    fn eval(self: *Mac, js: [:0]const u8) void {
        send(self.web, "evaluateJavaScript:completionHandler:", void, .{ string(js), @as(?*Id, null) });
    }
    fn deinit(self: *Mac) void {
        send(self.panel, "close", void, .{});
        self.panel.release();
    }
};
