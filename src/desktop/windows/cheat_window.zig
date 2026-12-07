const std = @import("std");
const Cheats = @import("../../cheats/cheats.zig");
const escaped = @import("../../library/library_page.zig").escaped;

pub fn edit(gpa: std.mem.Allocator, title: []const u8, entries: []const Cheats.Entry, game: Cheats.GameId) !?Cheats {
    var json = try std.json.Stringify.valueAlloc(gpa, entries, .{});
    defer gpa.free(json);
    var message: []const u8 = "";
    var buffer: [240]u8 = undefined;
    const caption = try std.fmt.allocPrintSentinel(gpa, "Cheats — {s}", .{title}, 0);
    defer gpa.free(caption);
    while (true) {
        var html: std.Io.Writer.Allocating = .init(gpa);
        defer html.deinit();
        const w = &html.writer;
        try w.writeAll(@embedFile("cheats.html") ++ "<p id='error' role='alert'>");
        try escaped(w, message);
        try w.writeAll("</p><textarea hidden id='initial'>");
        try escaped(w, json);
        try w.writeAll("</textarea><script>" ++ @embedFile("cheats.js") ++ "</script>\x00");
        const next = try @import("web_dialog.zig").run(gpa, caption, .{ .width = 610, .height = 440 }, @ptrCast(html.written().ptr), "cheats:") orelse return null;
        defer gpa.free(next);
        var problem: Cheats.Problem = .{};
        if (Cheats.parse(gpa, next, &problem, game)) |set| return set else |err| {
            const detail: []const u8 = switch (err) {
                error.MissingCheatName => "Enter a name.",
                error.MissingCheatCode => "Enter at least one code.",
                error.UnalignedWord => "A word operation needs a four-byte aligned target.",
                error.ConflictingHooks => "Use one master hook for the game.",
                error.WrongGameId => "The master code belongs to a different ROM.",
                error.MissingContinuation => "This code needs more data lines.",
                error.CodeAfterTerminator => "Move the end-of-list marker to the last line.",
                error.UnmatchedActionReplayBlock => "Check the IF, ELSE, and ENDIF markers in this group.",
                error.ExpectedTwoHexWords => "Enter two eight-digit hex words per line.",
                error.HalfwordValueTooLarge => "A halfword value must fit in 0000–FFFF.",
                error.RomPatchOutsideGame => "The ROM patch points past the end of this cartridge.",
                error.ConditionalRomPatch => "Place the ROM patch outside conditional commands.",
                error.InvalidDeviceButtonOperand => "The second word of the button write’s data line must be zero.",
                error.InvalidRomPatch => "Check the patch address, halfword value, and device format.",
                error.InvalidAddressList => "The GameShark address list needs at least one target.",
                error.InvalidConditionalTarget => "A condition cannot control a master hook.",
                error.UnsupportedGameSharkCode, error.UnsupportedGameSharkHook, error.UnsupportedActionReplayCode, error.UnsupportedActionReplayBlock => "Unsupported command. Check the device version and raw or encrypted format.",
                error.EmptyBlock => "A block write needs at least one halfword.",
                error.InvalidButtonCode => "Unknown button test or button mask.",
                error.MissingConditionalTarget => "Add the command this condition controls.",
                error.InvalidAddress => "The address is outside the GBA address space.",
                error.ExpectedEightAndFourHexDigits => "Enter eight hex digits, a space, then four hex digits.",
                error.UnalignedHalfword => "A halfword write needs an even address.",
                error.ByteValueTooLarge => "A byte value must fit in 00–FF.",
                error.CheatListTooLarge => "The cheat list exceeds 512 KiB.",
                else => return err,
            };
            message = try std.fmt.bufPrint(&buffer, "Cheat {d}, line {d}: {s}", .{ problem.entry, problem.line, detail });
            const draft = try gpa.dupe(u8, next);
            gpa.free(json);
            json = draft;
        }
    }
}
