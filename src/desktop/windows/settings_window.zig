const std = @import("std");
const Appearance = @import("../appearance.zig");
const Settings = @import("../scoped_settings.zig");

const Outputs = @import("../macos_audio_outputs.zig");
const Prefs = @import("../preferences.zig");
const Controller = @import("controller_settings.zig");
const Gamepad = @import("../gamepad.zig");
const Keyboard = @import("keyboard_window.zig");
const Config = @import("../desktop_config.zig");
const objc = @import("objc");
const Layouts = struct { defaults: []const u8, overrides: ?[]const u8 };

const ControllerLayouts = struct { defaults: Gamepad.Layout.Masks, overrides: ?Gamepad.Layout.Masks };
const Web = @import("web_dialog.zig");
fn Context(comptime Player: type) type {
    return struct {
        player: Player,
        rom: ?[32]u8,
        host: ?*Web.Host,
        config: *const Config,
        live: Controller.Live,
        output_revision: u32,
        themes: Appearance.Catalog,

        fn update(self: *@This(), session: u32, focused: bool, web: *objc.objc.Id) !void {
            if (session != 0) return self.live.update(session, focused, web);
            const revision = Outputs.revision.load(.acquire);
            if (revision == self.output_revision) return;
            self.output_revision = revision;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const outputs = Outputs.scan(a) catch return;
            const script = try std.fmt.allocPrintSentinel(a, "updateOutputs({f})", .{std.json.fmt(outputs.items, .{})}, 0);
            objc.objc.msgSend(web, "evaluateJavaScript:completionHandler:", void, .{ objc.foundation.String.stringWithUTF8String(script), @as(?*objc.objc.Id, null) });
        }
        fn action(self: *@This(), request: []const u8, web: *objc.objc.Id) !void {
            if (std.mem.startsWith(u8, request, "appearance:")) {
                try Appearance.apply(self.themes.get(request["appearance:".len..]) orelse return error.UnknownTheme);
                return;
            }
            const prefix = "display:";
            if (std.mem.startsWith(u8, request, prefix)) {
                var buffer: [4096]u8 = undefined;
                var scratch = std.heap.FixedBufferAllocator.init(&buffer);
                const draft = try std.json.parseFromSliceLeaky(Settings, scratch.allocator(), request[prefix.len..], .{});
                try draft.validate();
                self.player.previewDisplay(self.rom, draft);
                return;
            }
            try self.configureKeyboard(request, web);
        }

        fn configureKeyboard(context: *@This(), request: []const u8, web: *objc.objc.Id) !void {
            const original = try Keyboard.Bindings.decode(request);
            const edited = try Keyboard.edit(context.host, original, context.config, true) orelse return;
            var buf: [512]u8 = undefined;
            var script: [560]u8 = undefined;
            // The encoded values are validated Key enum names.
            const js = try std.fmt.bufPrintZ(&script, "acceptKeyboardLayout('{s}')", .{edited.encode(&buf)});
            objc.objc.msgSend(web, "evaluateJavaScript:completionHandler:", void, .{ objc.foundation.String.stringWithUTF8String(js), @as(?*anyopaque, null) });
        }
    };
}

