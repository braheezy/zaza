const std = @import("std");
const Entry = @import("library.zig").Entry;

const style = @embedFile("library.css");
const preamble =
    \\<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
    \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https://www.romhacking.net/hacks/gba/images/ https://www.romhacking.net/translations/gba/images/titles/ zaza-art: https://raw.githubusercontent.com https://images.launchbox-app.com; style-src 'unsafe-inline'; base-uri 'none'">
    \\<meta name=referrer content=no-referrer><style>
;

pub const BasePicker = struct { row: usize, hint: ?@import("catalog.zig").HackBase = null };

pub fn render(arena: std.mem.Allocator, folder: []const u8, entries: []const Entry, picker: ?BasePicker) ![:0]const u8 {
    return renderShelf(arena, folder, entries, picker, false);
}

pub fn renderShelf(arena: std.mem.Allocator, folder: []const u8, entries: []const Entry, picker: ?BasePicker, scanning: bool) ![:0]const u8 {
    const selecting: ?usize = if (picker) |p| p.row else null;
    var output: std.Io.Writer.Allocating = .init(arena);
    defer output.deinit();
    const w = &output.writer;
    try w.writeAll(preamble ++ style ++ "</style><header><div class=heading>");
    if (selecting == null) try w.writeAll(@embedFile("../desktop/branding/wordmark.svg"));
    try w.writeAll("<div><h1>");
    try w.writeAll(if (selecting != null) "Choose a base game" else "Game library");
    try w.writeAll("</h1><p>");
    try escaped(w, if (selecting) |i| entries[i].path else folder);
    try w.writeAll("</p></div></div><input id=search type=search aria-label='Search games and ROM hacks' placeholder='Search library'><nav>");
    if (@import("builtin").os.tag == .linux and selecting == null) try w.writeAll("<button data-action=open_rom aria-keyshortcuts='Control+O' title='Open ROM (Ctrl+O)'>Open ROM…</button><button data-action=open_replay>Open Replay…</button><button data-action=sessions>Sessions…</button><button data-action=players>Player Windows…</button>");
    try w.writeAll(if (selecting != null) "<button data-action=back>Back</button>" else "<button data-action=rescan>Rescan</button><button data-action=choose_folder>Change folder…</button><button data-action=settings>Settings…</button>");
    try w.writeAll("</nav></header><main>");
    try w.writeAll("<template id=entries");
    if (picker) |p| {
        const patch = entries[p.row];
        try w.writeAll(" data-patch-path='");
        try escaped(w, patch.path);
        try w.writeByte(39);
        if (patch.archive_path) |archive| {
            try w.writeAll(" data-release-path='");
            try escaped(w, archive);
            try w.writeByte(39);
        }
        if (patch.base_row) |base| try w.print(" data-current-base='{d}'", .{base});
        if (patch.format.checksBase()) try w.writeAll(" data-checksum");
        if (p.hint) |hint| {
            try w.writeAll(" data-base-title='");
            try escaped(w, hint.title);
            try w.writeAll("' data-expected-revision='");
            try escaped(w, hint.revision);
            try w.writeAll("' data-base-sha1='");
            try escaped(w, hint.sha1);
            try w.writeByte(39);
        }
    }
    try w.writeByte('>');
    var shown: usize = 0;
    for (entries, 0..) |entry, i| {
        if (selecting) |row| {
            if (entry.kind == .patch) continue;
            if (entries[row].format.checksBase() and !std.meta.eql(entries[row].source_info, entry.source_info)) continue;
        }
        shown += 1;
        try article(w, entries, i, selecting != null);
    }
    try w.writeAll("</template>");
    if (scanning) try w.writeAll("<p id=scan-status>Checking game folder…</p>");
    if (shown == 0 and !scanning) {
        try w.writeAll(if (selecting != null) "<p>Add the required base ROM to this folder, then rescan.</p>" else "<p>No games found. Choose a folder containing GBA ROMs, patches, or ZIP/RAR/7z archives. Press Down on a controller to change folders.</p>");
    } else {
        try w.writeAll("<div class=shelf-tools>");
        if (selecting == null) try w.writeAll(
            \\<label>Show <select id="collection"><option value="all">All games</option><option value="favorites">Favorites</option><option value="played">Recently played</option><optgroup id="custom-groups" label="My collections" hidden></optgroup></select></label><button id="edit-collection" hidden>Edit collection…</button>
            \\<label>Sort by <select id="sort"><option value="title">Title (A–Z)</option><option value="reverse">Title (Z–A)</option><option value="recent">Last played</option><option value="time">Most played</option></select></label>
        );
        try w.writeAll("<small class=pad-hint>Gamepad · ↑ Search");
        if (selecting == null) try w.writeAll(" · L Filter · R Sort · Select Favorite · Top button Menu");
        try w.writeAll("</small></div><p id=no-matches hidden>No matching games.</p>" ++
            @embedFile("library_carousel.html") ++ @embedFile("library_search.html"));
    }
    if (selecting == null) try w.writeAll(
        \\<dialog id="library-menu" aria-labelledby="menu-title"><h2 id="menu-title">Library menu</h2><button id="menu-details">Game details…</button><button id="menu-order" hidden>Patch order…</button><button id="menu-collections" hidden>Collections…</button><button id="menu-settings">Settings…</button></dialog>
    );
    try w.writeAll("</main>");
    return output.toOwnedSliceSentinel(0);
}

