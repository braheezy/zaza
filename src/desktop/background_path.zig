//! Value semantics keep settings drafts independent of preference reloads and WebView buffers.
const std = @import("std");
const Prefs = @import("preferences.zig");
const Path = @This();

bytes: [std.Io.Dir.max_path_bytes]u8 = undefined,
len: usize = 0,

pub fn slice(self: *const Path) []const u8 {
    return self.bytes[0..self.len];
}

pub fn init(path: []const u8) !Path {
    var result: Path = .{};
    if (path.len > result.bytes.len or std.mem.indexOfScalar(u8, path, 0) != null or
        !std.unicode.utf8ValidateSlice(path) or (path.len > 0 and !std.fs.path.isAbsolute(path)))
        return error.InvalidBackgroundPath;
    @memcpy(result.bytes[0..path.len], path);
    result.len = path.len;
    return result;
}

pub fn jsonStringify(self: *const Path, stream: anytype) !void {
    try stream.write(self.slice());
}

pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Path {
    const path = try std.json.innerParse([]const u8, a, source, options);
    return init(path) catch return error.UnexpectedToken;
}

const key = "background_image";

pub fn load(rom: ?[32]u8) ?Path {
    const value = Prefs.user.get(rom, key) orelse return null;
    if (std.mem.eql(u8, value, "plain")) return .{};
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.hexToBytes(&buf, value) catch return .{};
    return init(path) catch .{};
}

pub fn append(a: std.mem.Allocator, changes: *std.ArrayList(Prefs.Change), rom: ?[32]u8, before: ?Path, after: ?Path) !void {
    if (before == null and after == null) return;
    if (before != null and after != null and std.mem.eql(u8, before.?.slice(), after.?.slice())) return;
    // Encode INI comment delimiters and whitespace in local filenames.
    const value: ?[]const u8 = if (after) |path|
        if (path.len == 0) "plain" else try std.fmt.allocPrint(a, "{x}", .{path.slice()})
    else
        null;
    try changes.append(a, .{ .rom = rom, .key = key, .value = value });
}
