const std = @import("std");
const zaza = @import("libzaza");
const Machine = @import("libzaza").Emulator;
const save_file = @import("../state/save_file.zig");

pub const Options = struct {
    bios_path: ?[]const u8 = null,
    rtc_start: ?i64 = null,
    rtc_enabled: ?bool = null,
    boot: bool = false,
    save: save_file.Options = .{},

    pub fn take(self: *Options, args: *[]const [:0]const u8) !bool {
        if (try self.save.take(args)) return true;
        if (args.len == 0) return false;
        if (std.mem.eql(u8, args.*[0], "--rtc-start")) {
            if (args.len < 2 or self.rtc_start != null) return error.InvalidArguments;
            self.rtc_start = try std.fmt.parseInt(i64, args.*[1], 10);
            args.* = args.*[2..];
        } else if (std.mem.eql(u8, args.*[0], "--rtc")) {
            if (args.len < 2 or self.rtc_enabled != null) return error.InvalidArguments;
            self.rtc_enabled = if (std.mem.eql(u8, args.*[1], "on")) true else if (std.mem.eql(u8, args.*[1], "off")) false else return error.InvalidArguments;
            args.* = args.*[2..];
        } else if (std.mem.eql(u8, args.*[0], "--bios")) {
            if (args.len < 2 or self.bios_path != null) return error.InvalidArguments;
            self.bios_path = args.*[1];
            args.* = args.*[2..];
        } else if (std.mem.eql(u8, args.*[0], "--boot")) {
            self.boot = true;
            args.* = args.*[1..];
        } else return false;
        return true;
    }

    pub fn start(self: Options, machine: *Machine, io: std.Io, allocator: std.mem.Allocator, rom: []const u8) !?save_file.Session {
        try machine.init(rom, try self.emulatorOptions(io, allocator));
        return self.save.open(io, allocator, machine.saveMemory());
    }

    pub fn emulatorOptions(self: Options, io: std.Io, arena: std.mem.Allocator) !zaza.Options {
        return .{
            .rtc_start = self.rtc_start orelse zaza.Rtc.epoch,
            .rtc_enabled = self.rtc_enabled,
            .bios = if (self.bios_path) |path| try loadBios(io, arena, path) else zaza.bundled_bios,
            .boot = if (self.boot) .bios else .cartridge,
        };
    }
};
pub fn loadBios(io: std.Io, arena: std.mem.Allocator, path: []const u8) !*const [@sizeOf(zaza.Bios)]u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(@sizeOf(zaza.Bios) + 1),
    ) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidBiosSize,
        else => return err,
    };
    errdefer arena.free(bytes);
    if (bytes.len != @sizeOf(zaza.Bios)) return error.InvalidBiosSize;
    return bytes[0..@sizeOf(zaza.Bios)];
}

pub fn loadRom(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const rom = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(zaza.max_rom_size + 1),
    ) catch |err| switch (err) {
        error.StreamTooLong => return error.RomTooLarge,
        else => return err,
    };
    try zaza.validateRom(rom);
    return rom;
}
