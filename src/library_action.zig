//! Wire format shared by shelf hosts: {"action":"launch_game","row":3}.
const std = @import("std");

pub const Action = union(enum) {
    launch_game: usize,
    choose_patch_base: usize,
    select_base: usize,
    back,
    rescan,
    choose_folder,

    pub fn decode(json: []const u8) ?Action {
        if (json.len > 128) return null;
        var storage: [512]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const Message = struct { action: std.meta.Tag(Action), row: ?usize = null };
        const msg = std.json.parseFromSliceLeaky(Message, fixed.allocator(), json, .{}) catch return null;
        return switch (msg.action) {
            inline .launch_game, .choose_patch_base, .select_base => |tag| @unionInit(Action, @tagName(tag), msg.row orelse return null),
            inline .back, .rescan, .choose_folder => |tag| if (msg.row == null) @unionInit(Action, @tagName(tag), {}) else null,
        };
    }
};

test "library bridge decodes named actions with only their expected arguments" {
    try std.testing.expectEqual(Action{ .launch_game = 3 }, Action.decode("{\"action\":\"launch_game\",\"row\":3}").?);
    try std.testing.expectEqual(Action.rescan, Action.decode("{\"action\":\"rescan\"}").?);
    for ([_][]const u8{ "{}", "{\"action\":\"launch_game\"}", "{\"action\":\"unknown\"}", "{\"action\":\"select_base\",\"row\":-1}", "{\"action\":\"back\",\"row\":2}" }) |bad|
        try std.testing.expectEqual(null, Action.decode(bad));
}
