//! Versioned, local ZIP backups. Only managed files with portable identities belong here.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const zip = std.zip;
const eql = std.mem.eql;
const marker = "zaza-backup-version";
const version = "1\n";
const library = "library.json";
const inventory_name = "game-files.json";
const settings = "zaza.ini";
const max_entries = 32_000;
const max_bytes = std.math.maxInt(u32) - 1;
const max_metadata = 8 * 1024 * 1024;

pub const Profile = struct { root: []const u8, config: []const u8 };
pub const Preference = struct {
    game: []const u8,
    kind: enum { favorite, played, rhdn, cover, base },
    number: i64 = 0,
    text: []const u8 = "",
};

fn isHash(s: []const u8, length: usize) bool {
    if (s.len != length) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn digits(s: []const u8) bool {
    if (s.len == 0 or s.len > 39) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn isSlot(name: []const u8) bool {
    for (@import("../state/state_file.zig").names) |slot| if (eql(u8, slot, name)) return true;
    return false;
}

fn safeName(s: []const u8) bool {
    if (s.len == 0 or s.len > 255 or s[0] == '.' or s[s.len - 1] == '.') return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.", c) == null) return false;
    return true;
}

fn managed(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    const kind = parts.next().?;
    const id = parts.next() orelse return false;
    const child = parts.next();
    if (child == null) {
        if (id.len < 64 or !isHash(id[0..64], 64)) return false;
        const ext = id[64..];
        return (eql(u8, kind, "Saves") and (eql(u8, ext, ".sav") or eql(u8, ext, ".sav.rtc"))) or
            (eql(u8, kind, "Cheats") and eql(u8, ext, ".json"));
    }
    const leaf = parts.next();
    if (parts.next() != null) return false;
    if (eql(u8, kind, "Files") and isHash(id, 64) and leaf == null) {
        return safeName(child.?) and std.mem.startsWith(u8, child.?, "file-") and
            (std.mem.endsWith(u8, child.?, ".png") or std.mem.endsWith(u8, child.?, ".mov") or
                std.mem.endsWith(u8, child.?, ".sav") or std.mem.endsWith(u8, child.?, ".sav.rtc"));
    }
    if (eql(u8, kind, "States") and isHash(id, 64)) {
        if (leaf) |name| return safeName(child.?) and (eql(u8, name, "game.state") or eql(u8, name, "preview.png"));
        return isSlot(child.?) or eql(u8, child.?, "clock.json");
    }
    if (eql(u8, kind, "Recordings") and digits(id)) {
        if (leaf) |name| return isHash(child.?, 64) and eql(u8, name, "Quick.state");
        return eql(u8, child.?, "recording.zaza-session");
    }
    return false;
}

const Member = struct { name: []const u8, offset: u32, size: u32, crc: u32 };
const Archive = struct {
    a: Allocator,
    file: Io.File,
    io: Io,
    offset: u64 = 0,
    entries: std.ArrayList(Member) = .empty,

    fn write(self: *Archive, bytes: []const u8) !void {
        if (self.offset + bytes.len > max_bytes) return error.BackupTooLarge;
        try self.file.writePositionalAll(self.io, bytes, self.offset);
        self.offset += bytes.len;
    }

    fn headerBytes(comptime T: type, header: T) [@sizeOf(T)]u8 {
        var bytes: [@sizeOf(T)]u8 = undefined;
        var out = Io.Writer.fixed(&bytes);
        out.writeStruct(header, .little) catch unreachable;
        return bytes;
    }

    fn add(self: *Archive, name: []const u8, source: union(enum) { file: Io.File, bytes: []const u8 }) !void {
        if (self.entries.items.len == max_entries) return error.BackupTooLarge;
        const offset: u32 = @intCast(self.offset);
        try self.write(&@as([@sizeOf(zip.LocalFileHeader)]u8, @splat(0)));
        try self.write(name);
        var hash = std.hash.Crc32.init();
        const start = self.offset;
        switch (source) {
            .bytes => |bytes| {
                try self.write(bytes);
                hash.update(bytes);
            },
            .file => |file| {
                var buf: [64 * 1024]u8 = undefined;
                const size = try file.length(self.io);
                if (size > max_bytes - self.offset) return error.BackupTooLarge;
                while (self.offset - start < size) {
                    const want = @min(buf.len, size - (self.offset - start));
                    const n = try file.readPositionalAll(self.io, buf[0..want], self.offset - start);
                    if (n != want) return error.BackupFileChanged;
                    try self.write(buf[0..n]);
                    hash.update(buf[0..n]);
                }
            },
        }
        const size: u32 = @intCast(self.offset - start);
        const entry: Member = .{ .name = try self.a.dupe(u8, name), .offset = offset, .size = size, .crc = hash.final() };
        const header: zip.LocalFileHeader = .{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 33,
            .crc32 = entry.crc,
            .compressed_size = size,
            .uncompressed_size = size,
            .filename_len = @intCast(name.len),
            .extra_len = 0,
        };
        try self.file.writePositionalAll(self.io, &headerBytes(zip.LocalFileHeader, header), offset);
        try self.entries.append(self.a, entry);
    }

    fn finish(self: *Archive) !void {
        const start: u32 = @intCast(self.offset);
        for (self.entries.items) |item| {
            try self.write(&headerBytes(zip.CentralDirectoryFileHeader, .{
                .signature = zip.central_file_header_sig,
                .version_made_by = 20,
                .version_needed_to_extract = 20,
                .flags = @bitCast(@as(u16, 0)),
                .compression_method = .store,
                .last_modification_time = 0,
                .last_modification_date = 33,
                .crc32 = item.crc,
                .compressed_size = item.size,
                .uncompressed_size = item.size,
                .filename_len = @intCast(item.name.len),
                .extra_len = 0,
                .comment_len = 0,
                .disk_number = 0,
                .internal_file_attributes = 0,
                .external_file_attributes = 0,
                .local_file_header_offset = item.offset,
            }));
            try self.write(item.name);
        }
        const count: u16 = @intCast(self.entries.items.len);
        try self.write(&headerBytes(zip.EndRecord, .{
            .signature = zip.end_record_sig,
            .disk_number = 0,
            .central_directory_disk_number = 0,
            .record_count_disk = count,
            .record_count_total = count,
            .central_directory_size = @intCast(self.offset - start),
            .central_directory_offset = start,
            .comment_len = 0,
        }));
    }
};

const Attachments = struct {
    archive: *Archive,
    root: []const u8,
    paths: std.StringHashMapUnmanaged(void) = .empty,

    fn add(self: *Attachments, source: []const u8, name: []const u8) !bool {
        if (self.paths.contains(name)) return true;
        const file = Dir.cwd().openFile(self.archive.io, source, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => return err,
        };
        defer file.close(self.archive.io);
        if ((try file.stat(self.archive.io)).kind != .file) return error.InvalidBackupEntry;
        try self.archive.add(name, .{ .file = file });
        try self.paths.put(self.archive.a, name, {});
        return true;
    }

    fn relocate(self: *Attachments, source: []const u8, ext: []const u8) ![]const u8 {
        if (source.len == 0) return "";
        const a = self.archive.a;
        if (std.mem.startsWith(u8, source, self.root) and source.len > self.root.len and source[self.root.len] == std.fs.path.sep) {
            const rel = try a.dupe(u8, source[self.root.len + 1 ..]);
            std.mem.replaceScalar(u8, rel, std.fs.path.sep, '/');
            if (std.mem.startsWith(u8, rel, "Files/") and managed(rel)) return rel;
            if (std.mem.startsWith(u8, rel, "Saves/") and managed(rel) and eql(u8, ext, ".sav")) return rel;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(source, &digest, .{});
        const stem = std.fs.path.stem(std.fs.path.basename(source));
        var label: [128]u8 = undefined;
        const len = @min(stem.len, label.len);
        for (stem[0..len], label[0..len]) |c, *out| out.* = if (std.ascii.isAlphanumeric(c) or c == '-') c else '_';
        return std.fmt.allocPrint(a, "Files/{x}/file-{s}{s}", .{ &digest, label[0..len], ext });
    }

    fn writeInventory(self: *Attachments, comptime Inventory: type) !void {
        const a = self.archive.a;
        var index = try Inventory.read(a, self.archive.io, self.root);
        for (index.games) |*game| {
            const source = game.save;
            game.save = try self.relocate(source, ".sav");
            if (!std.mem.startsWith(u8, game.save, "Files/")) continue;
            if (!try self.add(source, game.save)) {
                game.save = "";
                continue;
            }
            _ = try self.add(try std.mem.concat(a, u8, &.{ source, ".rtc" }), try std.mem.concat(a, u8, &.{ game.save, ".rtc" }));
        }
        var kept: usize = 0;
        for (index.media) |m| {
            const name = try self.relocate(m.path, if (m.kind == .movie) ".mov" else ".png");
            if (!try self.add(m.path, name)) continue;
            index.media[kept] = .{ .image = m.image, .kind = m.kind, .path = name };
            kept += 1;
        }
        index.media = index.media[0..kept];
        const json = try std.json.Stringify.valueAlloc(a, index, .{});
        if (json.len > max_metadata) return error.BackupTooLarge;
        try self.archive.add(inventory_name, .{ .bytes = json });
    }
};

pub fn exportZip(a: Allocator, io: Io, profile: Profile, path: []const u8, preferences: []const Preference, comptime Inventory: type) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var output = try Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer output.deinit(io);
    var archive: Archive = .{ .a = temp, .io = io, .file = output.file };
    try archive.add(marker, .{ .bytes = version });
    const json = try std.json.Stringify.valueAlloc(temp, preferences, .{});
    if (json.len > max_metadata) return error.BackupTooLarge;
    try archive.add(library, .{ .bytes = json });
    const ini = Dir.cwd().readFileAlloc(io, profile.config, temp, .limited(max_metadata)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    try archive.add(settings, .{ .bytes = ini });
    for ([_][]const u8{ "Saves", "States", "Recordings", "Cheats" }) |folder| {
        const dir = Dir.cwd().openDir(io, try std.fs.path.join(temp, &.{ profile.root, folder }), .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const name = try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, entry.path });
            defer a.free(name);
            if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
            if (!managed(name)) continue;
            const file = try entry.dir.openFile(io, entry.basename, .{ .follow_symlinks = false });
            defer file.close(io);
            try archive.add(name, .{ .file = file });
        }
    }
    var attachments: Attachments = .{ .root = profile.root, .archive = &archive };
    try attachments.writeInventory(Inventory);
    try archive.finish();
    try output.file.sync(io);
    try output.replace(io);
}

fn verifyCrc(io: Io, file: Io.File, size: u64, expected: u32) !void {
    var buf: [64 * 1024]u8 = undefined;
    var crc = std.hash.Crc32.init();
    var pos: u64 = 0;
    while (pos < size) {
        const n = try file.readPositionalAll(io, buf[0..@min(size - pos, buf.len)], pos);
        if (n == 0) return error.DamagedBackup;
        crc.update(buf[0..n]);
        pos += n;
    }
    if (crc.final() != expected) return error.DamagedBackup;
}

// Descend one component at a time so a symlink inside the profile cannot redirect a restore.
fn parentDir(root: Dir, io: Io, name: []const u8) !Dir {
    var dir = try root.openDir(io, ".", .{});
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (parts.index == null) break;
        dir.createDir(io, part, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try dir.openDir(io, part, .{ .follow_symlinks = false });
        dir.close(io);
        dir = next;
    }
    return dir;
}

pub const Restored = struct { preferences: []Preference, config: @import("desktop_config.zig") };

/// The caller owns the result arena and holds the profile lock through the metadata merge.
pub fn restoreZip(a: Allocator, io: Io, profile: Profile, path: []const u8, comptime Inventory: type) !Restored {
    const root = try Dir.cwd().createDirPathOpen(io, profile.root, .{});
    defer root.close(io);
    var random: [12]u8 = undefined;
    io.random(&random);
    const temp = try std.fmt.allocPrint(a, ".restore-{x}", .{&random});
    try root.createDir(io, temp, .default_dir);
    var keep_recovery = false;
    defer if (!keep_recovery) root.deleteTree(io, temp) catch {};
    const stage = try root.openDir(io, temp, .{});
    defer stage.close(io);
    const archive = try Dir.cwd().openFile(io, path, .{});
    defer archive.close(io);
    const archive_size = try archive.length(io);
    if (archive_size > max_bytes) return error.BackupTooLarge;
    var buf: [8192]u8 = undefined;
    var reader = archive.reader(io, &buf);
    var it = try zip.Iterator.init(&reader);
    if (it.cd_zip_offset > archive_size or it.cd_size > archive_size - it.cd_zip_offset or it.cd_record_count > max_entries) return error.InvalidBackup;
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    while (try it.next()) |entry| {
        if (entry.file_offset > archive_size or entry.compressed_size > archive_size - entry.file_offset) return error.DamagedBackup;
        if (names.count() == max_entries or entry.uncompressed_size > max_bytes - total) return error.BackupTooLarge;
        total += entry.uncompressed_size;
        var name_buf: [512]u8 = undefined;
        if (entry.filename_len == 0 or entry.filename_len > name_buf.len) return error.InvalidBackupEntry;
        const name = name_buf[0..entry.filename_len];
        try reader.seekTo(entry.header_zip_offset + @sizeOf(zip.CentralDirectoryFileHeader));
        try reader.interface.readSliceAll(name);
        const meta = eql(u8, name, inventory_name) or eql(u8, name, marker) or eql(u8, name, library) or eql(u8, name, settings);
        if (!meta and !managed(name)) return error.InvalidBackupEntry;
        if (meta and entry.uncompressed_size > max_metadata) return error.BackupTooLarge;
        const lower = try std.ascii.allocLowerString(a, name);
        const member_name = try a.dupe(u8, name);
        const key = try names.getOrPut(a, lower);
        if (key.found_existing) return error.InvalidBackupEntry;
        key.value_ptr.* = member_name;
        try entry.extract(&reader, .{}, &name_buf, stage);
        const file = try stage.openFile(io, name, .{});
        defer file.close(io);
        try verifyCrc(io, file, entry.uncompressed_size, entry.crc32);
        if (!meta or eql(u8, name, settings)) try files.append(a, member_name);
    }
    if (!names.contains(inventory_name) or !names.contains(marker) or !names.contains(library) or !names.contains(settings)) return error.InvalidBackup;
    if (!eql(u8, try stage.readFileAlloc(io, marker, a, .limited(16)), version)) return error.UnsupportedBackupVersion;
    const preferences = try std.json.parseFromSliceLeaky([]Preference, a, try stage.readFileAlloc(io, library, a, .limited(max_metadata)), .{});
    for (preferences) |p| {
        if (!isHash(p.game, 40) or p.text.len > 8192 or std.mem.indexOfScalar(u8, p.text, 0) != null) return error.InvalidBackupEntry;
        switch (p.kind) {
            .favorite => if (p.number != 0 and p.number != 1) return error.InvalidBackupEntry,
            .played => if (p.number < 0) return error.InvalidBackupEntry,
            .rhdn => if (std.math.cast(u32, p.number) == null) return error.InvalidBackupEntry,
            .cover, .base => {},
        }
    }
    const index = try std.json.parseFromSliceLeaky(Inventory, a, try stage.readFileAlloc(io, inventory_name, a, .limited(max_metadata)), .{});
    for (index.games) |g| {
        if (!isHash(g.image, 64) or !isHash(g.state, 64) or !isHash(g.source, 40) or g.base.len > 4096 or std.mem.indexOfScalar(u8, g.base, 0) != null) return error.InvalidBackupEntry;
        if (g.save.len == 0) continue;
        if (!managed(g.save) or !std.mem.endsWith(u8, g.save, ".sav")) return error.InvalidBackupEntry;
        if (std.mem.startsWith(u8, g.save, "Files/") and !eql(u8, names.get(try std.ascii.allocLowerString(a, g.save)) orelse "", g.save)) return error.InvalidBackupEntry;
    }
    for (index.media) |m| {
        if (!isHash(m.image, 64) or !managed(m.path) or !std.mem.startsWith(u8, m.path, "Files/") or
            !std.mem.endsWith(u8, m.path, if (m.kind == .movie) ".mov" else ".png") or !eql(u8, names.get(try std.ascii.allocLowerString(a, m.path)) orelse "", m.path)) return error.InvalidBackupEntry;
    }
    const config_dir = try Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(profile.config) orelse ".", .{});
    defer config_dir.close(io);
    const lock = try config_dir.createFile(io, "zaza.ini.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    const ini = try stage.readFileAlloc(io, settings, a, .limited(max_metadata));
    const restored_config = try @import("desktop_config.zig").load(io, a, ini);

    // Preserve all original files before publishing. A failed write can then be rolled back,
    // including when the user's settings directory is on a different volume.
    const existed = try a.alloc(bool, files.items.len);
    try stage.createDir(io, "originals", .default_dir);
    const originals = try stage.openDir(io, "originals", .{});
    defer originals.close(io);
    for (files.items, existed) |name, *existing| {
        const config = eql(u8, name, settings);
        const parent = if (config) config_dir else try parentDir(root, io, name);
        defer if (!config) parent.close(io);
        const leaf = std.fs.path.basename(if (config) profile.config else name);
        const stat = parent.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                existing.* = false;
                continue;
            },
            else => return err,
        };
        if (stat.kind != .file) return error.InvalidRestoreDestination;
        existing.* = true;
        try parent.copyFile(leaf, originals, name, io, .{ .make_path = true });
    }
    var done: usize = 0;
    errdefer while (done > 0) {
        done -= 1;
        const name = files.items[done];
        const dest = if (eql(u8, name, settings)) profile.config else name;
        const dir = if (eql(u8, name, settings)) Dir.cwd() else root;
        if (existed[done]) originals.copyFile(name, dir, dest, io, .{}) catch {
            keep_recovery = true;
        } else dir.deleteFile(io, dest) catch {
            keep_recovery = true;
        };
        if (keep_recovery) std.log.err("Restore recovery files in {s}/{s}/originals", .{ profile.root, temp });
    };
    for (files.items) |name| {
        const config = eql(u8, name, settings);
        const parent = if (config) config_dir else try parentDir(root, io, name);
        defer if (!config) parent.close(io);
        try stage.copyFile(name, parent, std.fs.path.basename(if (config) profile.config else name), io, .{});
        done += 1;
    }
    try index.merge(a, io, profile.root);
    return .{ .preferences = preferences, .config = restored_config };
}

