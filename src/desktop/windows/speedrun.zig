const std = @import("std");
const Timer = @import("../speedrun_timer.zig");
const Community = @import("../speedrun/community.zig");
const Account = @import("../speedrun/account.zig");
const Linked = @import("../speedrun/linked.zig");
const Draft = Timer.Draft;
const Download = @import("../speedrun/splits_download.zig");
const a = std.heap.page_allocator;
const mac = @import("builtin").os.tag == .macos;
const Native = if (mac) Mac else Linux;
const document = @embedFile("speedrun.html");

pub const Panel = struct {
    // macOS observes completed frames on the emulation thread. All native
    // window state stays on the UI thread; this mutex protects the timer.
    mutex: std.Io.Mutex = .init,
    timer: ?Timer = null,
    monitor: Timer.Monitor = .{},
    community: Community = .{},
    account: Account = .{},
    linked: Linked = .{},
    last_linked_revision: ?u64 = null,
    last_account_revision: ?u64 = null,
    download: Download = .{},
    last_community_revision: ?u64 = null,
    native: Native = undefined,
    visible: bool = false,
    choosing: bool = false,
    retry_requested: bool = false,
    next_update: i96 = 0,
    last_command: u64 = 0,
    generation: u64 = 0,
    status: []const u8 = "",

    pub fn open(self: *Panel, parent: anytype, io: std.Io, root: []const u8, identity: Timer.Autosplitter.Identity, title: []const u8) !void {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.timer == null) {
                self.timer = try Timer.open(io, root, identity, title);
                self.timer.?.monitor = &self.monitor;
            }
        }
        self.community.init(io, root, identity.hash, title) catch {
            self.community.status = "Could not open the community cache.";
        };
        if (!self.visible) {
            try self.native.init(parent);
            self.visible = true;
            self.next_update = 0;
            self.last_command = 0;
            self.last_community_revision = null;
            self.last_account_revision = null;
            self.last_linked_revision = null;
        }
        self.account.restore(io);
        self.native.present();
    }

    pub fn focused(self: *const Panel) bool {
        return if (mac) self.visible and self.native.focused() else false;
    }

    pub fn close(self: *Panel) void {
        if (self.visible) self.native.deinit();
        self.visible = false;
    }

    pub fn finish(self: *Panel, io: std.Io) void {
        self.finishGame(io);
        self.account.deinit(io);
    }

    pub fn finishGame(self: *Panel, io: std.Io) void {
        self.close();
        self.community.deinit(io);
        self.linked.deinit(io);
        self.download.cancel(io);
        self.last_community_revision = null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.timer) |*timer| timer.deinit();
        self.timer = null;
        self.monitor.clear();
        self.retry_requested = false;
        self.generation +%= 1;
        self.status = "";
    }

    pub fn action(self: *Panel, io: std.Io, kind: Timer.Action) void {
        if (self.choosing) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.timer) |*timer| {
            self.status = "";
            timer.action(kind) catch |err| {
                self.status = if (err == error.GameTimeUnavailable) "Enable a game-time autosplitter and let a frame run." else @errorName(err);
            };
            self.next_update = 0;
        }
    }

    pub fn canRetry(self: *const Panel) bool {
        return self.timer != null and !self.choosing;
    }

    pub fn requestRetry(self: *Panel) void {
        if (self.canRetry()) self.retry_requested = true;
    }

    pub fn takeRetryRequest(self: *Panel) bool {
        const requested = self.retry_requested;
        self.retry_requested = false;
        return requested and self.canRetry();
    }

    // Hosts call this only after the cartridge restart succeeds, before the
    // new session can commit a frame.
    pub fn didRetry(self: *Panel, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.timer) |*timer| {
            self.status = "";
            timer.retry() catch |err| {
                self.status = @errorName(err);
            };
            self.next_update = 0;
        }
    }

    pub fn observe(self: *Panel, io: std.Io, machine: *const @import("libzaza").Emulator, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.timer) |*timer| timer.observe(machine, epoch);
    }

    pub fn rebaseline(self: *Panel, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.timer) |*timer| timer.rebaseline();
    }

    pub fn poll(self: *Panel, io: std.Io, now: i96) void {
        self.community.poll(io, now);
        self.account.poll(io, now);
        self.linked.poll(io, now);
        self.finishDownload(io, now);
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.timer) |*timer| timer.flushAutosplitter() catch |err| {
                self.status = @errorName(err);
                timer.auto_save_pending = false;
            };
        }
        if (!self.visible or self.choosing) return;
        if (self.native.closed()) return self.close();
        if (self.native.command()) |message| {
            defer a.free(message);
            defer std.crypto.secureZero(u8, @constCast(message));
            self.handle(io, message) catch |err| {
                self.status = @errorName(err);
            };
            self.next_update = 0;
        }
        if (!self.visible or now < self.next_update) return;
        self.next_update = now + 100 * std.time.ns_per_ms;
        // Route metadata changes on the UI thread. Avoid holding the frame-path
        // mutex while replacing an asynchronous request.
        const link = if (self.timer) |*timer| timer.profiles.active().link else null;
        self.linked.sync(io, now, link, self.account.identity());
        const state = state: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const timer = if (self.timer) |*value| value else return;
            break :state timer.snapshot(a) catch return;
        };
        defer a.free(state);
        const community_json = if (self.last_community_revision != self.community.revision) self.community.snapshot(a) catch null else null;
        defer if (community_json) |bytes| a.free(bytes);
        const account_json = if (self.last_account_revision != self.account.revision) self.account.snapshot() catch null else null;
        defer if (account_json) |bytes| a.free(bytes);
        const linked_json = if (self.last_linked_revision != self.linked.revision) self.linked.snapshot() catch null else null;
        defer if (linked_json) |bytes| a.free(bytes);
        const js = std.fmt.allocPrintSentinel(a, "update({s},{f},{d},{s},{},{s},{s})", .{ state, std.json.fmt(self.status, .{}), self.last_command, community_json orelse "null", self.download.busy(), account_json orelse "null", linked_json orelse "null" }, 0) catch return;
        defer a.free(js);
        self.native.eval(js);
        if (community_json != null) self.last_community_revision = self.community.revision;
        if (account_json != null) self.last_account_revision = self.account.revision;
        if (linked_json != null) self.last_linked_revision = self.linked.revision;
    }

    fn finishDownload(self: *Panel, io: std.Io, now: i96) void {
        const result = self.download.poll(io, now) orelse return;
        self.next_update = 0;
        if (result.failure) |err| {
            self.status = switch (err) {
                error.SplitDownloadTimedOut => "Split download timed out.",
                error.SplitFileTooLarge => "The split file exceeds 32 MiB.",
                else => "Could not download splits. Check the direct HTTPS file URL.",
            };
            return;
        }
        const bytes = result.bytes orelse return;
        defer a.free(bytes);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const timer = if (self.timer) |*value| value else return;
        timer.importForProfile(result.ticket.profile, result.ticket.revision, bytes, result.ticket.route_only) catch |err| {
            self.status = if (err == error.StaleSplitDownload) "The profile or attempt changed during the download. Import again." else @errorName(err);
            return;
        };
        self.status = "Splits imported.";
    }

    const ProfileAction = enum { profile_switch, profile_create, profile_rename, profile_create_community, profile_link_community, profile_unlink, profile_browse };

    fn exportDraft(self: *Panel, io: std.Io, form: Draft.Form) !void {
        const runner = self.account.identity() orelse return error.SpeedrunAccountRequired;
        const bytes = bytes: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const timer = if (self.timer) |*value| value else return error.NoCompletedRun;
            const completed = timer.latestCompletion() orelse return error.NoCompletedRun;
            const metadata = self.linked.metadata(completed.link) orelse return error.SubmissionRequirementsUnavailable;
            break :bytes try Draft.prepare(a, completed, runner, metadata, form, @import("build_info").revision);
        };
        defer a.free(bytes);
        const generation = self.generation;
        self.choosing = true;
        defer self.choosing = false;
        const path = if (mac)
            @import("../macos_menu.zig").chooseCapturePath(.run_draft) orelse return
        else
            (try Linux.gtk.saveAs(a, self.native.host.window, "Export Speedrun Draft", .run_draft, "Speedrun draft.json")) orelse return;
        defer if (!mac) a.free(path);
        if (generation != self.generation) return error.CompletedRunChanged;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const timer = if (self.timer) |*value| value else return error.CompletedRunChanged;
            const completed = timer.latestCompletion() orelse return error.CompletedRunChanged;
            if (completed.capture.attempt != form.attempt or completed.capture.finished_at_ms != form.finished_at_ms) return error.CompletedRunChanged;
        }
        try Draft.write(io, std.Io.Dir.cwd(), path, bytes);
        self.status = "Run draft exported.";
    }

    fn profileCommand(self: *Panel, io: std.Io, action_kind: ProfileAction, text: []const u8, profile_id: ?u32) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        const link = if (action_kind == .profile_create_community or action_kind == .profile_link_community) try self.community.selection(scratch) else null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const timer = if (self.timer) |*value| value else return;
        switch (action_kind) {
            .profile_switch => try timer.switchProfile(profile_id orelse return error.ProfileNotFound),
            .profile_create => try timer.createProfile(text, null),
            .profile_rename => try timer.renameProfile(text),
            .profile_create_community => try timer.createProfile(if (text.len != 0) text else try link.?.categoryLabel(scratch), link),
            .profile_link_community => try timer.linkProfile(link),
            .profile_unlink => try timer.linkProfile(null),
            .profile_browse => try self.community.start(io, .{ .action = .community_profile, .link = timer.profiles.active().link orelse return error.InvalidCommunitySelection }),
        }
    }

    fn handle(self: *Panel, io: std.Io, message: []const u8) !void {
        const prefix = "speedrun:";
        if (!std.mem.startsWith(u8, message, prefix)) return;
        const json = message[prefix.len..];
        const Request = struct { id: u64, action: []const u8, text: []const u8 = "", value: []const u8 = "", profile_id: ?u32 = null, route_only: bool = false, draft: ?Draft.Form = null };
        const parsed = try std.json.parseFromSlice(Request, a, json, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const request = parsed.value;
        defer if (std.mem.eql(u8, request.action, "account_connect")) std.crypto.secureZero(u8, @constCast(request.text));
        if (request.id <= self.last_command) return;
        self.last_command = request.id;
        self.status = "";
        if (std.mem.eql(u8, request.action, "retry")) {
            self.requestRetry();
            return;
        }
        if (std.mem.eql(u8, request.action, "run_mode")) {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.timer) |*timer| try timer.setRunMode(std.mem.eql(u8, request.value, "on"));
            return;
        }
        if (std.mem.eql(u8, request.action, "timing_method")) {
            const method = std.meta.stringToEnum(Timer.Profiles.TimingMethod, request.value) orelse return error.InvalidTimingMethod;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.timer) |*timer| try timer.setTimingMethod(method);
            return;
        }
        if (std.meta.stringToEnum(ProfileAction, request.action)) |action_kind| {
            try self.profileCommand(io, action_kind, request.text, request.profile_id);
            return;
        }
        if (std.mem.eql(u8, request.action, "import_url")) {
            const ticket = ticket: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const timer = if (self.timer) |*value| value else return;
                try timer.ensureIdle();
                break :ticket Download.Ticket{ .profile = timer.activeProfileId(), .revision = timer.route_revision, .route_only = request.route_only };
            };
            try self.download.start(io, request.text, ticket);
            return;
        }
        if (std.mem.eql(u8, request.action, "cancel_import")) {
            self.download.cancel(io);
            self.status = "Split download canceled.";
            return;
        }
        if (std.meta.stringToEnum(Community.Action, request.action)) |action_kind| {
            self.community.start(io, .{ .action = action_kind, .text = request.text, .value = request.value }) catch |err| {
                self.community.status = switch (err) {
                    error.CommunityRateLimited => "Speedrun.com rate limit reached. Try again in a minute.",
                    error.CommunityRequestInProgress => "A community request is already running.",
                    else => "Could not start the Speedrun.com request.",
                };
                self.community.revision +%= 1;
            };
            return;
        }
        if (std.mem.eql(u8, request.action, "account_connect")) {
            self.account.start(io, .connect, request.text);
            return;
        }
        if (std.mem.eql(u8, request.action, "account_restore")) {
            self.account.start(io, .restore, "");
            return;
        }
        if (std.mem.eql(u8, request.action, "account_disconnect")) {
            self.account.start(io, .disconnect, "");
            return;
        }
        if (std.mem.eql(u8, request.action, "account_auth_page")) {
            try self.native.openWebsite(Account.auth_url);
            return;
        }
        if (std.mem.eql(u8, request.action, "linked_refresh")) {
            self.linked.refresh();
            return;
        }
        if (std.mem.eql(u8, request.action, "pb_website")) {
            const result = self.linked.result() orelse return error.NoVerifiedPersonalBest;
            const pb = result.pb orelse return error.NoVerifiedPersonalBest;
            try self.native.openWebsite(pb.link);
            return;
        }
        if (std.mem.eql(u8, request.action, "draft_website")) {
            const timer = if (self.timer) |*value| value else return;
            const link = timer.profiles.active().link orelse return error.NoLinkedCategory;
            const metadata = self.linked.metadata(link) orelse return error.SubmissionRequirementsUnavailable;
            try self.native.openWebsite(metadata.website);
            return;
        }
        if (std.mem.eql(u8, request.action, "export_draft")) {
            self.exportDraft(io, request.draft orelse return error.InvalidRunDraft) catch |err| {
                self.status = switch (err) {
                    error.CompletedRunChanged => "The completed attempt changed. Review it again.",
                    error.ChoosePlatform => "Choose a platform for this run.",
                    error.InvalidVideoUrl => "Enter a valid video evidence URL if required.",
                    error.MissingRequiredTime => "Enter the measured time required by this category.",
                    error.MissingSubmissionVariable => "Select all required category variables.",
                    error.InvalidRunDateOrTime => "Check the date and measured times.",
                    error.SubmissionRequirementsUnavailable => "Refresh the linked category before exporting a draft.",
                    error.SpeedrunAccountRequired => "Connect your Speedrun.com account before exporting.",
                    else => @errorName(err),
                };
            };
            return;
        }
        if (std.mem.eql(u8, request.action, "community_show")) {
            self.last_community_revision = null;
            return;
        }
        if (std.mem.eql(u8, request.action, "community_website")) {
            try self.native.openWebsite(try self.community.website());
            return;
        }
        const importing = std.mem.eql(u8, request.action, "import");
        const exporting = std.mem.eql(u8, request.action, "export");
        const choosing_splitter = std.mem.eql(u8, request.action, "choose_autosplitter");
        if (importing or exporting or choosing_splitter) {
            const generation = self.generation;
            self.choosing = true;
            defer self.choosing = false;
            const path = if (mac)
                (if (choosing_splitter) @import("../macos_menu.zig").chooseFile(.autosplitter) else if (importing) @import("../macos_menu.zig").chooseFile(.lss) else @import("../macos_menu.zig").chooseCapturePath(.lss)) orelse return
            else
                (if (choosing_splitter) try Linux.gtk.choose(a, self.native.host.window, "Choose Autosplitter", .autosplitter) else if (importing) try Linux.gtk.choose(a, self.native.host.window, "Import LiveSplit Splits", .lss) else try Linux.gtk.saveAs(a, self.native.host.window, "Export LiveSplit Splits", .lss, "Splits.lss")) orelse return;
            defer if (!mac) a.free(path);
            if (generation != self.generation) return;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const timer = if (self.timer) |*value| value else return;
            if (choosing_splitter) try timer.importAutosplitter(path) else if (importing) try timer.importFile(path, request.route_only) else try timer.exportFile(path);
        } else {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const timer = if (self.timer) |*value| value else return;
            if (std.mem.eql(u8, request.action, "enable_autosplitter")) {
                try timer.enableAutosplitter(true);
            } else if (std.mem.eql(u8, request.action, "disable_autosplitter")) {
                try timer.enableAutosplitter(false);
            } else try timer.command(json);
        }
    }
};

