const std = @import("std");
const Web = @import("windows/web_dialog.zig");
const Theme = @import("palette.zig");
const Outputs = @import("linux_audio_outputs.zig");
const Profile = @import("linux_backup.zig");
const gtk = @import("windows/gtk.zig");
const Input = @import("windows/input_settings.zig");
const Layout = @import("controller_layout.zig");
const Keyboard = @import("windows/keyboard_window.zig");
const Settings = @import("scoped_settings.zig");
const Prefs = @import("preferences.zig");
const page = @import("../library/library_page.zig");

fn notice(title: [:0]const u8, heading: []const u8, text: []const u8) !void {
    var html: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer html.deinit();
    const w = &html.writer;
    try w.writeAll("<!doctype html><meta charset=utf-8><style>body{font:15px system-ui;margin:24px;overflow-wrap:anywhere;white-space:pre-wrap}button{float:right;padding:6px 20px}</style><h2>");
    try page.escaped(w, heading);
    try w.writeAll("</h2><p>");
    try page.escaped(w, text);
    try w.writeAll("</p><button autofocus onclick=\"document.title='cancel'\">Close</button>\x00");
    _ = try Web.run(std.heap.page_allocator, title, .{ .width = 480, .height = 300 }, @ptrCast(html.written().ptr), "done:");
}
pub fn showError(err: anyerror) !void {
    try notice("Zaza", "Could not complete the request", @errorName(err));
}
pub fn confirmReplace(slot: usize) !bool {
    const a = std.heap.page_allocator;
    const html = try std.fmt.allocPrintSentinel(a,
        \\<!doctype html><meta charset=utf-8><style>body{{font:15px system-ui;margin:20px}}button{{font:inherit;padding:4px 12px}}</style>
        \\<h3>Replace the state in slot {d}?</h3>
        \\<button autofocus onclick="document.title='cancel'">Cancel</button>
        \\<button onclick="document.title='confirm:yes'">Replace</button>
    , .{slot}, 0);
    defer a.free(html);
    const reply = try Web.run(a, "Save State", .{ .width = 370, .height = 150 }, html, "confirm:") orelse return false;
    defer a.free(reply);
    return std.mem.eql(u8, reply, "yes");
}

pub const Recovery = enum { states, report, quit };

pub fn recovery(failure: anyerror, pc: u32) !Recovery {
    const a = std.heap.page_allocator;
    const html = try std.fmt.allocPrintSentinel(a,
        \\<!doctype html><meta charset=utf-8><meta name=color-scheme content="light dark">
        \\<style>body{{font:15px system-ui;margin:24px}}button{{font:inherit;padding:6px}}</style>
        \\<h2>Game stopped</h2><p>{s} at 0x{x:0>8}</p>
        \\<p>Load a save state to resume play. Closing the game keeps your last battery save.</p>
        \\<button autofocus onclick="document.title='choose:states'">Load State…</button>
        \\<button onclick="document.title='choose:report'">Save Report</button>
        \\<button onclick="document.title='choose:quit'">Close Game</button>
    , .{ @errorName(failure), pc }, 0);
    defer a.free(html);
    const answer = try Web.run(a, "Game stopped", .{ .width = 480, .height = 265 }, html.ptr, "choose:") orelse return .quit;
    defer a.free(answer);
    return std.meta.stringToEnum(Recovery, answer) orelse .quit;
}

