//! Desktop cartridge overrides are keyed by the final playable image.
const std = @import("std");
const Prefs = @import("preferences.zig");
pub const Kind = @import("libzaza").SaveMemory.Kind;
const key = "save_type";

pub const Peripheral = @import("libzaza").Peripheral;

pub fn peripheralKey(device: Peripheral) []const u8 {
    return switch (device) {
        .solar => "cartridge_solar",
        .tilt => "cartridge_tilt",
        .gyro => "cartridge_gyro",
        .rumble => "cartridge_rumble",
    };
}

pub fn peripheralOverrides(prefs: *const Prefs, hash: [32]u8) @import("libzaza").PeripheralOverrides {
    var overrides: @import("libzaza").PeripheralOverrides = .initFill(null);
    for (std.meta.tags(Peripheral)) |device| {
        if (prefs.number(hash, peripheralKey(device))) |value| {
            if (value <= 1) overrides.set(device, value == 1);
        }
    }
    return overrides;
}

pub fn savePeripherals(prefs: *Prefs, hash: [32]u8, defaults: std.EnumArray(Peripheral, bool), selected: std.EnumArray(Peripheral, bool)) !void {
    var changes: [std.meta.tags(Peripheral).len]Prefs.Change = undefined;
    for (std.meta.tags(Peripheral), &changes) |device, *change| {
        const enabled = selected.get(device);
        change.* = .{ .rom = hash, .key = peripheralKey(device), .value = if (enabled == defaults.get(device)) null else if (enabled) "1" else "0" };
    }
    try prefs.save(&changes);
}

pub fn stored(prefs: *const Prefs, hash: [32]u8) ?Kind {
    return std.meta.stringToEnum(Kind, prefs.get(hash, key) orelse return null);
}

pub fn resolve(prefs: ?*const Prefs, hash: [32]u8, explicit: ?Kind, detected: Kind) Kind {
    if (explicit) |kind| return kind;
    if (prefs) |p| return stored(p, hash) orelse detected;
    return detected;
}

pub fn label(kind: Kind) []const u8 {
    return switch (kind) {
        .none => "No save hardware",
        .sram => "SRAM (32 KiB)",
        .flash64 => "Flash (64 KiB)",
        .flash128 => "Flash (128 KiB)",
        .eeprom => "EEPROM (detect capacity)",
        .eeprom512 => "EEPROM (512 bytes)",
        .eeprom8k => "EEPROM (8 KiB)",
    };
}

pub fn store(prefs: *Prefs, root: []const u8, hash: [32]u8, choice: ?Kind) !void {
    return storeWithLayout(prefs, root, hash, choice, .standard);
}

pub fn storeWithLayout(prefs: *Prefs, root: []const u8, hash: [32]u8, choice: ?Kind, layout: @import("profile_layout.zig").Layout) !void {
    if (choice) |kind| {
        if (kind != .none) {
            const path = try std.fmt.allocPrint(prefs.allocator, "{s}/{s}/{x}.sav", .{ root, layout.folder(.Saves), &hash });
            defer prefs.allocator.free(path);
            const stat = std.Io.Dir.cwd().statFile(prefs.io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (stat) |file| _ = try kind.forSaveSize(file.size);
        }
    }
    try prefs.save(&.{.{ .rom = hash, .key = key, .value = if (choice) |kind| @tagName(kind) else null }});
}

test "save hardware overrides persist per playable ROM and protect existing battery saves" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const ini = try std.fs.path.join(a, &.{ root, "zaza.ini" });
    defer a.free(ini);
    var prefs: Prefs = .{ .io = io, .allocator = a, .path = ini };
    defer a.free(prefs.text);
    const hash = [_]u8{1} ** 32;
    const other = [_]u8{2} ** 32;
    try std.testing.expectEqual(Kind.none, resolve(&prefs, hash, null, .none));
    try store(&prefs, root, hash, .flash64);
    try prefs.reload();
    try std.testing.expectEqual(Kind.flash64, resolve(&prefs, hash, null, .sram));
    try std.testing.expectEqual(Kind.sram, resolve(&prefs, other, null, .sram));
    try std.testing.expectEqual(Kind.eeprom8k, resolve(&prefs, hash, .eeprom8k, .none));

    try tmp.dir.createDir(io, "Saves", .default_dir);
    const path = try std.fmt.allocPrint(a, "{s}/Saves/{x}.sav", .{ root, &hash });
    defer a.free(path);
    const existing = [_]u8{0x5a} ** 512;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &existing });
    try std.testing.expectError(error.InvalidSaveSize, store(&prefs, root, hash, .flash128));
    try std.testing.expectEqual(Kind.flash64, stored(&prefs, hash).?);
    if (@import("builtin").os.tag == .linux) {
        try tmp.dir.createDir(io, "saves", .default_dir);
        const xdg_path = try std.fmt.allocPrint(a, "{s}/saves/{x}.sav", .{ root, &other });
        defer a.free(xdg_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = xdg_path, .data = &existing });
        try std.testing.expectError(error.InvalidSaveSize, storeWithLayout(&prefs, root, other, .flash128, .xdg));
        try std.testing.expectEqual(null, stored(&prefs, other));
    }
    try store(&prefs, root, hash, .eeprom);
    var memory: @import("libzaza").SaveMemory = .{ .kind = resolve(&prefs, hash, null, .none) };
    const options: @import("../state/save_file.zig").Options = .{ .path = path };
    const session = (try options.open(io, a, &memory)).?;
    defer session.close(io);
    try std.testing.expectEqual(Kind.eeprom512, memory.kind);
    try std.testing.expectEqualSlices(u8, &existing, memory.bytes());
    try store(&prefs, root, hash, .none);
    try std.testing.expectEqual(Kind.none, resolve(&prefs, hash, null, .eeprom));
    try store(&prefs, root, hash, null);
    try std.testing.expectEqual(null, stored(&prefs, hash));
    try std.testing.expectEqual(Kind.eeprom, resolve(&prefs, hash, null, .eeprom));
}

test "cartridge peripheral switches persist per image and return to detected defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var prefs: Prefs = .{ .allocator = a, .io = io, .path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "zaza.ini" }) };
    var rom = [_]u8{0} ** 256;
    @memcpy(rom[0xac..0xb0], "KYGJ");
    var defaults: std.EnumArray(Peripheral, bool) = comptime .initFill(false);
    for (std.meta.tags(Peripheral)) |p| defaults.set(p, p.detected(&rom));
    var selected = defaults;
    selected.set(.rumble, true);
    selected.set(.solar, true);
    selected.set(.tilt, false);
    const hash = [_]u8{1} ** 32;
    try savePeripherals(&prefs, hash, defaults, selected);
    try prefs.reload();
    const machine = try a.create(@import("libzaza").Emulator);
    try machine.init(&rom, .{ .peripherals = peripheralOverrides(&prefs, hash) });
    const bus = &machine.machine.bus;
    try std.testing.expect(bus.solar != null and bus.rumble != null and bus.tilt == null);
    try std.testing.expect(peripheralOverrides(&prefs, [_]u8{2} ** 32).get(.solar) == null);
    try savePeripherals(&prefs, hash, defaults, defaults);
    try prefs.reload();
    for (std.meta.tags(Peripheral)) |p| try std.testing.expect(peripheralOverrides(&prefs, hash).get(p) == null);
    try machine.init(&rom, .{ .peripherals = peripheralOverrides(&prefs, hash) });
    try std.testing.expect(bus.tilt != null and bus.rumble == null and bus.solar == null);
}