pub fn edit(host: ?*Web.Host, allocator: std.mem.Allocator, rom: ?[32]u8, title: ?[]const u8, audio_available: bool, audio_pane: bool, launch: *Settings.Launch, config: *const Config, gamepad: *const Gamepad, player: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try Prefs.user.reload();
    const themes = try Appearance.catalog(a);
    const requested = Appearance.preference();
    const theme = try a.dupe(u8, if (themes.contains(requested)) requested else "system");
    defer Appearance.restore() catch |err| std.log.warn("restoring appearance: {s}", .{@errorName(err)});
    const before = Settings.load(rom);
    const track_playtime = Prefs.user.trackPlaytime();
    const output_key = try a.dupe(u8, Outputs.preference());
    const revision = Outputs.revision.load(.acquire);
    const outputs = Outputs.scan(a) catch |err| blk: {
        std.log.warn("listing audio outputs: {s}", .{@errorName(err)});
        break :blk Outputs{};
    };
    const global = Keyboard.effective(null);
    const local = if (rom != null) Keyboard.load(rom) else null;
    var global_buf: [512]u8 = undefined;
    var local_buf: [512]u8 = undefined;
    const layouts: Layouts = .{ .defaults = global.encode(&global_buf), .overrides = if (local) |v| v.encode(&local_buf) else null };
    const global_controller = Controller.effective(null);
    const local_controller = if (rom != null) Controller.load(rom) else null;
    const controllers: ControllerLayouts = .{ .defaults = global_controller.masks, .overrides = if (local_controller) |v| v.masks else null };
    var html: std.Io.Writer.Allocating = .init(a);
    defer html.deinit();
    try html.writer.writeAll(@embedFile("settings.html"));
    if (host != null) try html.writer.writeAll("<style>" ++ @embedFile("library_settings.css") ++ "</style>");
    try html.writer.writeAll("<textarea hidden id='initial'>");
    const json = try std.json.Stringify.valueAlloc(a, .{ .hosted = host != null, .appearance = theme, .themes = themes.keys(), .track_playtime = track_playtime, .output_key = output_key, .outputs = outputs.items, .audio_pane = audio_pane, .settings = before, .presets = Settings.presets, .layouts = layouts, .controllers = controllers, .factory_controller = (Gamepad.Layout{}).masks, .game = title, .audio_available = audio_available, .launch = launch.* }, .{});
    defer a.free(json);
    try @import("../../library/library_page.zig").escaped(&html.writer, json);
    try html.writer.writeAll("</textarea><script>" ++ @embedFile("settings.js") ++ "\n" ++ @embedFile("controller.js") ++ "</script>\x00");
    const Editor = Context(@TypeOf(player));
    var context = Editor{ .themes = themes, .player = player, .rom = rom, .host = host, .config = config, .output_revision = revision, .live = .{ .pad = gamepad } };
    const reply = try Web.runWithAction(host, a, "Settings", .{ .width = 520, .height = 520, .beside = if (rom != null) player.player_window else null }, @ptrCast(html.written().ptr), "settings:", &context, Editor.action, Editor.update) orelse return;
    defer a.free(reply);
    const parsed = try std.json.parseFromSlice(struct { appearance: []const u8, settings: Settings, layouts: Layouts, controllers: ControllerLayouts, output_key: []const u8, track_playtime: bool }, a, reply, .{});
    defer parsed.deinit();
    const after = parsed.value;
    _ = try Keyboard.Bindings.decode(after.layouts.defaults);
    const new_local = if (after.layouts.overrides) |encoded| try Keyboard.Bindings.decode(encoded) else null;
    const next = after.controllers;
    if (!(Gamepad.Layout{ .masks = next.defaults }).valid()) return error.InvalidControllerLayout;
    if (next.overrides) |masks| {
        if (!(Gamepad.Layout{ .masks = masks }).valid()) return error.InvalidControllerLayout;
    }
    var changes: std.ArrayList(Prefs.Change) = .empty;
    if (!themes.contains(after.appearance)) return error.UnknownTheme;
    if (!std.mem.eql(u8, theme, after.appearance))
        try changes.append(a, .{ .rom = null, .key = "appearance", .value = after.appearance });
    if (after.track_playtime != track_playtime)
        try changes.append(a, .{ .rom = null, .key = "track_playtime", .value = if (after.track_playtime) "1" else "0" });
    var new_launch = launch.*;
    try before.appendChanges(after.settings, rom, a, &changes, &new_launch);
    if (!std.meta.eql(controllers.defaults, next.defaults)) {
        try changes.append(a, .{ .rom = null, .key = "controller", .value = try std.json.Stringify.valueAlloc(a, next.defaults, .{}) });
    }
    if (rom != null and !std.meta.eql(controllers.overrides, next.overrides)) {
        try changes.append(a, .{ .rom = rom, .key = "controller", .value = if (next.overrides) |masks| try std.json.Stringify.valueAlloc(a, masks, .{}) else null });
    }
    if (!std.mem.eql(u8, layouts.defaults, after.layouts.defaults)) {
        try changes.append(a, .{ .rom = null, .key = "keyboard", .value = after.layouts.defaults });
    }
    if (rom != null and !std.meta.eql(local, new_local)) {
        try changes.append(a, .{ .rom = rom, .key = "keyboard", .value = after.layouts.overrides });
    }
    const route_changed = !std.mem.eql(u8, output_key, after.output_key);
    if (route_changed) {
        try changes.append(a, .{ .rom = null, .key = "audio_output", .value = if (after.output_key.len == 0) null else after.output_key });
        try player.selectOutput(after.output_key, true);
    }
    errdefer if (route_changed) player.selectOutput(Outputs.preference(), false) catch |err|
        std.log.warn("restoring audio output: {s}", .{@errorName(err)});
    try Prefs.user.save(changes.items);
    launch.* = new_launch;
}