test "portable backup relocates a profile and its indexed captures and merges into an existing installation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const from: Profile = .{ .root = try std.fs.path.join(a, &.{ base, "from" }), .config = try std.fs.path.join(a, &.{ base, "xdg", "zaza.ini" }) };
    const to: Profile = .{ .root = try std.fs.path.join(a, &.{ base, "to" }), .config = try std.fs.path.join(a, &.{ base, "other", "zaza.ini" }) };
    const path = try std.fs.path.join(a, &.{ base, "backup.zip" });
    const hex = "a" ** 64;
    const sha = "b" ** 40;
    const state = "States/" ++ hex ++ "/123.aabbccddeeff0011.VGVzdA/game.state";
    const replay = "Recordings/123456/" ++ hex ++ "/Quick.state";
    const save = "Saves/" ++ hex ++ ".sav";
    const inputs = [_][]const u8{ save, save ++ ".rtc", state, replay, "Recordings/123456/recording.zaza-session", "Cheats/" ++ hex ++ ".json" };
    for (inputs) |rel| {
        const file = try std.fs.path.join(a, &.{ "from", rel });
        try tmp.dir.createDirPath(io, std.fs.path.dirname(file).?);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = rel });
    }
    try tmp.dir.createDirPath(io, "xdg");
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/zaza.ini", .data = "[defaults]\nvolume=11\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "from/Saves/private.gba", .data = "rom" });
    try tmp.dir.writeFile(io, .{ .sub_path = "from/" ++ save ++ ".lock", .data = "locked" });
    try tmp.dir.writeFile(io, .{ .sub_path = "My Video.mov", .data = "user video" });
    try tmp.dir.writeFile(io, .{ .sub_path = "custom.sav", .data = "another save" });
    const image = [_]u8{0xaa} ** 32;
    const loc: @import("../library/game_files.zig").Location = .{ .root = from.root, .image = image };
    try loc.putCapture(io, .movie, try std.fs.path.join(a, &.{ base, "My Video.mov" }));
    try loc.rememberGame(io, sha, image, try std.fs.path.join(a, &.{ base, "custom.sav" }), "Sample");
    const Inventory = @import("../library/game_files.zig").Inventory;
    try exportZip(std.testing.allocator, io, from, path, &.{.{ .game = sha, .kind = .favorite, .number = 1 }}, Inventory);
    try tmp.dir.createDirPath(io, "to/Saves");
    try tmp.dir.writeFile(io, .{ .sub_path = "to/" ++ save, .data = "old save" });
    try tmp.dir.writeFile(io, .{ .sub_path = "to/Saves/unrelated", .data = "preserved" });
    const result = try restoreZip(a, io, to, path, Inventory);
    try std.testing.expectEqual(@as(usize, 1), result.preferences.len);
    try std.testing.expectEqual(.favorite, result.preferences[0].kind);
    try std.testing.expectEqualStrings(sha, result.preferences[0].game);
    for (inputs) |rel| try std.testing.expectEqualStrings(rel, try tmp.dir.readFileAlloc(io, try std.fs.path.join(a, &.{ "to", rel }), a, .limited(1024)));
    try std.testing.expectEqualStrings("preserved", try tmp.dir.readFileAlloc(io, "to/Saves/unrelated", a, .limited(1024)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "to/Saves/private.gba", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "to/" ++ save ++ ".lock", .{}));
    try std.testing.expectEqualStrings("[defaults]\nvolume=11\n", try Dir.cwd().readFileAlloc(io, to.config, a, .limited(1024)));
    const index = try Inventory.read(a, io, to.root);
    try std.testing.expect(std.mem.startsWith(u8, index.media[0].path, to.root));
    try std.testing.expectEqualStrings("user video", try Dir.cwd().readFileAlloc(io, index.media[0].path, a, .limited(1024)));
    try std.testing.expectEqualStrings("another save", try Dir.cwd().readFileAlloc(io, index.games[0].save, a, .limited(1024)));
    _ = try restoreZip(a, io, to, path, Inventory);
    const repeated = try Inventory.read(a, io, to.root);
    try std.testing.expectEqual(@as(usize, 1), repeated.media.len);
    try std.testing.expectEqual(@as(usize, 1), repeated.games.len);
    // A failed index merge happens after publication of the files. Restore the
    // earlier settings and save, and remove a newly published replay.
    try tmp.dir.writeFile(io, .{ .sub_path = "to/Game Files.sqlite", .data = "damaged index" });
    try tmp.dir.writeFile(io, .{ .sub_path = "to/" ++ save, .data = "progress made later" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/zaza.ini", .data = "later settings" });
    try tmp.dir.deleteFile(io, "to/" ++ replay);
    try std.testing.expectError(error.GameFileIndexUnavailable, restoreZip(a, io, to, path, Inventory));
    try std.testing.expectEqualStrings("later settings", try tmp.dir.readFileAlloc(io, "other/zaza.ini", a, .limited(128)));
    try std.testing.expectEqualStrings("progress made later", try tmp.dir.readFileAlloc(io, "to/" ++ save, a, .limited(128)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "to/" ++ replay, .{}));
}

test "portable backup rejects damage, traversal and duplicate members before replacing settings" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const profile: Profile = .{ .root = root, .config = try std.fs.path.join(a, &.{ root, settings }) };
    try tmp.dir.writeFile(io, .{ .sub_path = settings, .data = "original" });
    const path = try std.fs.path.join(a, &.{ root, "test.zip" });
    for ([_][]const u8{ "../escape", "States/" ++ "a" ** 64 ++ "/../game.state", "zaza.ini", library }) |bad| {
        const file = try tmp.dir.createFile(io, "test.zip", .{});
        var archive: Archive = .{ .a = a, .file = file, .io = io };
        try archive.add(marker, .{ .bytes = version });
        try archive.add(settings, .{ .bytes = "overwritten" });
        try archive.add(inventory_name, .{ .bytes = "{}" });
        try archive.add(library, .{ .bytes = "[]" });
        if (!eql(u8, bad, library)) try archive.add(bad, .{ .bytes = "bad" });
        try archive.finish();
        if (eql(u8, bad, library)) {
            const last = archive.entries.items[archive.entries.items.len - 1];
            try file.writePositionalAll(io, "!", last.offset + @sizeOf(zip.LocalFileHeader) + last.name.len);
        }
        file.close(io);
        try std.testing.expectError(if (eql(u8, bad, library)) error.DamagedBackup else error.InvalidBackupEntry, restoreZip(a, io, profile, path, @import("../library/game_files.zig").Inventory));
        try std.testing.expectEqualStrings("original", try tmp.dir.readFileAlloc(io, settings, a, .limited(128)));
    }
}
