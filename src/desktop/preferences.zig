//! Desktop preference snapshots belong to the UI thread. Each save merges its changed
//! keys into the latest file under a lock shared by all player processes.
const std = @import("std");
const builtin = @import("builtin");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Store = @This();
const filename = "zaza.ini";
const limit = 8 * 1024 * 1024;

pub var user: Store = undefined;

io: std.Io,
allocator: Allocator,
path: []const u8,
text: []const u8 = "",

pub fn userPath(init: std.process.Init) ![]const u8 {
    const a = init.arena.allocator();
    const env = init.environ_map;
    if (builtin.os.tag == .windows) {
        const root = env.get("APPDATA") orelse return error.MissingConfigDirectory;
        return std.fs.path.join(a, &.{ root, "Zaza", filename });
    }
    if (env.get("XDG_CONFIG_HOME")) |root| {
        if (std.fs.path.isAbsolute(root)) return std.fs.path.join(a, &.{ root, "zaza", filename });
    }
    const home = env.get("HOME") orelse return error.MissingConfigDirectory;
    const root = if (builtin.os.tag == .macos) "Library/Application Support/Zaza" else ".config/zaza";
    return std.fs.path.join(a, &.{ home, root, filename });
}

fn read(store: Store) ![]const u8 {
    return Dir.cwd().readFileAlloc(store.io, store.path, store.allocator, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}

pub fn reload(store: *Store) !void {
    const text = try store.read();
    store.allocator.free(store.text);
    store.text = text;
}

fn sectionName(rom: ?[32]u8, buf: *[69]u8) []const u8 {
    if (rom) |id| return std.fmt.bufPrint(buf, "game.{x}", .{&id}) catch unreachable;
    return "defaults";
}

pub const Line = union(enum) {
    section: []const u8,
    property: struct { key: []const u8, value: []const u8 },
    other,

    pub fn parse(raw: []const u8) Line {
        // Values written by the desktop contain no comment delimiters or escapes.
        const end = std.mem.indexOfAny(u8, raw, ";#") orelse raw.len;
        const s = std.mem.trim(u8, raw[0..end], " \t\r");
        if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') {
            return .{ .section = s[1 .. s.len - 1] };
        }
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse return .other;
        return .{ .property = .{
            .key = std.mem.trimEnd(u8, s[0..eq], " \t"),
            .value = std.mem.trimStart(u8, s[eq + 1 ..], " \t"),
        } };
    }
};

pub fn get(store: Store, rom: ?[32]u8, key: []const u8) ?[]const u8 {
    var buf: [69]u8 = undefined;
    const section = sectionName(rom, &buf);
    var active = false;
    var result: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, store.text, '\n');
    while (lines.next()) |raw| switch (Line.parse(raw)) {
        .section => |name| active = std.mem.eql(u8, section, name),
        .property => |kv| if (active and std.mem.eql(u8, key, kv.key)) {
            result = kv.value;
        },
        .other => {},
    };
    return result;
}

pub fn number(store: Store, rom: ?[32]u8, key: []const u8) ?u8 {
    return std.fmt.parseInt(u8, store.get(rom, key) orelse return null, 10) catch null;
}

// Enable only after RAdmin verifies Zaza. Ignore pre-approval preferences.
pub const hardcore_approved = false;

pub fn hardcore(store: Store) bool {
    return hardcore_approved and store.number(null, "achievement_hardcore") == 1;
}

pub fn resumeOnLaunch(store: Store) bool {
    return (store.number(null, "resume_on_launch") orelse 1) != 0;
}

pub fn trackPlaytime(store: Store) bool {
    return (store.number(null, "track_playtime") orelse 1) != 0;
}

