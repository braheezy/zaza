const std = @import("std");
const Named = @import("../../state/named_states.zig");
const Store = @import("../../state/state_file.zig");

pub const Choice = @import("../game_session.zig").StateChoice;

pub fn choose(arena: std.mem.Allocator, io: std.Io, store: Store, game: []const u8, entries: []Named.Entry, recovering: bool) !?Choice {
    var html: std.Io.Writer.Allocating = .init(arena);
    const w = &html.writer;
    try w.writeAll(@embedFile("state_manager.html"));
    try @import("../../library/library_page.zig").escaped(w, game);
    try w.writeAll("</p><section>");
    var slots = store;
    slots.refresh(io);
    if (recovering) {
        try w.writeAll("<style>#create,.rename,.delete{display:none}</style>");
        for (slots.occupied, 0..) |occupied, slot| {
            if (!occupied) continue;
            try w.print("<p><button data-slot='{d}'>", .{slot});
            if (slot == 0) try w.writeAll("Load quick state") else try w.print("Load slot {d}", .{slot});
            try w.writeAll("</button></p>");
        }
    } else {
        for (slots.occupied, 0..) |occupied, slot| {
            try w.print("<div class=slot data-index='{d}'><strong>", .{slot});
            if (slot == 0) try w.writeAll("Quick state") else try w.print("Slot {d}", .{slot});
            try w.writeAll("</strong>");
            try w.writeAll(if (occupied) "<span>Saved</span>" else "<span>Empty</span>");
            const replace = occupied and slot != 0;
            try w.writeAll(if (replace) "<button data-replace>Replace…</button>" else "<button data-save>Save</button>");
            try w.print("<button data-slot='{d}' {s}>Load</button>", .{ slot, if (occupied) @as([]const u8, "") else "disabled" });
            if (slot != 0) try w.writeAll(if (occupied) "<button data-delete>Delete…</button>" else "<button disabled>Delete…</button>");
            try w.writeAll("</div>");
        }
        try w.writeAll("<h2>Named states</h2>");
    }
    if (entries.len == 0) try w.writeAll("<p>No named states yet.</p>");
    for (entries) |entry| {
        try w.writeAll("<article><img alt='' ");
        const path = try std.fs.path.join(arena, &.{ store.directory, entry.dir, "preview.png" });
        if (std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024))) |png| {
            const enc = std.base64.standard.Encoder;
            const buffer = try arena.alloc(u8, enc.calcSize(png.len));
            try w.print("src='data:image/png;base64,{s}'", .{enc.encode(buffer, png)});
        } else |_| {}
        try w.writeAll("><div><strong>");
        try @import("../../library/library_page.zig").escaped(w, entry.name);
        try w.print("</strong><time data-ms='{d}'></time></div>", .{entry.timestamp});
        try w.writeAll("<button class='load'>Load</button><button class='rename'>Rename…</button><button class='delete'>Delete…</button></article>");
    }
    try w.writeAll("</section><footer><button id='done'>Done</button></footer></main><dialog><label><span></span><input form='editor'></label><p id='error' role='alert'></p><form id='editor'><button id='cancel' type='button'>Cancel</button><button id='accept'></button></form></dialog><script>" ++ @embedFile("state_manager.js") ++ "</script>\x00");
    const result = try @import("web_dialog.zig").run(arena, "Manage Save States", .{ .width = 680, .height = 460 }, @ptrCast(html.written().ptr), "action:") orelse return null;
    return try std.json.parseFromSliceLeaky(Choice, arena, result, .{});
}
