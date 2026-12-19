//! ZIP members always use the original desktop folder names.
const std = @import("std");
pub const Layout = enum {
    standard,
    xdg,

    const Folder = enum { Saves, States, Recordings, Cheats, Playtime };

    pub fn folder(self: Layout, kind: Folder) []const u8 {
        const name = @tagName(kind);
        if (self == .standard or kind == .Playtime) return name;
        return switch (kind) {
            .Saves => "saves",
            .States => "states",
            .Recordings => "recordings",
            .Cheats => "cheats",
            .Playtime => name,
        };
    }

    pub fn local(self: Layout, a: std.mem.Allocator, path: []const u8) ![]const u8 {
        if (self == .standard) return path;
        const first = std.mem.sliceTo(path, '/');
        const kind = std.meta.stringToEnum(Folder, first) orelse return path;
        return std.mem.concat(a, u8, &.{ self.folder(kind), path[first.len..] });
    }
};