const Linux = struct {
    const gtk = @import("gtk.zig");
    const web = @import("linux_web.zig");
    host: web.Host,

    fn init(self: *Linux, _: void) !void {
        // The isolated-world bridge reads the password field directly so the key
        // never appears in document.title or in a native window title.
        try self.host.initStandalone("Speedrun Timer", 360, 520,
            \\document.addEventListener('DOMContentLoaded', () => {
            \\  const title = document.querySelector('title');
            \\  new MutationObserver(() => {
            \\    if (title.textContent.startsWith('speedrun:')) window.webkit.messageHandlers.zaza.postMessage(title.textContent);
            \\  }).observe(title, {childList:true,subtree:true,characterData:true});
            \\});
            \\document.addEventListener('zaza-account-connect', event => {
            \\  const input = document.getElementById('accountKey');
            \\  if (event.target !== input) return;
            \\  const message = {id:Number(input.dataset.commandId),action:'account_connect',text:input.value};
            \\  input.value = '';
            \\  window.webkit.messageHandlers.zaza.postMessage('speedrun:'+JSON.stringify(message));
            \\});
        );
        self.host.load(document, null);
    }
    fn present(self: *Linux) void {
        gtk.api.gtk_window_present(self.host.window);
    }
    fn closed(self: *Linux) bool {
        for (0..12) |_| {
            if (gtk.api.g_main_context_iteration(null, 0) == 0) break;
        }
        return self.host.closed;
    }
    fn command(self: *Linux) ?[]const u8 {
        const message = self.host.message orelse return null;
        self.host.message = null;
        // The common panel command buffer is an ordinary (non-sentinel) slice.
        defer a.free(message);
        defer std.crypto.secureZero(u8, message);
        return a.dupe(u8, message) catch null;
    }
    fn eval(self: *Linux, js: [:0]const u8) void {
        self.host.evalPage(js);
    }
    fn openWebsite(_: *Linux, link: []const u8) !void {
        const uri = try a.dupeZ(u8, link);
        defer a.free(uri);
        const args = [_:null]?[*:0]const u8{ "xdg-open", uri.ptr };
        if (gtk.api.g_spawn_async(null, &args, null, 4, null, null, null, null) == 0) return error.CouldNotOpenWebsite;
    }
    fn deinit(self: *Linux) void {
        if (self.host.message) |message| std.crypto.secureZero(u8, message);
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
    handler: *Id,
    pending: ?[]u8 = null,

    const Class = objc.objc.Class;
    extern "objc" fn sel_registerName([*:0]const u8) *anyopaque;
    extern "objc" fn objc_lookUpClass([*:0]const u8) ?*Class;
    extern "objc" fn objc_allocateClassPair(*Class, [*:0]const u8, usize) ?*Class;
    extern "objc" fn objc_registerClassPair(*Class) void;
    extern "objc" fn class_addMethod(*Class, *anyopaque, *const anyopaque, [*:0]const u8) bool;
    extern "objc" fn objc_setAssociatedObject(*Id, *const anyopaque, ?*Id, usize) void;
    extern "objc" fn objc_getAssociatedObject(*Id, *const anyopaque) ?*Id;
    var context_key: u8 = 0;

    fn receive(handler: *Id, _: *anyopaque, _: *Id, message: *Id) callconv(.c) void {
        const context = objc_getAssociatedObject(handler, &context_key) orelse return;
        const self = send(context, "pointerValue", *Mac, .{});
        if (self.pending != null) return;
        const frame = send(message, "frameInfo", *Id, .{});
        if (!send(frame, "isMainFrame", bool, .{})) return;
        const body = send(message, "body", *Id, .{});
        if (!send(body, "isKindOfClass:", bool, .{class("NSString")})) return;
        const len = send(body, "lengthOfBytesUsingEncoding:", usize, .{@as(usize, 4)});
        if (len > 64 * 1024) return;
        const bytes = send(body, "UTF8String", ?[*]const u8, .{}) orelse return;
        if (!std.mem.startsWith(u8, bytes[0..len], "speedrun:")) return;
        // Defer native file pickers and timer mutations to the normal UI loop.
        self.pending = a.dupe(u8, bytes[0..len]) catch null;
    }

    fn handlerClass() !*Class {
        const name = "ZazaSpeedrunMessageHandler";
        if (objc_lookUpClass(name)) |registered| return registered;
        const cls = objc_allocateClassPair(class("NSObject"), name, 0) orelse return error.BridgeUnavailable;
        if (!class_addMethod(cls, sel_registerName("userContentController:didReceiveScriptMessage:"), &receive, "v@:@@")) return error.BridgeUnavailable;
        objc_registerClassPair(cls);
        return cls;
    }

    fn class(comptime name: []const u8) *objc.objc.Class {
        return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
    }
    fn init(self: *Mac, parent: *objc.app_kit.Window) !void {
        const bounds: objc.core_graphics.Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 360, .height = 520 } };
        const panel = send(send(class("NSPanel"), "alloc", *Id, .{}), "initWithContentRect:styleMask:backing:defer:", *Id, .{ bounds, @as(usize, 1 | 2 | 8), @as(usize, 2), false });
        errdefer panel.release();
        send(panel, "setReleasedWhenClosed:", void, .{false});
        send(panel, "setHidesOnDeactivate:", void, .{false});
        send(panel, "setContentMinSize:", void, .{objc.app_kit.Size{ .width = 290, .height = 260 }});
        send(panel, "setTitle:", void, .{string("Speedrun Timer")});
        @import("../player_windows.zig").setFullScreenRole(panel, .auxiliary);
        const config = Web.newConfiguration();
        defer config.release();
        const controller = send(config, "userContentController", *Id, .{});
        const handler = send(try handlerClass(), "new", *Id, .{});
        errdefer handler.release();
        const context = send(class("NSValue"), "valueWithPointer:", *Id, .{self});
        objc_setAssociatedObject(handler, &context_key, context, 1);
        send(controller, "addScriptMessageHandler:name:", void, .{ handler, string("speedrun") });
        errdefer {
            objc_setAssociatedObject(handler, &context_key, null, 1);
            send(controller, "removeScriptMessageHandlerForName:", void, .{string("speedrun")});
        }
        const web = send(send(class("WKWebView"), "alloc", *Id, .{}), "initWithFrame:configuration:", *Id, .{ bounds, config });
        defer web.release();
        send(panel, "setContentView:", void, .{web});
        _ = send(panel, "makeFirstResponder:", bool, .{web});
        @import("../interface_size.zig").sizePanel(panel, web);
        Web.placeBeside(panel, parent);
        self.* = .{ .panel = panel, .web = web, .handler = handler };
        errdefer if (self.pending) |message| {
            std.crypto.secureZero(u8, message);
            a.free(message);
        };
        try @import("../appearance.zig").load(web, document, null);
    }
    fn present(self: *Mac) void {
        send(self.panel, "orderFront:", void, .{@as(?*Id, null)});
    }
    fn focused(self: *const Mac) bool {
        return @import("../gamepad.zig").focused(self.panel);
    }
    fn closed(self: *Mac) bool {
        return !send(self.panel, "isVisible", bool, .{});
    }
    fn command(self: *Mac) ?[]const u8 {
        if (self.pending) |message| {
            self.pending = null;
            return message;
        }
        const title = send(self.web, "title", ?*Id, .{}) orelse return null;
        const value = std.mem.span(send(title, "UTF8String", [*:0]const u8, .{}));
        if (!std.mem.startsWith(u8, value, "speedrun:")) return null;
        return a.dupe(u8, value) catch null;
    }
    fn eval(self: *Mac, js: [:0]const u8) void {
        send(self.web, "evaluateJavaScript:completionHandler:", void, .{ string(js), @as(?*Id, null) });
    }
    fn openWebsite(_: *Mac, link: []const u8) !void {
        const uri = try a.dupeZ(u8, link);
        defer a.free(uri);
        const url = send(class("NSURL"), "URLWithString:", ?*Id, .{string(uri.ptr)}) orelse return error.InvalidCommunityLink;
        if (!send(send(class("NSWorkspace"), "sharedWorkspace", *Id, .{}), "openURL:", bool, .{url})) return error.CouldNotOpenWebsite;
    }
    fn deinit(self: *Mac) void {
        objc_setAssociatedObject(self.handler, &context_key, null, 1);
        const config = send(self.web, "configuration", *Id, .{});
        const controller = send(config, "userContentController", *Id, .{});
        send(controller, "removeScriptMessageHandlerForName:", void, .{string("speedrun")});
        self.handler.release();
        if (self.pending) |message| {
            std.crypto.secureZero(u8, message);
            a.free(message);
        }
        self.pending = null;
        send(self.panel, "close", void, .{});
        self.panel.release();
    }
};
