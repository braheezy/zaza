//! The file index remembers external destinations and cartridge configurations across launches.
//! Save states and replay bundles remain authoritative on disk.
const std = @import("std");
const zaza = @import("libzaza");
const State = @import("../state/state_file.zig");
const Source = @import("library_archive.zig").Source;
const Database = opaque {};
const Statement = opaque {};
extern "c" fn sqlite3_open([*:0]const u8, *?*Database) c_int;
extern "c" fn sqlite3_close(*Database) c_int;
extern "c" fn sqlite3_busy_timeout(*Database, c_int) c_int;
extern "c" fn sqlite3_exec(*Database, [*:0]const u8, ?*anyopaque, ?*anyopaque, ?*anyopaque) c_int;
extern "c" fn sqlite3_prepare_v2(*Database, [*:0]const u8, c_int, *?*Statement, ?*anyopaque) c_int;
extern "c" fn sqlite3_bind_text(*Statement, c_int, [*]const u8, c_int, ?*anyopaque) c_int;
extern "c" fn sqlite3_step(*Statement) c_int;
extern "c" fn sqlite3_finalize(*Statement) c_int;
extern "c" fn sqlite3_column_text(*Statement, c_int) ?[*:0]const u8;

const Index = struct {
    db: *Database,

    fn open(a: std.mem.Allocator, io: std.Io, root: []const u8) !Index {
        try std.Io.Dir.cwd().createDirPath(io, root);
        const path = try std.fmt.allocPrintSentinel(a, "{s}/Game Files.sqlite", .{root}, 0);
        defer a.free(path);
        var db: ?*Database = null;
        const rc = sqlite3_open(path.ptr, &db);
        const handle = db orelse return error.GameFileIndexUnavailable;
        errdefer _ = sqlite3_close(handle);
        if (rc != 0 or sqlite3_busy_timeout(handle, 1500) != 0) return error.GameFileIndexUnavailable;
        const schema =
            \\CREATE TABLE IF NOT EXISTS configuration (
            \\ source TEXT, image TEXT, state TEXT, save TEXT, base TEXT,
            \\ PRIMARY KEY(source,image,state,save));
            \\CREATE INDEX IF NOT EXISTS configuration_image ON configuration(image);
            \\CREATE TABLE IF NOT EXISTS capture (path TEXT PRIMARY KEY, image TEXT, kind TEXT);
            \\CREATE INDEX IF NOT EXISTS capture_image ON capture(image);
        ;
        if (sqlite3_exec(handle, schema, null, null, null) != 0) return error.GameFileIndexUnavailable;
        return .{ .db = handle };
    }

    fn close(self: Index) void {
        _ = sqlite3_close(self.db);
    }

    fn query(self: Index, sql: [:0]const u8, values: []const []const u8) !*Statement {
        var stmt: ?*Statement = null;
        if (sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != 0) return error.GameFileIndexQuery;
        errdefer _ = sqlite3_finalize(stmt.?);
        for (values, 1..) |value, i| {
            if (sqlite3_bind_text(stmt.?, @intCast(i), value.ptr, @intCast(value.len), null) != 0)
                return error.GameFileIndexQuery;
        }
        return stmt.?;
    }

    fn put(self: Index, sql: [:0]const u8, values: []const []const u8) !void {
        const stmt = try self.query(sql, values);
        defer _ = sqlite3_finalize(stmt);
        if (try next(stmt)) return error.GameFileIndexQuery;
    }

    fn next(stmt: *Statement) !bool {
        return switch (sqlite3_step(stmt)) {
            100 => true,
            101 => false,
            else => error.GameFileIndexQuery,
        };
    }

    fn column(stmt: *Statement, i: c_int) ![]const u8 {
        return std.mem.span(sqlite3_column_text(stmt, i) orelse return error.GameFileIndexQuery);
    }
};

pub const Capture = enum { screenshot, movie };

