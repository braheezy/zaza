//! Interactive replay setup runs in the viewer process, before Mach opens a window.
const std = @import("std");
const ReplaySource = @import("replay_source.zig");
const Cartridge = @import("../cartridge/cartridge.zig");
const Library = @import("../library/linux_library.zig");
const Matcher = @import("../library/replay_match.zig");
const Source = @import("../library/library_archive.zig").Source;
const page = @import("../library/library_page.zig");
const gtk = @import("windows/gtk.zig");
const Web = @import("windows/web_dialog.zig");
const Allocator = std.mem.Allocator;

const Step = enum { locate, mismatch, play, bios };
const Choice = enum { ok, bios };

fn prompt(source: ReplaySource.File, step: Step, firmware: []const u8) !?Choice {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const info = source.info();
    const movie = source == .movie;
    var html: std.Io.Writer.Allocating = .init(a);
    const w = &html.writer;
    try w.writeAll(
        \\<!doctype html><meta charset=utf-8><style>
        \\body{font:14px system-ui;margin:24px;overflow-wrap:anywhere;background:var(--background);color:var(--text)}
        \\h2{font-size:18px}footer{text-align:right;margin-top:24px}button{padding:6px 14px}
        \\</style><h2>
    );
    try page.escaped(w, info.title);
    try w.writeAll("</h2><p>");
    try page.escaped(w, info.game);
    const seconds = info.frames *| @import("libzaza").frame_period_ns / std.time.ns_per_s;
    try w.print(" · {d}m {d}s</p><p>", .{ seconds / 60, seconds % 60 });
    try w.writeAll(switch (step) {
        .locate => "Choose the exact ROM used for this recording, with any patches already applied.",
        .mismatch => "That ROM does not match the recording. Choose the same revision with the same patches.",
        .play => if (movie) "BizHawk movie · " else "Playback leaves your game saves and last session unchanged.",
        .bios => "This recording needs a different BIOS. Choose the BIOS used for the recording.",
    });
    if (movie and step == .play) {
        try page.escaped(w, info.core);
        try w.writeAll("</p><p>");
        try page.escaped(w, firmware);
        try w.writeAll("</p><p>Source synchronization is unverified. Playback uses an isolated game state.");
    }
    try w.writeAll("</p><footer><button onclick=\"document.title='cancel'\">Cancel</button> ");
    if (movie and step == .play) try w.writeAll("<button onclick=\"document.title='choose:bios'\">Locate BIOS…</button> ");
    try w.writeAll("<button autofocus onclick=\"document.title='choose:ok'\">");
    try w.writeAll(switch (step) {
        .locate, .mismatch => "Locate ROM…",
        .play => if (movie) "Play Movie" else "Play Replay",
        .bios => "Locate BIOS…",
    });
    try w.writeAll("</button></footer><script>document.onkeydown=e=>{if(e.key==='Escape')document.title='cancel'}</script>\x00");
    const response = try Web.run(a, "Open Replay", .{ .width = 480, .height = if (movie and step == .play) 340 else 260 }, @ptrCast(html.written().ptr), "choose:") orelse return null;
    defer a.free(response);
    return std.meta.stringToEnum(Choice, response);
}

pub fn chooseBios(a: Allocator, source: ReplaySource.File) !?[]const u8 {
    if (try prompt(source, .bios, "") == null) return null;
    return gtk.choose(a, null, "Locate a 16 KiB GBA BIOS", .bios);
}

pub fn chooseOptions(a: Allocator, io: std.Io, root: []const u8, source: ReplaySource.File, rom: []const u8, launch: Cartridge.Options) !?Cartridge.Options {
    if (source == .native) {
        if (try prompt(source, .play, "") == null) return null;
        return launch;
    }
    const digest = @import("game_session.zig").imageHash(rom);
    var options = try @import("bios_settings.zig").resolve(a, root, &@import("preferences.zig").user, digest, launch);
    // Follow the movie's startup settings. A launch flag can still force boot.
    options.boot = launch.boot;
    while (true) {
        const firmware = source.firmwareNotice(a, io, options) catch "The selected BIOS could not be read. Choose a BIOS or cancel.";
        switch (try prompt(source, .play, firmware) orelse return null) {
            .ok => return options,
            .bios => options.bios_path = try gtk.choose(a, null, "Locate a 16 KiB GBA BIOS", .bios) orelse return null,
        }
    }
}

fn match(a: Allocator, gpa: Allocator, io: std.Io, root: []const u8, replay: ReplaySource.File) !?Matcher.Match {
    const identity = replay.info().identity;
    if (try Library.savedFolder(a)) |folder| {
        const found = Matcher.locate(a, gpa, io, identity, folder, root) catch |err| missing: {
            std.log.warn("Could not search the replay library ({s})", .{@errorName(err)});
            break :missing null;
        };
        if (found) |result| return result;
    }
    var step: Step = .locate;
    while (try prompt(replay, step, "") != null) {
        const path = try gtk.choose(a, null, "Locate ROM", .rom) orelse return null;
        const source: Source = .{ .path = path };
        const image = source.read(io, gpa, @import("libzaza").max_rom_size) catch |err| {
            try @import("linux_settings.zig").showError(err);
            continue;
        };
        if (identity.matches(image)) return .{ .image = image, .rom = source };
        gpa.free(image);
        step = .mismatch;
    }
    return null;
}

// The scan arena owns the paths. Only the verified ROM survives into playback.
pub fn choose(a: Allocator, gpa: Allocator, io: std.Io, root: []const u8, replay: ReplaySource.File) !?Library.Game {
    var scan = std.heap.ArenaAllocator.init(gpa);
    defer scan.deinit();
    const found = try match(scan.allocator(), gpa, io, root, replay) orelse return null;
    defer gpa.free(found.image);
    const sources = try a.alloc(Source, if (found.patch == null) 1 else 2);
    for (sources, 0..) |*dest, i| {
        const src = if (i == 0) found.rom else found.patch.?;
        dest.* = .{ .path = try a.dupe(u8, src.path), .member = if (src.member) |m| try a.dupe(u8, m) else null };
    }
    return .{ .rom = try a.dupe(u8, found.image), .path = sources[0].name(), .sources = sources, .hash = replay.info().identity.source };
}
