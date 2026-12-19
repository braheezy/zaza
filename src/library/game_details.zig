//! Native actions address items in the current details view by index.
const std = @import("std");
const linux = @import("builtin").os.tag == .linux;
const objc = if (!linux) @import("objc") else void;
const Files = @import("game_files.zig");
const Entry = @import("library.zig").Entry;
const Source = @import("library_archive.zig").Source;
const escaped = @import("library_page.zig").escaped;
const Web = @import("../desktop/windows/web_dialog.zig");
const Replay = @import("../desktop/shared_replay.zig");
const Bios = @import("../desktop/bios_settings.zig");
const Hardware = @import("../desktop/save_hardware.zig");
const Prefs = @import("../desktop/preferences.zig");
const Menu = if (linux) @import("../desktop/linux_files.zig") else @import("../desktop/macos_menu.zig");
const Id = if (linux) anyopaque else objc.objc.Id;

pub fn show(gpa: std.mem.Allocator, io: std.Io, host: *Web.Host, root: []const u8, entry: Entry, rom: ?Source, patch: ?Source, app: anytype, comptime edit: fn (@TypeOf(app), ?*Web.Host, ?[32]u8, ?[]const u8) anyerror!void) !void {
    while (true) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        if (!try view(arena.allocator(), io, host, root, entry, rom, patch, app, edit)) return;
    }
}