pub const Location = struct {
    root: []const u8,
    image: [32]u8,

    pub fn rememberGame(self: Location, io: std.Io, source: []const u8, state: [32]u8, save: ?[]const u8, base: []const u8) !void {
        const db = try Index.open(std.heap.page_allocator, io, self.root);
        defer db.close();
        const image_hex = std.fmt.bytesToHex(self.image, .lower);
        const state_hex = std.fmt.bytesToHex(state, .lower);
        try db.put("INSERT OR REPLACE INTO configuration VALUES (?,?,?,?,?)", &.{ source, &image_hex, &state_hex, save orelse "", base });
    }

    pub fn rememberCapture(self: Location, io: std.Io, kind: Capture, path: []const u8) void {
        self.putCapture(io, kind, path) catch |err|
            std.log.warn("indexing exported file {s}: {s}", .{ path, @errorName(err) });
    }

    pub fn putCapture(self: Location, io: std.Io, kind: Capture, path: []const u8) !void {
        const db = try Index.open(std.heap.page_allocator, io, self.root);
        defer db.close();
        const hex = std.fmt.bytesToHex(self.image, .lower);
        // Replacing an export at the same path transfers it to the game that wrote it.
        try db.put("INSERT OR REPLACE INTO capture VALUES (?,?,?)", &.{ path, &hex, @tagName(kind) });
    }
};

pub const File = struct { replay_state: ?[]const u8 = null, kind: enum { save, state, screenshot, recording }, name: []const u8, path: []const u8 };
pub const Variant = struct {
    hash: [32]u8,
    base: []const u8,
    files: std.ArrayList(File) = .empty,
    state_ids: std.ArrayList([]const u8) = .empty,

    fn add(self: *Variant, a: std.mem.Allocator, io: std.Io, file: File) !void {
        for (self.files.items) |other| {
            if (std.mem.eql(u8, other.path, file.path)) return;
        }
        const stat = std.Io.Dir.cwd().statFile(io, file.path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return err,
        };
        if (stat.kind != .file) return;
        try self.files.append(a, .{
            .kind = file.kind,
            .replay_state = file.replay_state,
            .name = try a.dupe(u8, file.name),
            .path = try a.dupe(u8, file.path),
        });
    }

    fn configuration(self: *Variant, a: std.mem.Allocator, io: std.Io, root: []const u8, state: []const u8, save: []const u8) !void {
        if (save.len != 0) try self.add(a, io, .{ .kind = .save, .name = std.fs.path.basename(save), .path = save });
        for (self.state_ids.items) |seen| if (std.mem.eql(u8, seen, state)) return;
        var id: [32]u8 = undefined;
        if (state.len != 64) return error.InvalidStateIdentity;
        _ = try std.fmt.hexToBytes(&id, state);
        try self.state_ids.append(a, try a.dupe(u8, state));
        const dir = try std.fs.path.join(a, &.{ root, "States", state });
        const store: State = .{ .identity = id, .directory = dir, .occupied = @splat(false) };
        for (State.names) |name| {
            try self.add(a, io, .{ .kind = .state, .name = name, .path = try std.fs.path.join(a, &.{ dir, name }) });
        }
        for (try @import("../state/named_states.zig").list(a, io, store)) |named| {
            try self.add(a, io, .{ .kind = .state, .name = named.name, .path = try std.fs.path.join(a, &.{ dir, named.dir, "game.state" }) });
        }
    }
};

fn variant(list: *std.ArrayList(Variant), a: std.mem.Allocator, hash: [32]u8, base: []const u8) !*Variant {
    for (list.items) |*v| if (std.mem.eql(u8, &v.hash, &hash)) return v;
    const v = try list.addOne(a);
    v.* = .{ .hash = hash, .base = try a.dupe(u8, base) };
    return v;
}

pub const Collection = struct {
    variants: []Variant,
    source_error: ?anyerror,
};

