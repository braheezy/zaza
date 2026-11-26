//! A replay bundle owns a starting state and a streamed input transcript.
const std = @import("std");
const zaza = @import("libzaza");
const Store = @import("state_file.zig");
const session = @import("session.zig");
const Recording = @This();

file: std.Io.File,
frames: u64 = 0,

pub fn start(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    machine: *zaza.Emulator,
) !Recording {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, directory, .{});
    defer dir.close(io);
    const file = try dir.createFile(io, "recording.zaza-session", .{ .exclusive = true });
    errdefer file.close(io);
    var store = try Store.init(allocator, io, directory, machine, machine.saveMemory().kind);
    defer allocator.free(store.directory);
    try store.save(allocator, io, 0, machine);
    var header_buffer: [128]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buffer, "zaza-session 2\nsave-type {s}\n", .{@tagName(machine.saveMemory().kind)});
    try file.writeStreamingAll(io, header);
    return .{ .file = file };
}

pub fn frame(self: *Recording, io: std.Io, buttons: zaza.input.Buttons) !void {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("step 1");
    if (buttons == 0) try writer.writeAll(" none");
    inline for (std.meta.tags(zaza.input.Button)) |button| {
        if (buttons & button.mask() != 0) try writer.print(" {s}", .{@tagName(button)});
    }
    try writer.writeByte('\n');
    try self.file.writeStreamingAll(io, writer.buffered());
    self.frames += 1;
}

pub fn finish(self: *Recording, io: std.Io, machine: *zaza.Emulator) !void {
    var pixels: zaza.video.Frame = undefined;
    var buffer: [128]u8 = undefined;
    const footer = try session.transcriptFooter(&buffer, self.frames, session.frameDigest(machine, &pixels));
    try self.file.writeStreamingAll(io, footer);
    try self.file.writeStreamingAll(io, "\n");
    try self.file.sync(io);
}

pub fn close(self: *Recording, io: std.Io) void {
    self.file.close(io);
}

test "recording mid-game bundle replays through the session entry point" {
    // Exercise the desktop recorder against CLI replay, including starting save memory.
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const directory = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    const transcript = try std.fs.path.join(allocator, &.{ directory, "recording.zaza-session" });
    const rom_path = try std.fs.path.join(allocator, &.{ directory, "game.gba" });
    const rom = @embedFile("direct_sound_rom");
    const rom_file = try temporary.dir.createFile(io, "game.gba", .{ .exclusive = true });
    defer rom_file.close(io);
    try rom_file.writeStreamingAll(io, rom);
    const machine = try allocator.create(zaza.Emulator);
    try machine.init(rom, .{});
    machine.saveMemory().kind = .sram;
    machine.saveMemory().storage[0] = 42;
    try machine.runFrame(0);
    var recording = try start(allocator, io, directory, machine);
    defer recording.close(io);
    for ([_]zaza.input.Buttons{ 0, zaza.input.Button.a.mask(), 0 }) |buttons| {
        try machine.runFrame(buttons);
        try recording.frame(io, buttons);
    }
    try recording.finish(io, machine);
    const init: std.process.Init = .{
        .minimal = undefined,
        .arena = &arena,
        .gpa = std.testing.allocator,
        .io = io,
        .environ_map = undefined,
        .preopens = undefined,
    };
    try std.testing.expectEqual(3, try session.verifyTranscript(init, .{}, rom_path, .{ .transcript = transcript, .image = null }));
    try std.testing.expectError(error.PathAlreadyExists, start(allocator, io, directory, machine));
    // A missing footer must never pass verification as a complete bug reproduction.
    const incomplete = try temporary.dir.createFile(io, "recording.zaza-session", .{});
    defer incomplete.close(io);
    try incomplete.writeStreamingAll(io, "zaza-session 2\nsave-type sram\nstep 1 none\n");
    try std.testing.expectError(error.IncompleteTranscript, session.verifyTranscript(init, .{}, rom_path, .{ .transcript = transcript, .image = null }));
}
