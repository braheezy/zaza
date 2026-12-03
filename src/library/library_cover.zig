//! Rank images within one patch release. A shared loose folder needs a filename match.
const std = @import("std");
pub const Source = @import("library_archive.zig").Source;
pub const max_bytes = 16 * 1024 * 1024;

pub fn mime(name: []const u8) ?[:0]const u8 {
    const ext = std.fs.path.extension(name);
    inline for (.{ ".png", ".jpg", ".jpeg", ".webp", ".gif" }, .{ "image/png", "image/jpeg", "image/jpeg", "image/webp", "image/gif" }) |suffix, kind| {
        if (std.ascii.eqlIgnoreCase(ext, suffix)) return kind;
    }
    return null;
}

fn normalized(name: []const u8, buf: *[255]u8) []const u8 {
    var n: usize = 0;
    for (std.fs.path.stem(name)) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (n == buf.len) break;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

pub fn ranked(arena: std.mem.Allocator, candidates: []const Source, patch: []const u8, shared: bool) ![]const Source {
    const Scored = struct {
        source: Source,
        score: usize,
        fn less(_: void, a: @This(), b: @This()) bool {
            if (a.score != b.score) return a.score > b.score;
            return std.mem.lessThan(u8, imageName(a.source), imageName(b.source));
        }
    };
    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(arena);
    var patch_buf: [255]u8 = undefined;
    const stem = normalized(patch, &patch_buf);
    for (candidates) |candidate| {
        var buf: [255]u8 = undefined;
        const name = normalized(candidate.name(), &buf);
        const related = stem.len != 0 and std.mem.indexOf(u8, name, stem) != null;
        if (shared and !related) continue;
        var score: usize = 0;
        for ([_][]const u8{ "boxart", "frontcover", "boxfront", "cover", "front", "titlescreen", "screenshot" }, 0..) |word, i| {
            if (std.mem.indexOf(u8, name, word) != null) {
                score = 16 - i;
                break;
            }
        }
        if (std.mem.indexOf(u8, name, "back") != null or std.mem.indexOf(u8, name, "spine") != null) score = 1;
        if (related) score += 2;
        const member = candidate.member orelse candidate.path;
        if (candidate.member != null and std.mem.eql(u8, std.fs.path.dirname(member) orelse "", std.fs.path.dirname(patch) orelse "")) score += 1;
        try scored.append(arena, .{ .source = candidate, .score = score });
    }
    std.mem.sort(Scored, scored.items, {}, Scored.less);
    const images = try arena.alloc(Source, scored.items.len);
    for (scored.items, images) |item, *image| image.* = item.source;
    return images;
}

pub fn imageName(source: Source) []const u8 {
    return source.member orelse source.name();
}

test "library release covers rank front artwork ahead of screenshots and isolate loose patches" {
    const sources = [_]Source{
        .{ .path = "/release/Fan Made Title Screen.png" },  .{ .path = "/release/Box Art.PNG" },
        .{ .path = "/release/Dark Rising screenshot.jpg" }, .{ .path = "/release/Back Cover.png" },
    };
    const ranked_all = try ranked(std.testing.allocator, &sources, "DarkRising.xdelta", false);
    defer std.testing.allocator.free(ranked_all);
    try std.testing.expectEqualStrings("Box Art.PNG", ranked_all[0].name());
    const related = try ranked(std.testing.allocator, &sources, "DarkRising.xdelta", true);
    defer std.testing.allocator.free(related);
    try std.testing.expectEqual(@as(usize, 1), related.len);
    try std.testing.expectEqualStrings("Dark Rising screenshot.jpg", related[0].name());
}
