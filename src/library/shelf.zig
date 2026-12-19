const std = @import("std");
const Catalog = @import("catalog.zig");
const Entry = @import("library.zig").Entry;

pub fn javascript(catalog: Catalog) ![:0]u8 {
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
    try catalog.writeHackList(&source.writer);
    try source.writer.writeAll(";\n" ++ @embedFile("library_collections.js") ++ "\n" ++ @embedFile("library_carousel.js") ++ "\n" ++
        @embedFile("library_controller.js"));
    return try source.toOwnedSliceSentinel(0);
}
pub fn collections(a: std.mem.Allocator, entries: []const Entry, json: []const u8) ![:0]const u8 {
    const Groups = @import("collections.zig");
    const req = try std.json.parseFromSliceLeaky(Groups.Request, a, json, .{});
    const hash = if (req.row) |i| (if (i < entries.len) entries[i].content_hash else null) else null;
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
    return std.fmt.allocPrintSentinel(a, "globalThis.libraryCollectionsReply?.({f},{f})", .{
        std.json.fmt(groups, .{}), std.json.fmt(message, .{}),
    }, 0);
}
