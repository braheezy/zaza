//! Predict one display frame from the machine's last committed VBlank.
const std = @import("std");
const gba = @import("libzaza");
const Operation = @import("../cheats/cheats.zig").Operation;
const logging = @import("../cli/logging.zig");

pub fn preview(scratch: *gba.Emulator, committed: *const gba.Emulator, cheats: []const Operation, image: ?[]const u8, buttons: gba.input.Buttons, cheat_button: bool, pixels: *gba.video.Frame) !void {
    // Emulator checkpoints own all mutable state. Only cartridge and BIOS bytes
    // are shared. Detach the host PCM writer before running the copy.
    scratch.* = committed.*;
    defer scratch.machine.affine_output = null;
    scratch.setAudioCapture(null);
    logging.speculative_frame = true;
    defer logging.speculative_frame = false;
    try Operation.runFrame(cheats, image, scratch, buttons, cheat_button);
    try scratch.snapshotFrame(pixels);
}

test "run-ahead shows the next frame without advancing the committed machine or audio" {
    // Mode 3 ROM continually copies the first EWRAM halfword to pixel (0,0).
    const words = [_]u32{
        0xe3a00301, 0xe3a01b01, 0xe2811003, 0xe1c010b0,
        0xe3a02402, 0xe3a03406, 0xe1d210b0, 0xe1c310b0,
        0xeafffffc,
    };
    var rom: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, i| std.mem.writeInt(u32, rom[4 * i ..][0..4], word, .little);
    const a = std.testing.allocator;
    const machine = try a.create(gba.Emulator);
    defer a.destroy(machine);
    const scratch = try a.create(gba.Emulator);
    defer a.destroy(scratch);
    try machine.init(&rom, .{});
    // Finish the cartridge's display setup before comparing complete scanouts.
    try machine.runFrame(0);
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var sink: gba.AudioCapture = .{ .writer = &writer };
    machine.setAudioCapture(&sink);
    const ops = [_]Operation{
        .{ .kind = .keys_held, .value = 1, .address = 0 },
        .{ .kind = .add, .address = 0x02000000, .value = 1 },
    };
    try Operation.runFrame(&ops, null, machine, 1, false);
    const cycles = machine.machine.elapsed_cycles;
    const bytes = sink.bytes;
    var predicted: gba.video.Frame = undefined;
    try preview(scratch, machine, &ops, null, 1, false, &predicted);
    try std.testing.expectEqual(gba.video.decodeColor(2), predicted[0][0]);
    try std.testing.expectEqual(1, machine.machine.bus.ewram[0]);
    try std.testing.expectEqual(cycles, machine.machine.elapsed_cycles);
    try std.testing.expectEqual(bytes, sink.bytes);
    try std.testing.expect(machine.machine.bus.audio.capture == &sink);
    var actual: gba.video.Frame = undefined;
    try machine.snapshotFrame(&actual);
    try std.testing.expectEqual(gba.video.decodeColor(1), actual[0][0]);
    try Operation.runFrame(&ops, null, machine, 1, false);
    try machine.snapshotFrame(&actual);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&predicted), std.mem.asBytes(&actual));
}
