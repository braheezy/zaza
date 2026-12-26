const std = @import("std");
const gba = @import("libzaza");

pub fn choose(io: std.Io) !?[]u8 {
    const a = std.heap.page_allocator;
    const mac = @import("builtin").os.tag == .macos;
    const path = if (mac)
        @import("macos_menu.zig").chooseFile(.card) orelse return null
    else
        try @import("windows/gtk.zig").choose(a, null, "Scan e-Reader Card", .card) orelse return null;
    defer if (!mac) a.free(path);
    return try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(gba.EReader.max_file + 1));
}

pub fn scanLink(io: std.Io, players: []*gba.Emulator) !void {
    for (players) |player| {
        if (player.machine.bus.e_reader == null) continue;
        const data = try choose(io) orelse return;
        defer std.heap.page_allocator.free(data);
        return player.scanCard(data);
    }
}
