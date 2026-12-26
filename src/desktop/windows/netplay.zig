const std = @import("std");
const Live = @import("../../netplay/live.zig");
const Layout = @import("../controller_layout.zig");

pub fn choose(a: std.mem.Allocator) !?Live.Config {
    const reply = try @import("web_dialog.zig").run(a, "Netplay", .{ .width = 510, .height = 500 }, @embedFile("netplay.html"), "netplay:") orelse return null;
    return try Live.Config.parse(a, reply);
}

pub fn layout(rom: []const u8) Layout {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &hash, .{});
    return Layout.effective(hash);
}

pub fn title(host: bool, playing: bool) [:0]const u8 {
    if (!playing) return if (host) "Netplay · Waiting for Player 2…" else "Netplay · Connecting to Player 1…";
    return if (host) "Netplay · Player 1" else "Netplay · Player 2";
}
