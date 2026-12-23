const std = @import("std");
const SaveMemory = @import("libzaza").SaveMemory;

pub const Options = struct {
    path: ?[]const u8 = null,
    kind: ?SaveMemory.Kind = null,

    pub fn take(self: *Options, args: *[]const [:0]const u8) !bool {
        if (args.len == 0) return false;
        const option = args.*[0];
        if (std.mem.eql(u8, option, "--save")) {
            if (args.len < 2 or self.path != null) return error.InvalidSaveOption;
            self.path = args.*[1];
        } else if (std.mem.eql(u8, option, "--save-type")) {
            if (args.len < 2 or self.kind != null) return error.InvalidSaveOption;
            self.kind = std.meta.stringToEnum(SaveMemory.Kind, args.*[1]) orelse
                return error.InvalidSaveType;
        } else return false;
        args.* = args.*[2..];
        return true;
    }

    pub fn open(
        self: Options,
        io: std.Io,
        allocator: std.mem.Allocator,
        save: *SaveMemory,
    ) !?Session {
        const path = try self.prepare(save) orelse return null;

        return try Session.open(allocator, io, .cwd(), path, save);
    }

    /// Load the starting contents without opening a session that can write them back.
    pub fn loadInitial(
        self: Options,
        io: std.Io,
        allocator: std.mem.Allocator,
        save: *SaveMemory,
    ) !void {
        const path = try self.prepare(save) orelse return;
        const exists = try Session.loadIfPresent(allocator, io, .cwd(), path, save);
        if (!exists) return error.FileNotFound;
    }

    fn prepare(self: Options, save: *SaveMemory) !?[]const u8 {
        if (self.kind) |kind| save.kind = kind;
        const path = self.path orelse return null;
        if (save.kind == .none) return error.NoSaveMemory;
        if (path.len == 0) return error.InvalidSaveOption;
        return path;
    }
};

pub const Session = @import("libzaza").BatteryFile;
