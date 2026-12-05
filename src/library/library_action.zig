//! Wire format shared by shelf hosts: {"action":"launch_game","row":3}.
const std = @import("std");

pub const Action = union(enum) {
    choose_cover: struct { row: usize, id: u32 },
    assign_rhdn: struct { row: usize, id: u32 },
    extract_patch: usize,
    launch_game: usize,
    game_details: usize,
    add_favorite: usize,
    remove_favorite: usize,
    choose_patch_base: usize,
    select_base: usize,
    back,
    close,
    rescan,
    settings,
    choose_folder,
    choose_folder_controller,

    pub fn decode(json: []const u8) ?Action {
        if (json.len > 128) return null;
        var storage: [512]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const Message = struct { action: std.meta.Tag(Action), row: ?usize = null, id: ?u32 = null };
        const msg = std.json.parseFromSliceLeaky(Message, fixed.allocator(), json, .{}) catch return null;
        if (msg.id != null and msg.action != .assign_rhdn and msg.action != .choose_cover) return null;
        return switch (msg.action) {
            inline .choose_cover, .assign_rhdn => |tag| @unionInit(Action, @tagName(tag), .{ .row = msg.row orelse return null, .id = msg.id orelse return null }),
            inline .extract_patch, .game_details, .launch_game, .choose_patch_base, .select_base, .add_favorite, .remove_favorite => |tag| @unionInit(Action, @tagName(tag), msg.row orelse return null),
            inline .back, .close, .rescan, .settings, .choose_folder, .choose_folder_controller => |tag| if (msg.row == null) @unionInit(Action, @tagName(tag), {}) else null,
        };
    }
};

test "library bridge decodes named actions with only their expected arguments" {
    try std.testing.expectEqual(Action{ .launch_game = 3 }, Action.decode("{\"action\":\"launch_game\",\"row\":3}").?);
    try std.testing.expectEqual(Action.settings, Action.decode("{\"action\":\"settings\"}").?);
    try std.testing.expectEqual(Action.rescan, Action.decode("{\"action\":\"rescan\"}").?);
    for ([_][]const u8{ "{}", "{\"action\":\"launch_game\"}", "{\"action\":\"unknown\"}", "{\"action\":\"select_base\",\"row\":-1}", "{\"action\":\"back\",\"row\":2}", "{\"action\":\"settings\",\"row\":2}" }) |bad|
        try std.testing.expectEqual(null, Action.decode(bad));
}