fn readImage(gpa: std.mem.Allocator, io: std.Io, base: Source, patch: ?Source, expected: []const u8) ![]u8 {
    const original = try base.read(io, gpa, zaza.max_rom_size);
    errdefer gpa.free(original);
    var fingerprint: [40]u8 = undefined;
    if (patch) |p| {
        const data = try p.read(io, gpa, 64 * 1024 * 1024);
        defer gpa.free(data);
        if (!std.mem.eql(u8, @import("library.zig").fingerprint(data, &fingerprint), expected))
            return error.LibraryFileChanged;
        const bytes = try @import("../desktop/last_session.zig").applyPatch(gpa, original, data);
        gpa.free(original);
        return bytes;
    }
    if (!std.mem.eql(u8, @import("library.zig").fingerprint(original, &fingerprint), expected))
        return error.LibraryFileChanged;
    return original;
}

pub fn collect(a: std.mem.Allocator, io: std.Io, root: []const u8, source_hash: []const u8, rom: ?Source, patch: ?Source) !Collection {
    var variants: std.ArrayList(Variant) = .empty;
    const db = try Index.open(a, io, root);
    defer db.close();
    var source_error: ?anyerror = null;
    var default_hex: [64]u8 = undefined;
    const gpa = std.heap.page_allocator;
    const current = if (rom) |base| readImage(gpa, io, base, patch, source_hash) catch |err| failed: {
        source_error = err;
        break :failed null;
    } else null;
    if (current) |bytes| {
        defer gpa.free(bytes);
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(bytes, &hash, .{});
        default_hex = std.fmt.bytesToHex(hash, .lower);
        const v = try variant(&variants, a, hash, rom.?.name());
        const default_save = try std.fmt.allocPrint(a, "{s}/Saves/{x}.sav", .{ root, &hash });
        // An older replay can identify a different save chip than the ROM signature,
        // including EEPROM whose size was discovered while the game was running.
        for (std.enums.values(zaza.SaveMemory.Kind)) |kind| {
            const state = State.imageIdentity(bytes, zaza.bundled_bios, kind);
            try v.configuration(a, io, root, &std.fmt.bytesToHex(state, .lower), default_save);
        }
    }
    const configs = try db.query(
        "SELECT image,state,save,base FROM configuration WHERE image=? OR image IN " ++
            "(SELECT image FROM configuration WHERE source=?) ORDER BY rowid DESC",
        &.{ if (current != null) &default_hex else "", source_hash },
    );
    defer _ = sqlite3_finalize(configs);
    while (try Index.next(configs)) {
        const hex = try Index.column(configs, 0);
        var hash: [32]u8 = undefined;
        if (hex.len != 64) return error.InvalidCartridgeIdentity;
        _ = try std.fmt.hexToBytes(&hash, hex);
        const v = try variant(&variants, a, hash, try Index.column(configs, 3));
        try v.configuration(a, io, root, try Index.column(configs, 1), try Index.column(configs, 2));
    }
    for (variants.items) |*v| {
        const hex = std.fmt.bytesToHex(v.hash, .lower);
        const captures = try db.query("SELECT kind,path FROM capture WHERE image=? ORDER BY rowid DESC", &.{&hex});
        defer _ = sqlite3_finalize(captures);
        while (try Index.next(captures)) {
            const path = try Index.column(captures, 1);
            try v.add(a, io, .{
                .kind = if (std.mem.eql(u8, try Index.column(captures, 0), "movie")) .recording else .screenshot,
                .name = std.fs.path.basename(path),
                .path = path,
            });
        }
    }
    try findReplays(a, io, root, variants.items);
    return .{ .variants = variants.items, .source_error = source_error };
}

