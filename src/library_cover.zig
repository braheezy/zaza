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
    var names: [4]Source = undefined;
    var scores: [4]usize = undefined;
    var count: usize = 0;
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
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const other = names[i].member orelse names[i].path;
            if (score > scores[i] or (score == scores[i] and std.mem.lessThan(u8, member, other))) break;
        }
        if (i == names.len) continue;
        count = @min(count + 1, names.len);
        std.mem.copyBackwards(Source, names[i + 1 .. count], names[i .. count - 1]);
        std.mem.copyBackwards(usize, scores[i + 1 .. count], scores[i .. count - 1]);
        names[i] = candidate;
        scores[i] = score;
    }
    return arena.dupe(Source, names[0..count]);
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
