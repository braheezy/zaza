//! Linear, controller-only movies exported from headless session history.
const std = @import("std");
const gba = @import("libzaza");
const Digest = [32]u8;
pub const version = "zaza-movie 1";
const interval = 60;

// Immutable prefixes let checkpoints outlive drops and timeline changes.
pub const Node = struct {
    previous: ?*const Node,
    frames: u32,
    buttons: gba.input.Buttons,
};

fn digest(gpa: std.mem.Allocator, codec: gba.StateCodec) !Digest {
    const bytes = try codec.saveAlloc(gpa);
    defer gpa.free(bytes);
    var result: Digest = undefined;
    std.crypto.hash.Blake3.hash(bytes, &result, .{});
    return result;
}

fn boundary(frame: u64, total: u64) bool {
    return frame % interval == 0 or frame == total;
}

pub fn write(init: std.process.Init, path: []const u8, header: []const u8, codec: gba.StateCodec, initial: *const gba.Emulator.Checkpoint, tail: ?*const Node, total: u64) !void {
    var route: std.ArrayList(*const Node) = .empty;
    defer route.deinit(init.gpa);
    var cursor = tail;
    while (cursor) |node| : (cursor = node.previous) {
        if (node.frames == 0) return error.UnsupportedMovieInput;
        try route.append(init.gpa, node);
    }
    const machine = codec.emulator;
    const final = try digest(init.gpa, codec);
    machine.restore(initial);
    var file = try std.Io.Dir.cwd().createFileAtomic(init.io, path, .{ .replace = false });
    defer file.deinit(init.io);
    var buffer: [4096]u8 = undefined;
    var output = file.file.writer(init.io, &buffer);
    const writer = &output.interface;
    var state = try digest(init.gpa, codec);
    try writer.print("{s}\n{s}\nframes {d}\ncheck 0 {x}\n", .{ version, header, total, &state });
    var frame: u64 = 0;
    while (route.pop()) |node| {
        for (0..node.frames) |_| {
            try writer.print("{x:0>3}\n", .{node.buttons});
            try machine.runFrame(node.buttons);
            frame += 1;
            if (boundary(frame, total)) {
                state = try digest(init.gpa, codec);
                try writer.print("check {d} {x}\n", .{ frame, &state });
            }
        }
    }
    if (frame != total or !std.mem.eql(u8, &state, &final)) return error.MovieExportMismatch;
    try writer.flush();
    try file.link(init.io);
}

fn line(reader: *std.Io.Reader) ![]const u8 {
    return try reader.takeDelimiter('\n') orelse error.IncompleteMovie;
}

pub fn verify(gpa: std.mem.Allocator, reader: *std.Io.Reader, machine: *gba.Emulator) !u64 {
    const length = try line(reader);
    if (!std.mem.startsWith(u8, length, "frames ")) return error.InvalidMovieLength;
    const total = try std.fmt.parseInt(u64, length[7..], 10);
    const codec = gba.StateCodec.init(machine);
    var frame: u64 = 0;
    while (true) : (frame += 1) {
        if (boundary(frame, total)) {
            var buffer: [128]u8 = undefined;
            const actual = try digest(gpa, codec);
            const check = try std.fmt.bufPrint(&buffer, "check {d} {x}", .{ frame, &actual });
            const expected = try line(reader);
            if (!std.mem.eql(u8, check, expected)) {
                std.debug.print("Movie mismatch at frame {d}: expected '{s}', got '{s}'\n", .{ frame, expected, check });
                return error.MovieStateMismatch;
            }
        }
        if (frame == total) break;
        const mask = try line(reader);
        if (mask.len != 3) return error.InvalidMovieInput;
        for (mask) |c| if (!std.ascii.isHex(c)) return error.InvalidMovieInput;
        try machine.runFrame(try std.fmt.parseInt(gba.input.Buttons, mask, 16));
    }
    if (try reader.takeDelimiter('\n') != null) return error.TrailingMovieData;
    return frame;
}
