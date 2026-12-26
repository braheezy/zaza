const std = @import("std");
const Live = @import("../../netplay/live.zig");
const Layout = @import("../controller_layout.zig");

pub fn choose(a: std.mem.Allocator) !?Live.Config {
    const reply = try @import("web_dialog.zig").run(a, "Netplay", .{ .width = 510, .height = 568 }, @embedFile("netplay.html"), "netplay:") orelse return null;
    return try Live.Config.parse(a, reply);
}

pub fn layout(rom: []const u8) Layout {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(rom, &hash, .{});
    return Layout.effective(hash);
}

pub fn waiting(host: bool) [:0]const u8 {
    return if (host) "Netplay · Waiting for Player 2…" else "Netplay · Connecting to Player 1…";
}

pub fn title(buf: *[160]u8, host: bool, status: Live.Control.Status) [:0]const u8 {
    if (status.retry_seconds != 0) return std.fmt.bufPrintZ(buf, "Netplay · Reconnecting · {d}s left", .{status.retry_seconds}) catch unreachable;
    const state: []const u8 = if (status.stalled) "Stalled" else if (status.requested)
        (if (status.paused) "Resuming…" else "Pausing…")
    else if (status.paused) switch (status.reset) {
        .idle => "Paused · F5 reset · Space resume",
        .waiting => "Reset requested · Space cancels",
        .invited => "F5 to reset both · Space cancels",
        .approved => "Resetting both games…",
        .complete => "Reset complete · Space resume",
    } else "Playing";
    var ms: [24]u8 = undefined;
    const latency: []const u8 = if (status.rtt_ms) |rtt|
        if (rtt == 0) "<1 ms" else std.fmt.bufPrint(&ms, "{d} ms", .{rtt}) catch unreachable
    else
        "…";
    const save: []const u8 = switch (status.save) {
        .idle => "",
        .pending => "Save pending · ",
        .confirmed => "Save verified · ",
    };
    return std.fmt.bufPrintZ(buf, "P{d} · {s}{s} · RTT {s} · Stalls {d}", .{
        @as(u8, if (host) 1 else 2), save, state, latency, status.stalls,
    }) catch unreachable;
}