fn view(a: std.mem.Allocator, io: std.Io, host: *Web.Host, root: []const u8, entry: Entry, rom: ?Source, patch: ?Source, app: anytype, comptime edit: fn (@TypeOf(app), ?*Web.Host, ?[32]u8, ?[]const u8) anyerror!void) !bool {
    const layout = if (linux) app.paths.layout else .standard;
    const collection = try Files.collectWithLayout(a, io, root, entry.content_hash, rom, patch, layout);
    const variants = collection.variants;
    var html: std.Io.Writer.Allocating = .init(a);
    defer html.deinit();
    const w = &html.writer;
    try w.writeAll(@embedFile("game_details.html") ++ "<main><button id=done>← Library</button><header><h1>");
    try escaped(w, entry.title);
    try w.writeAll("</h1></header><details><summary>File information</summary><dl><dt>Library file</dt><dd>");
    if (entry.archive_path) |archive| {
        try escaped(w, archive);
        try w.writeAll("<br>");
    }
    try escaped(w, entry.path);
    try w.writeAll("</dd><dt>Format</dt><dd>");
    try escaped(w, if (entry.kind == .rom) "Game Boy Advance ROM" else @tagName(entry.format));
    try w.writeAll("</dd><dt>SHA-1</dt><dd><code>");
    try escaped(w, entry.content_hash);
    try w.writeAll("</code></dd>");
    if (entry.playtime_ms > 0) {
        var duration: [48]u8 = undefined;
        try w.print("<dt>Playtime</dt><dd>{s}</dd>", .{try @import("playtime.zig").label(&duration, entry.playtime_ms)});
    }
    if (entry.last_played > 0) {
        try w.print("<dt>Last played</dt><dd><time data-ms='{d}'></time></dd>", .{entry.last_played});
    }
    try w.writeAll("</dl></details>");
    if (collection.source_error != null) {
        try w.writeAll("<p>The library file or its base could not be matched. Check its location and rescan the library.</p>");
    } else if (variants.len == 0) try w.writeAll("<p>Choose a base game for this patch to see its files and settings.</p>");
    for (variants, 0..) |v, i| {
        try w.writeAll("<section><div class=heading><h2>");
        if (entry.kind == .patch) {
            try w.writeAll("Base game · ");
            try escaped(w, v.base);
            if (variants.len > 1) try w.print(" <code>({x})</code>", .{v.hash[0..4]});
        } else try w.writeAll("Game files");
        try w.print("</h2><button data-command='settings:{d}'>Game Settings…</button></div>", .{i});
        const startup = Bios.showsStartup(&Prefs.user, v.hash);
        try w.print("<div class=group><h3>Startup</h3></div><label><input type=checkbox data-startup='{d}'{s}> Show BIOS startup</label><div class=hardware>", .{ i, if (startup) " checked" else "" });
        if (Prefs.user.get(v.hash, "bios_image")) |id| {
            try w.writeAll("<span>Custom BIOS · <code>");
            try escaped(w, id[0..@min(12, id.len)]);
            try w.print("</code></span><button data-bios='default:{d}'>Use emibios</button>", .{i});
        } else try w.writeAll("<span>Bundled emibios</span>");
        try w.print("<button data-bios='choose:{d}'>Choose BIOS…</button></div><small>Applies the next time you open this game.</small>", .{i});
        if (v.peripherals) |defaults| {
            const overrides = Hardware.peripheralOverrides(&Prefs.user, v.hash);
            try w.writeAll("<details><summary>Cartridge hardware</summary>");
            for (std.meta.tags(Hardware.Peripheral)) |device| {
                const label = switch (device) {
                    .rumble => "Rumble motor",
                    .solar => "Solar sensor",
                    .tilt => "Tilt sensor",
                    .gyro => "Gyroscope",
                };
                const enabled = overrides.get(device) orelse defaults.get(device);
                try w.print("<label class=hardware><input type=checkbox data-peripheral='{s}'{s}> {s}</label>", .{ @tagName(device), if (enabled) " checked" else "", @as([]const u8, label) });
            }
            try w.print("<button data-apply-peripherals='{d}' disabled>Apply</button><small>Changes apply the next time you open this game.</small></details>", .{i});
        }
        inline for (.{ .save, .state, .screenshot, .recording }, .{ "Battery saves", "Save states", "Screenshots", "Recordings" }) |kind, title| {
            try w.writeAll("<div class=group><h3>" ++ title ++ "</h3>");
            if (kind == .screenshot or kind == .recording) {
                const capture: Files.Capture = if (kind == .screenshot) .screenshot else .movie;
                try w.print("<button data-attach='{s}:{d}'>Link existing {s}…</button>", .{ @tagName(capture), i, @tagName(capture) });
            }
            try w.writeAll("</div>");
            if (kind == .save) {
                const saved = Hardware.stored(&Prefs.user, v.hash);
                try w.print("<div class=hardware><label>Save hardware <select data-hardware='{d}'><option value=auto{s}>Auto-detect", .{ i, if (saved == null) " selected" else "" });
                if (v.detected_save) |detected| try w.print(" · {s}", .{Hardware.label(detected)});
                try w.writeAll("</option>");
                for (std.enums.values(Hardware.Kind)) |chip| {
                    try w.print("<option value='{s}'{s}>{s}</option>", .{ @tagName(chip), if (saved == chip) " selected" else "", Hardware.label(chip) });
                }
                try w.writeAll("</select></label><button data-apply disabled>Apply</button></div><small>Applies the next time you open this game.</small>");
            }
            var count: usize = 0;
            for (v.files.items, 0..) |file, j| {
                if (file.kind != kind) continue;
                count += 1;
                try w.writeAll("<article><div><strong>");
                try escaped(w, file.name);
                try w.writeAll("</strong><small>");
                try escaped(w, file.path);
                try w.writeAll("</small></div>");
                if (file.replay_state != null) try w.print("<button data-command='export:{d}:{d}'>Export Replay…</button><button data-command='diagnostic:{d}:{d}'>Export Bug Report…</button>", .{ i, j, i, j });
                if (!linux or (file.replay_state == null and !std.mem.endsWith(u8, file.path, ".zaza-session"))) {
                    try w.print("<button data-command='file:{d}:{d}'>{s}</button>", .{ i, j, if (linux) "Export Copy…" else "Show in Finder" });
                }
                try w.writeAll("</article>");
            }
            if (count == 0) try w.writeAll("<p class=empty>None found</p>");
        }
        try w.writeAll("</section>");
    }
    try w.writeAll("</main>\x00");
    const Context = struct {
        owner: @TypeOf(app),
        host: *Web.Host,
        title: []const u8,
        variants: []const Files.Variant,
        allocator: std.mem.Allocator,
        io: std.Io,
        source_hash: []const u8,
        rom: ?Source,
        patch: ?Source,

        fn exportReplay(self: *@This(), variant: Files.Variant, file: Files.File, diagnostic: bool) !void {
            const state = file.replay_state orelse return;
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const temp = scratch.allocator();
            const destination: Menu.ReplayExport = if (linux) try Menu.replayExport(temp, self.title, diagnostic) orelse return else if (diagnostic) .{
                .path = Menu.chooseCapturePath(.diagnostic) orelse return,
                .display = false,
            } else try Menu.chooseReplayExport(temp, self.title) orelse return;
            if (std.mem.eql(u8, destination.path, file.path)) return error.SameFile;
            const hex = std.fmt.bytesToHex(variant.hash, .lower);
            var manifest: Replay.Manifest = .{
                .game = self.title,
                .title = std.fs.path.stem(destination.path),
                .image = &hex,
                .source = self.source_hash,
                .display = if (destination.display) Replay.Display.from(@import("../desktop/scoped_settings.zig").load(variant.hash)) else null,
            };
            // Older recordings carry only their state identity. Their indexed image
            // hash still allows manual matching when the original sources have moved.
            if (self.rom) |source| self.identifySources(temp, &manifest, source) catch |err|
                std.log.info("replay source hints unavailable: {s}", .{@errorName(err)});
            const report: ?[]const u8 = if (diagnostic) report: {
                const report_path = try std.fs.path.join(temp, &.{ std.fs.path.dirname(file.path) orelse ".", "diagnostic.json" });
                break :report std.Io.Dir.cwd().readFileAlloc(self.io, report_path, temp, .limited(64 * 1024)) catch |err| switch (err) {
                    error.FileNotFound => try std.json.Stringify.valueAlloc(temp, .{
                        .version = 1,
                        .capture = "manual",
                        .capture_metadata = "Unavailable for this recording",
                        .replay = @import("../desktop/diagnostic.zig").instructions,
                    }, .{ .whitespace = .indent_2 }),
                    else => return err,
                };
            } else null;
            try Replay.writeRecording(temp, self.io, destination.path, manifest, file.path, state, report);
        }

        fn identifySources(self: *@This(), temp: std.mem.Allocator, manifest: *Replay.Manifest, source: Source) !void {
            const bytes = try source.read(self.io, temp, @import("libzaza").max_rom_size);
            const fingerprint = @import("library.zig").fingerprint;
            var hex: [40]u8 = undefined;
            if (self.patch) |patch_source| {
                manifest.base = try temp.dupe(u8, fingerprint(bytes, &hex));
                const delta = try patch_source.read(self.io, temp, 64 * 1024 * 1024);
                const image = try @import("../desktop/last_session.zig").applyPatch(temp, bytes, delta);
                if (manifest.matches(image)) manifest.playable_sha1 = try temp.dupe(u8, fingerprint(image, &hex));
            } else if (manifest.matches(bytes)) manifest.playable_sha1 = self.source_hash;
        }

        pub fn action(self: *@This(), request: []const u8, parent: *Id) !void {
            var parts = std.mem.splitScalar(u8, request, ':');
            const verb = parts.next() orelse return;
            const i = std.fmt.parseInt(usize, parts.next() orelse return, 10) catch return;
            if (i >= self.variants.len) return;
            const v = self.variants[i];
            if (std.mem.eql(u8, verb, "settings")) {
                if (parts.next() == null) try edit(self.owner, self.host, v.hash, self.title);
            } else if (std.mem.eql(u8, verb, "export") or std.mem.eql(u8, verb, "diagnostic")) {
                const j = std.fmt.parseInt(usize, parts.next() orelse return, 10) catch return;
                if (j >= v.files.items.len or parts.next() != null) return;
                self.exportReplay(v, v.files.items[j], std.mem.eql(u8, verb, "diagnostic")) catch |err| Menu.showError("Couldn’t export replay", self.title, err);
            } else if (std.mem.eql(u8, verb, "file")) {
                const j = std.fmt.parseInt(usize, parts.next() orelse return, 10) catch return;
                if (j >= v.files.items.len or parts.next() != null) return;
                if (linux) return Menu.exportCopy(self.io, parent, v.files.items[j]);
                const path = try self.allocator.dupeZ(u8, v.files.items[j].path);
                defer self.allocator.free(path);
                const Workspace = objc.objc.ExternClass("NSWorkspace", Id, objc.foundation.ObjectInterface, &.{});
                const send = objc.objc.msgSend;
                const string = objc.foundation.String.stringWithUTF8String;
                const workspace = send(Workspace.class(), "sharedWorkspace", *Id, .{});
                if (!send(workspace, "selectFile:inFileViewerRootedAtPath:", bool, .{ string(path), string("") }))
                    @import("../desktop/macos_menu.zig").showError("Couldn’t reveal the file", path, error.FileNotFound);
            }
        }
    };
    var context = Context{ .owner = app, .host = host, .title = entry.title, .variants = variants, .allocator = a, .io = io, .source_hash = entry.content_hash, .rom = rom, .patch = patch };
    const reply = (if (linux) try Menu.run(a, @ptrCast(html.written().ptr), &context) else try Web.runWithAction(host, a, "Game Details", .{ .width = 600, .height = 520 }, @ptrCast(html.written().ptr), "details:", &context, Context.action, null)) orelse return false;
    var parts = std.mem.splitScalar(u8, reply, ':');
    const action = parts.next() orelse return false;
    if (std.mem.eql(u8, action, "bios")) {
        const command = std.meta.stringToEnum(enum { show, skip, choose, default }, parts.next() orelse return false) orelse return false;
        const i = std.fmt.parseInt(usize, parts.next() orelse return false, 10) catch return false;
        if (i >= variants.len or parts.next() != null) return false;
        const hash = variants[i].hash;
        const result = switch (command) {
            .show, .skip => Prefs.saveNumber(hash, "bios_startup", if (command == .show) 1 else null),
            .choose => Bios.importImage(a, root, &Prefs.user, hash, (if (linux) try Menu.bios(a) else Menu.chooseFile(.bios)) orelse return true),
            .default => Prefs.user.save(&.{.{ .rom = hash, .key = "bios_image", .value = null }}),
        };
        result catch |err| Menu.showError("Couldn’t change startup settings", entry.title, err);
        return true;
    }
    if (std.mem.eql(u8, action, "peripherals")) {
        const i = std.fmt.parseInt(usize, parts.next() orelse return false, 10) catch return false;
        if (i >= variants.len) return false;
        const defaults = variants[i].peripherals orelse return false;
        var selected = defaults;
        for (std.meta.tags(Hardware.Peripheral)) |device| {
            const value = std.fmt.parseInt(u1, parts.next() orelse return false, 10) catch return false;
            selected.set(device, value == 1);
        }
        if (parts.next() != null) return false;
        Hardware.savePeripherals(&Prefs.user, variants[i].hash, defaults, selected) catch |err| Menu.showError("Couldn’t change cartridge hardware", entry.title, err);
        return true;
    }
    if (std.mem.eql(u8, action, "hardware")) {
        const i = std.fmt.parseInt(usize, parts.next() orelse return false, 10) catch return false;
        const value = parts.next() orelse return false;
        if (i >= variants.len or parts.next() != null) return false;
        const choice: ?Hardware.Kind = if (std.mem.eql(u8, value, "auto")) null else std.meta.stringToEnum(Hardware.Kind, value) orelse return false;
        Hardware.storeWithLayout(&Prefs.user, root, variants[i].hash, choice, layout) catch |err| Menu.showError("Couldn’t change save hardware", entry.title, err);
        return true;
    }
    if (!std.mem.eql(u8, action, "attach")) return false;
    const kind = std.meta.stringToEnum(Files.Capture, parts.next() orelse return false) orelse return false;
    const i = std.fmt.parseInt(usize, parts.next() orelse return false, 10) catch return false;
    if (i >= variants.len or parts.next() != null) return false;
    if (if (linux) try Menu.capture(a, kind) else Menu.chooseExistingCapture(kind)) |path| {
        const location: Files.Location = .{ .root = root, .image = variants[i].hash };
        try location.putCapture(io, kind, path);
    }
    return true;
}