pub const Change = struct {
    rom: ?[32]u8,
    key: []const u8,
    value: ?[]const u8,
    expected: ?struct { value: ?[]const u8 } = null,

    pub fn integer(a: Allocator, rom: ?[32]u8, key: []const u8, value: ?u8) !Change {
        return .{ .rom = rom, .key = key, .value = if (value) |v| try std.fmt.allocPrint(a, "{d}", .{v}) else null };
    }

    fn apply(change: Change, a: Allocator, text: []const u8) ![]const u8 {
        var buf: [69]u8 = undefined;
        const section = sectionName(change.rom, &buf);
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        var active = false;
        var inserted = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const newline = lines.peek() != null;
            switch (Line.parse(raw)) {
                .section => |name| {
                    active = std.mem.eql(u8, section, name);
                    if (active and !inserted) {
                        if (change.value) |v| {
                            try w.print("{s}\n{s}={s}\n", .{ raw, change.key, v });
                            inserted = true;
                            continue;
                        }
                    }
                },
                .property => |kv| if (active and std.mem.eql(u8, kv.key, change.key)) continue,
                .other => {},
            }
            try w.writeAll(raw);
            if (newline) try w.writeByte('\n');
        }
        if (!inserted) {
            if (change.value) |v| {
                if (text.len > 0 and text[text.len - 1] != '\n') try w.writeByte('\n');
                if (text.len > 0) try w.writeByte('\n');
                try w.print("[{s}]\n{s}={s}\n", .{ section, change.key, v });
            }
        }
        if (out.written().len > limit) return error.FileTooBig;
        return out.toOwnedSlice();
    }
};

pub fn save(store: *Store, changes: []const Change) !void {
    const dir = try Dir.cwd().createDirPathOpen(store.io, std.fs.path.dirname(store.path).?, .{});
    defer dir.close(store.io);
    const lock = try dir.createFile(store.io, "zaza.ini.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(store.io);

    var text = try store.read();
    errdefer store.allocator.free(text);
    for (changes) |change| {
        if (change.expected) |expected| {
            var latest = store.*;
            latest.text = text;
            const current = latest.get(change.rom, change.key);
            if ((current == null) != (expected.value == null) or
                (current != null and !std.mem.eql(u8, current.?, expected.value.?))) return error.PreferencesChanged;
        }
        const next = try change.apply(store.allocator, text);
        store.allocator.free(text);
        text = next;
    }
    // Saving an unmodified factory setup still creates an editable user file.
    if (text.len == 0) text = try store.allocator.dupe(u8, "[defaults]\n");
    var output = try dir.createFileAtomic(store.io, filename, .{ .replace = true });
    defer output.deinit(store.io);
    try output.file.writeStreamingAll(store.io, text);
    try output.replace(store.io);
    store.allocator.free(store.text);
    store.text = text;
}

pub fn saveNumber(rom: ?[32]u8, key: []const u8, value: ?u8) !void {
    var buf: [3]u8 = undefined;
    try user.save(&.{.{ .rom = rom, .key = key, .value = if (value) |v|
        std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable
    else
        null }});
}

test "portable preferences merge stale player drafts and clear only the selected override" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, filename });
    defer a.free(path);
    const hand_edited = "# keep this comment\r\n[shortcutKey]\r\nquit=Esc\r\n";
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = hand_edited });
    var first: Store = .{ .io = io, .allocator = a, .path = path };
    var second = first;
    defer a.free(first.text);
    defer a.free(second.text);
    try first.reload();
    try second.reload();
    const rom: [32]u8 = @splat(0xaf);
    try first.save(&.{
        .{ .rom = null, .key = "volume", .value = "70" },
        .{ .rom = rom, .key = "volume", .value = "20" },
    });
    try second.save(&.{.{ .rom = rom, .key = "keyboard", .value = "x,z,left_shift,enter,right,left,up,down,s,a" }});
    try first.save(&.{.{ .rom = rom, .key = "volume", .value = null }});
    try second.reload();
    try std.testing.expectEqual(@as(?u8, 70), second.number(null, "volume"));
    try std.testing.expectEqual(null, second.get(rom, "volume"));
    try std.testing.expectEqualStrings("x,z,left_shift,enter,right,left,up,down,s,a", second.get(rom, "keyboard").?);
    try std.testing.expect(std.mem.startsWith(u8, second.text, hand_edited));
}
