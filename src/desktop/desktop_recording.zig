//! A replay bundle owns a starting state and a streamed input transcript.
const std = @import("std");
const zaza = @import("libzaza");
const Store = @import("../state/state_file.zig");
const session = @import("../cli/session.zig");
const Recording = @This();

file: std.Io.File,
state_identity: [32]u8,
frames: u64 = 0,
cheats_changed: bool = true,
had_cheats: bool = false,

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
    return .{ .file = file, .state_identity = store.identity };
}

pub fn frame(self: *Recording, io: std.Io, buttons: zaza.input.Buttons, active: []const @import("../cheats/cheats.zig").Operation) !void {
    if (self.cheats_changed) {
        if (active.len != 0 or self.had_cheats) {
            try self.file.writeStreamingAll(io, "freeze-clear\n");
            var line: [256]u8 = undefined;
            for (active) |op| {
                const text = try std.fmt.bufPrint(&line, "cheat-op {f}\n", .{std.json.fmt(op, .{})});
                try self.file.writeStreamingAll(io, text);
            }
        }
        self.had_cheats = active.len != 0;
        self.cheats_changed = false;
    }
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

test "cheat changes in a mid-game recording replay through the session entry point" {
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
    // Mode 3 cartridge: copy the first EWRAM halfword into the top-left pixel.
    const words = [_]u32{
        0xe3a00301, 0xe3a01b01, 0xe2811003, 0xe1c010b0, // DISPCNT = 0x403
        0xe3a02402, 0xe3a03406, 0xe1d210b0, 0xe1c310b0,
        0xeafffffc,
    };
    var image: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, image[i * 4 ..][0..4], word, .little);
    const rom = &image;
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
    const Op = @import("../cheats/cheats.zig").Operation;
    const red = [_]Op{try Op.init(.halfword, 0x02000000, 0x001f)};
    const blue = [_]Op{ .{ .kind = .hook, .address = 0x08000018, .value = 0 }, .{ .kind = .keys_exact, .address = 0, .value = 1 }, try Op.init(.halfword, 0x02000000, 0x7c00) };
    for ([_][]const Op{ &red, &.{}, &blue }) |active| {
        const buttons: zaza.input.Buttons = 1;
        recording.cheats_changed = true;
        try Op.runFrame(active, machine, buttons);
        try recording.frame(io, buttons, active);
    }
    var pixels: zaza.video.Frame = undefined;
    try machine.snapshotFrame(&pixels);
    try std.testing.expect(pixels[0][0].blue > pixels[0][0].red);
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