pub fn article(w: *std.Io.Writer, entries: []const Entry, i: usize, selecting: bool) !void {
    const entry = entries[i];
    try w.print("<article data-row='{d}' data-action={s} data-patch={s} data-paired={s}", .{
        i, if (selecting) "select_base" else "launch_game", if (entry.kind == .patch) "yes" else "no", if (entry.base_row != null) "yes" else "no",
    });
    try w.print(" data-hash='{s}' data-played='{d}'", .{ entry.content_hash, entry.last_played });
    if (entry.can_continue and !selecting) try w.print(" data-session='zaza-art://library/{d}/session'", .{i});
    if (entry.playtime_ms > 0 and !selecting) {
        var duration: [48]u8 = undefined;
        try w.print(" data-playtime='{d}' data-duration='{s}'", .{ entry.playtime_ms, try @import("playtime.zig").label(&duration, entry.playtime_ms) });
    }
    if (entry.kind == .patch and entry.archive_path != null and entry.member != null) {
        try w.writeAll(" data-archive='");
        try escaped(w, entry.archive_path.?);
        try w.writeAll("' data-member='");
        try escaped(w, entry.member.?);
        try w.writeByte(39);
    }
    if (entry.favorite) try w.writeAll(" data-favorite");
    if (entry.kind == .patch) try w.print(" data-rhdn='{d}'", .{entry.rhdn_id});
    if (entry.media.label) |label| {
        try w.print(" data-catalog-label='zaza-art://catalog/labels/{s}.jpg' data-label-credit='", .{entry.content_hash});
        try escaped(w, label.contributor);
        try w.writeAll("' data-label-source='");
        try escaped(w, label.source);
        try w.writeByte(39);
    }
    if (entry.chosen_cover) |i_cover| try w.print(" data-chosen='{d}'", .{i_cover});
    if (entry.cover_images.len != 0) try w.print(" data-covers='{d}'", .{entry.cover_images.len});
    if (entry.screenshot) |file| try w.print(" data-screenshot='{s}'", .{file});
    if (entry.base_row) |base| try w.print(" data-base='{d}'", .{base});
    inline for (.{ "front", "back", "cart", "spine" }) |face| {
        const file = @field(entry.media, face);
        if (file.len != 0) try w.print(" data-{s}='https://images.launchbox-app.com/{s}'", .{ face, file });
    }
    inline for (std.meta.tags(@import("library.zig").Face)) |key| {
        if (entry.overrides.get(key) != null) {
            const face = @tagName(key);
            try w.print(" data-local-{s}='zaza-art://library/{d}/{s}'", .{ face, i, face });
        }
    }
    if (entry.cover) |name| {
        try w.writeAll(" data-fallback='https://raw.githubusercontent.com/libretro-thumbnails/Nintendo_-_Game_Boy_Advance/master/Named_Boxarts/");
        try artName(w, name);
        try w.writeAll(".png'");
    }
    try w.writeAll("><strong>");
    try escaped(w, entry.title);
    try w.writeAll("</strong><small>");
    if (entry.kind == .patch) try w.writeAll(switch (entry.format) {
        .bps => "BPS",
        .ups => "UPS",
        .xdelta => "xdelta",
        else => "IPS",
    });
    if (entry.base_row) |base| {
        try w.writeAll(" hack for ");
        try escaped(w, entries[base].title);
    } else {
        if (entry.kind == .patch) try w.writeAll(" hack · ");
        try escaped(w, entry.path);
    }
    try w.writeAll("</small>");
    if (entry.base_row != null) {
        try w.writeAll("<span hidden>");
        try escaped(w, entry.path);
        try w.writeAll("</span>");
    }
    if (entry.cover_images.len != 0) {
        try w.writeAll("<template class=cover-names>");
        for (entry.cover_images) |image| {
            try w.writeAll("<span>");
            try escaped(w, @import("library_cover.zig").imageName(image));
            try w.writeAll("</span>");
        }
        try w.writeAll("</template>");
    }
    try w.writeAll("</article>");
}

pub fn escaped(w: *std.Io.Writer, value: []const u8) !void {
    for (value) |c| switch (c) {
        39 => try w.writeAll("&#39;"),
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(c),
    };
}

fn artName(w: *std.Io.Writer, name: []const u8) !void {
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_') {
            try w.writeByte(c);
        } else if (std.mem.indexOfScalar(u8, "&*/:`<>?\\|", c) != null) {
            try w.writeByte('_');
        } else try w.print("%{X:0>2}", .{c});
    }
}

test "library page shows playtime, preserves search rows and restricts the base picker to games" {
    const entries = [_]Entry{
        .{ .path = "renamed.gba", .title = "Game (USA)", .can_continue = true, .cover = "Game (USA)", .kind = .rom, .playtime_ms = 90 * std.time.ms_per_min },
        .{ .path = "Patches/a<b.ips", .title = "a<b", .kind = .patch, .base_row = 0 },
    };
    const html = try render(std.testing.allocator, "/games", &entries, null);
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "Named_Boxarts/Game%20%28USA%29.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "a&lt;b") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-base='0'") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-action=settings") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "zaza-art://library/0/session") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-playtime='5400000' data-duration='1 h 30 min'") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "Most played") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "zaza-letters") != null);
    const filtered = try render(std.testing.allocator, "/games", &entries, .{ .row = 1 });
    defer std.testing.allocator.free(filtered);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "zaza-letters") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "data-action=settings") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "data-playtime=") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "data-row='0'") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "data-row='1'") == null);
}

test "library cartridge label route uses the catalog ROM fingerprint" {
    const sha = "a" ** 40;
    const entry: Entry = .{
        .path = "Test.gba",
        .kind = .rom,
        .title = "Test",
        .content_hash = sha,
        .media = .{ .label = .{ .contributor = "Example", .source = "https://example.org/cart" } },
    };
    var html: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html.deinit();
    try article(&html.writer, &.{entry}, 0, false);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "zaza-art://catalog/labels/" ++ sha ++ ".jpg") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "data-label-credit='Example'") != null);
}