fn findReplays(a: std.mem.Allocator, io: std.Io, root: []const u8, variants: []Variant) !void {
    const recordings = try std.fs.path.join(a, &.{ root, "Recordings" });
    const dir = std.Io.Dir.cwd().openDir(io, recordings, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory) continue;
        const bundle = dir.openDir(io, item.name, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => continue,
            else => return err,
        };
        defer bundle.close(io);
        for (variants) |*v| {
            for (v.state_ids.items) |id| {
                var buf: [80]u8 = undefined;
                const quick = try std.fmt.bufPrint(&buf, "{s}/Quick.state", .{id});
                bundle.access(io, quick, .{}) catch continue;
                const path = try std.fs.path.join(a, &.{ recordings, item.name, "recording.zaza-session" });
                try v.add(a, io, .{ .kind = .recording, .name = try std.fmt.allocPrint(a, "Input recording · {s}", .{item.name}), .path = path, .replay_state = if (@import("../desktop/shared_replay.zig").finished(io, path)) id else null });
                break;
            }
        }
    }
}

test "game details find existing states, saves and replays and keep exports with their game" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bytes = "\xfe\xff\xff\xea" ** 2;
    try tmp.dir.writeFile(io, .{ .sub_path = "First.gba", .data = bytes });
    var first_hex: [40]u8 = undefined;
    const first_key = @import("library.zig").fingerprint(bytes, &first_hex);
    const base: Source = .{ .path = try std.fs.path.join(a, &.{ root, "First.gba" }) };
    const emu = try a.create(zaza.Emulator);
    try emu.init(bytes, .{});
    emu.saveMemory().kind = .sram;
    var store = try State.init(a, io, try std.fs.path.join(a, &.{ root, "States" }), emu, .sram);
    try store.save(a, io, 0, emu);
    try @import("../state/named_states.zig").create(a, io, store, emu, "Before battle");
    const bundle = try std.fs.path.join(a, &.{ root, "Recordings", "123" });
    var recording = try @import("../desktop/desktop_recording.zig").start(a, io, bundle, emu);
    defer recording.close(io);
    try recording.finish(io, emu);
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &hash, .{});
    try tmp.dir.createDirPath(io, "Saves");
    const default_save = try std.fmt.allocPrint(a, "Saves/{x}.sav", .{&hash});
    try tmp.dir.writeFile(io, .{ .sub_path = default_save, .data = "save" });
    const old = (try collect(a, io, root, first_key, base, null)).variants;
    try std.testing.expectEqual(1, old.len);
    try std.testing.expectEqual(4, old[0].files.items.len);
    try std.testing.expectEqualSlices(u8, &hash, &old[0].hash);

    const first: Location = .{ .root = root, .image = hash };
    const custom = try std.fs.path.join(a, &.{ root, "custom.sav" });
    try tmp.dir.writeFile(io, .{ .sub_path = "custom.sav", .data = "save" });
    try first.rememberGame(io, first_key, store.identity, custom, "First.gba");
    const export_path = try std.fs.path.join(a, &.{ root, "export.png" });
    const movie = try std.fs.path.join(a, &.{ root, "movie.mov" });
    try tmp.dir.writeFile(io, .{ .sub_path = "export.png", .data = "export" });
    try tmp.dir.writeFile(io, .{ .sub_path = "movie.mov", .data = "movie" });
    try first.putCapture(io, .screenshot, export_path);
    try first.putCapture(io, .movie, movie);
    const indexed = (try collect(a, io, root, first_key, base, null)).variants;
    try std.testing.expectEqual(7, indexed[0].files.items.len);

    const patch: Source = .{ .path = try std.fs.path.join(a, &.{ root, "hack.ips" }) };
    const patch_bytes = "PATCH\x00\x00\x00\x00\x01zEOF";
    var patch_hex: [40]u8 = undefined;
    const patch_key = @import("library.zig").fingerprint(patch_bytes, &patch_hex);
    try tmp.dir.writeFile(io, .{ .sub_path = "hack.ips", .data = patch_bytes });
    const patched = (try collect(a, io, root, patch_key, base, patch)).variants;
    try std.testing.expectEqual(1, patched.len);
    try std.testing.expectEqual(0, patched[0].files.items.len);
    const second: Location = .{ .root = root, .image = patched[0].hash };
    try second.rememberGame(io, patch_key, [_]u8{1} ** 32, null, "First.gba");
    try second.putCapture(io, .screenshot, export_path);
    try tmp.dir.deleteFile(io, "movie.mov");
    const remaining = (try collect(a, io, root, first_key, base, null)).variants;
    try std.testing.expectEqual(5, remaining[0].files.items.len);
    const remembered_patch = (try collect(a, io, root, patch_key, null, patch)).variants;
    try std.testing.expectEqual(1, remembered_patch.len);
    try std.testing.expectEqual(1, remembered_patch[0].files.items.len);
    try std.testing.expectEqual(.screenshot, remembered_patch[0].files.items[0].kind);
    try std.testing.expectEqualStrings(export_path, remembered_patch[0].files.items[0].path);
    try tmp.dir.writeFile(io, .{ .sub_path = "First.gba", .data = "different image" });
    const changed = try collect(a, io, root, first_key, base, null);
    try std.testing.expectEqual(error.LibraryFileChanged, changed.source_error.?);
    try std.testing.expectEqual(1, changed.variants.len);
    try std.testing.expectEqualSlices(u8, &hash, &changed.variants[0].hash);
}