fn transfer(a: std.mem.Allocator, profile: Profile, parent: gtk.Object, restoring: bool) !bool {
    const path = if (restoring)
        try gtk.choose(a, parent, "Restore backup", .backup) orelse return false
    else
        try gtk.saveAs(a, parent, "Export Backup", .backup, "Zaza Backup.zip") orelse return false;
    if (restoring) {
        const html =
            \\<!doctype html><meta charset=utf-8><style>body{font:15px system-ui;margin:22px}button{font:inherit;padding:6px}</style>
            \\<h2>Restore this backup?</h2>
            \\<p>Zaza will replace matching saves, states, recordings, playtime and settings. Other games will keep their files. Unsaved settings changes will be lost.</p>
            \\<button autofocus onclick="document.title='cancel'">Cancel</button>
            \\<button onclick="document.title='restore:yes'">Restore Backup</button>
        ;
        const answer = try Web.run(a, "Restore backup", .{ .width = 460, .height = 260 }, html, "restore:") orelse return false;
        if (!std.mem.eql(u8, answer, "yes")) return false;
    }
    try profile.transfer(path, restoring);
    try notice("Backup", if (restoring) "Backup restored" else "Backup exported", path);
    return restoring;
}

pub fn edit(profile: Profile) !void {
    var launch: Settings.Launch = .{};
    var outputs: Outputs = .{ .allocator = Prefs.user.allocator };
    defer outputs.deinit();
    _ = try editGame(null, null, &launch, profile, &outputs, null);
}

const video = @import("libzaza").video;
// Keep the preview small even for a full-resolution desktop wallpaper.
const BackgroundPreview = struct {
    image: @import("background_image.zig"),
    width: u32 = 560,
    height: u32 = 320,

    pub fn row(self: BackgroundPreview, y: usize, pixels: []video.Rgb) void {
        const image = self.image;
        const w: f32 = @floatFromInt(image.width);
        const h: f32 = @floatFromInt(image.height);
        const crop = @import("viewport.zig").Crop.cover(@floatFromInt(self.width), @floatFromInt(self.height), w / h);
        const sy = sample(y, self.height, crop.y, h);
        for (pixels, 0..) |*pixel, x| {
            const sx = sample(x, self.width, crop.x, w);
            const i = (sy * image.width + sx) * 4;
            pixel.* = .{ .red = image.pixels[i + 2], .green = image.pixels[i + 1], .blue = image.pixels[i] };
        }
    }

    fn sample(index: usize, size: u32, fraction: f32, source: f32) usize {
        const uv = (@as(f32, @floatFromInt(index)) + 0.5) / @as(f32, @floatFromInt(size));
        return @intFromFloat(((uv - 0.5) * fraction + 0.5) * source);
    }
};

pub const Preview = struct {
    frame: *const video.Frame,
    affine: ?*const video.AffineFrame,

    background: Settings.Background = .{},

    fn updateBackground(self: *Preview, a: std.mem.Allocator, host: *Web.Host, path: Settings.Background) !void {
        if (std.mem.eql(u8, path.slice(), self.background.slice())) return;
        self.background = path;
        host.evalPage("document.querySelector('#preview div').style.backgroundImage='none'");
        if (path.len == 0) return;
        const image = @import("background_image.zig").load(a, Prefs.user.io, &path) catch return;
        var png: std.Io.Writer.Allocating = .init(a);
        try @import("../media/png.zig").writeRows(&png.writer, a, BackgroundPreview{ .image = image });
        const encoder = std.base64.standard.Encoder;
        const data = encoder.encode(try a.alloc(u8, encoder.calcSize(png.written().len)), png.written());
        host.evalPage(try std.fmt.allocPrintSentinel(a, "document.querySelector('#preview div').style.backgroundImage='url(data:image/png;base64,{s})'", .{data}, 0));
    }

    fn update(self: *Preview, host: *Web.Host, json: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const draft = try std.json.parseFromSliceLeaky(Settings, a, json, .{});
        try draft.validate();
        try self.updateBackground(a, host, draft.backgroundImage());
        var png: std.Io.Writer.Allocating = .init(a);
        const Image = @import("../media/processed_screenshot.zig");
        const filter: Image.Filter = @enumFromInt(draft.effective(.filtering));
        const affine = if (filter != .mmpx and draft.effective(.affine_2x) != 0) self.affine else null;
        try Image.writePng(a, &png.writer, self.frame, affine, .{
            .width = video.width * 2,
            .height = video.height * 2,
            .filter = filter,
            .profile = draft.effective(.profile),
            .pixel_grid = draft.effective(.pixel_grid),
            .sharpness = draft.effective(.sharpness),
        });
        const encoder = std.base64.standard.Encoder;
        const data = encoder.encode(try a.alloc(u8, encoder.calcSize(png.written().len)), png.written());
        host.evalPage(try std.fmt.allocPrintSentinel(a, "document.querySelector('#preview img').src='data:image/png;base64,{s}'", .{data}, 0));
    }
};