/// Paths in these rows are handed to the backup writer for relocation. SQLite
/// stays behind this index interface and never becomes part of the archive format.
pub const Inventory = struct {
    pub const Game = struct { source: []const u8, image: []const u8, state: []const u8, save: []const u8, base: []const u8 };
    pub const Media = struct { image: []const u8, kind: Capture, path: []const u8 };
    games: []Game = &.{},
    media: []Media = &.{},

    pub fn read(a: std.mem.Allocator, io: std.Io, root: []const u8) !Inventory {
        const path = try std.fs.path.join(a, &.{ root, "Game Files.sqlite" });
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        const db = try Index.open(a, io, root);
        defer db.close();
        const games = try db.query("SELECT source,image,state,save,base FROM configuration ORDER BY rowid DESC", &.{});
        defer _ = sqlite3_finalize(games);
        var rows: std.ArrayList(Game) = .empty;
        while (try Index.next(games)) {
            try rows.append(a, .{
                .source = try a.dupe(u8, try Index.column(games, 0)),
                .image = try a.dupe(u8, try Index.column(games, 1)),
                .state = try a.dupe(u8, try Index.column(games, 2)),
                .save = try a.dupe(u8, try Index.column(games, 3)),
                .base = try a.dupe(u8, std.fs.path.basename(try Index.column(games, 4))),
            });
        }
        const media = try db.query("SELECT image,kind,path FROM capture", &.{});
        defer _ = sqlite3_finalize(media);
        var captures: std.ArrayList(Media) = .empty;
        while (try Index.next(media)) {
            try captures.append(a, .{ .image = try a.dupe(u8, try Index.column(media, 0)), .kind = std.meta.stringToEnum(Capture, try Index.column(media, 1)) orelse return error.InvalidCapture, .path = try a.dupe(u8, try Index.column(media, 2)) });
        }
        return .{ .games = rows.items, .media = captures.items };
    }

    pub fn merge(self: Inventory, a: std.mem.Allocator, io: std.Io, root: []const u8) !void {
        if (self.games.len == 0 and self.media.len == 0) return;
        const db = try Index.open(a, io, root);
        defer db.close();
        try db.put("BEGIN IMMEDIATE", &.{});
        errdefer db.put("ROLLBACK", &.{}) catch {};
        for (self.games) |g| {
            const save = if (g.save.len == 0) "" else try std.fs.path.join(a, &.{ root, g.save });
            try db.put("INSERT OR REPLACE INTO configuration VALUES (?,?,?,?,?)", &.{ g.source, g.image, g.state, save, g.base });
        }
        for (self.media) |m| try db.put("INSERT OR REPLACE INTO capture VALUES (?,?,?)", &.{
            try std.fs.path.join(a, &.{ root, m.path }), m.image, @tagName(m.kind),
        });
        try db.put("COMMIT", &.{});
    }
};