pub fn editGame(rom: ?[32]u8, title: ?[]const u8, launch: *Settings.Launch, profile: ?Profile, outputs: *Outputs, preview: ?Preview) !bool {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const themes = try Theme.catalog(a);
    const theme = try a.dupe(u8, if (themes.contains(Theme.preference())) Theme.preference() else "system");
    const output_key = try a.dupe(u8, Outputs.preference());
    outputs.refresh() catch |err| std.log.warn("Audio outputs unavailable ({s})", .{@errorName(err)});
    const controller = Layout.effective(null);
    var current_preview = preview;
    const before = Settings.load(rom);
    var layout: [512]u8 = undefined;
    const encoded = Keyboard.effective(null).encode(&layout);
    var local_buf: [512]u8 = undefined;
    const local = if (rom != null) Keyboard.load(rom) else null;
    const layouts: Input.Layouts = .{ .defaults = encoded, .overrides = if (local) |keys| keys.encode(&local_buf) else null };
    const local_controller = if (rom != null) Layout.load(rom) else null;
    const controllers: Input.ControllerLayouts = .{ .defaults = controller.masks, .overrides = if (local_controller) |pad| pad.masks else null };
    const data = try std.json.Stringify.valueAlloc(a, .{
        .appearance = theme,
        .themes = themes.keys(),
        .hosted = false,
        .linux = true,
        .track_playtime = Prefs.user.trackPlaytime(),
        .settings = before,
        .presets = Settings.presets,
        .layouts = layouts,
        .controllers = controllers,
        .factory_controller = (Layout{}).masks,
        .game = title,
        .audio_available = true,
        .audio_pane = false,
        .outputs = try outputs.items(a),
        .output_key = output_key,
        .launch = launch.*,
    }, .{});
    var html: std.Io.Writer.Allocating = .init(a);
    const w = &html.writer;
    const config = try @import("desktop_config.zig").load(Prefs.user.io, a, Prefs.user.text);
    try w.writeAll(@embedFile("windows/settings.html") ++ @embedFile("windows/bindings.html") ++ "<textarea hidden id=initial>");
    try page.escaped(w, data);
    if (preview != null) try w.writeAll(
        \\</textarea><details id=preview><summary>Preview paused frame at 2×</summary>
        \\<div style="background:black center/cover;max-width:560px;margin:8px auto"><img alt="Paused game" style="display:block;width:85.714%;margin:auto"></div></details>
        \\<script>const previewPanel=document.querySelector('#preview');
        \\document.querySelector('#display').prepend(previewPanel);
        \\previewPanel.ontoggle=()=>previewDisplay()</script>
    ) else try w.writeAll("</textarea>");
    try Keyboard.writeKeyboardConfig(w, &config);
    try w.writeAll("<style>.row select{max-width:60%}.row{overflow-wrap:anywhere}nav{flex-wrap:wrap}</style><style>" ++ @embedFile("appearance.css") ++ "</style><script>" ++ @embedFile("windows/dialog_gamepad.js") ++ "\n" ++ @embedFile("windows/settings.js") ++ "\n" ++ @embedFile("windows/controller.js") ++
        \\
        \\if (game === null) {
        \\  const row = document.createElement('div');
        \\  row.className = 'row';
        \\  for (const [action, label] of [['export','Export Backup…'],['restore','Restore Backup…']]) {
        \\    const button = document.createElement('button');
        \\    button.type = 'button';
        \\    button.textContent = label;
        \\    button.onclick = () => document.title = 'backup:' + action;
        \\    row.append(button);
        \\  }
        \\  document.querySelector('#library').append(row);
        \\}
        \\</script>
    ++ "\x00");
    const Linux = @import("windows/linux_web.zig");
    var host: Web.Host = undefined;
    try host.init("Settings", 600, 615, Linux.title_script ++
        "document.addEventListener('DOMContentLoaded', () => window.webkit.messageHandlers.zaza.postMessage('ready'));");
    defer host.deinit();
    host.outputs = outputs;
    host.load(@ptrCast(html.written().ptr), null);
    while (host.next()) |msg| {
        defer std.heap.page_allocator.free(msg);
        host.confirm_close = true;
        if (std.mem.eql(u8, msg, "cancel")) return false;
        if (std.mem.eql(u8, msg, "backup:export") or std.mem.eql(u8, msg, "backup:restore")) {
            const restored = transfer(a, profile orelse continue, host.window, std.mem.eql(u8, msg, "backup:restore")) catch |err| {
                try showError(err);
                continue;
            };
            if (restored) return true;
            continue;
        }
        if (std.mem.startsWith(u8, msg, "live:")) {
            const session = try std.fmt.parseInt(u32, msg[5..], 10);
            host.controller_session = if (session == 0) null else session;
            host.last_physical = null;
            continue;
        }
        host.controller_session = null;
        if (std.mem.startsWith(u8, msg, "action:")) {
            const colon = std.mem.indexOfScalarPos(u8, msg, 7, ':') orelse continue;
            const payload = msg[colon + 1 ..];
            if (std.mem.eql(u8, payload, "background")) {
                const path = try gtk.choose(a, host.window, "Choose Game Background", .background) orelse continue;
                const image = try Settings.Background.init(path);
                host.evalPage(try std.fmt.allocPrintSentinel(a, "setBackground({f})", .{std.json.fmt(image.slice(), .{})}, 0));
                continue;
            }
            if (std.mem.startsWith(u8, payload, "appearance:")) {
                if (themes.get(payload["appearance:".len..])) |palette| try host.theme(palette);
                continue;
            }
            if (std.mem.startsWith(u8, payload, "display:")) {
                if (current_preview) |*image| try image.update(&host, payload["display:".len..]);
                continue;
            }
            continue;
        }
        const prefix = "settings:";
        if (!std.mem.startsWith(u8, msg, prefix)) continue;
        const Draft = struct { appearance: []const u8, output_key: []const u8, settings: Settings, controllers: Input.ControllerLayouts, layouts: Input.Layouts, track_playtime: bool };
        const draft = try std.json.parseFromSliceLeaky(Draft, a, msg[prefix.len..], .{ .ignore_unknown_fields = true });
        var changes: std.ArrayList(Prefs.Change) = .empty;
        if (!themes.contains(draft.appearance)) return error.UnknownTheme;
        if (!std.mem.eql(u8, theme, draft.appearance)) try changes.append(a, .{ .rom = null, .key = "appearance", .value = draft.appearance });
        if (!std.mem.eql(u8, output_key, draft.output_key)) {
            for (draft.output_key) |c| if (!std.ascii.isHex(c)) return error.InvalidOutput;
            try changes.append(a, .{ .rom = null, .key = Outputs.setting, .value = if (draft.output_key.len == 0) null else draft.output_key });
        }
        try Input.appendChanges(a, rom, layouts, controllers, draft.layouts, draft.controllers, &changes);
        var next_launch = launch.*;
        try before.appendChanges(draft.settings, rom, a, &changes, &next_launch);
        if (draft.track_playtime != Prefs.user.trackPlaytime()) try changes.append(a, try Prefs.Change.integer(a, null, "track_playtime", @intFromBool(draft.track_playtime)));
        try Prefs.user.save(changes.items);
        launch.* = next_launch;
        return true;
    }
    return false;
}
