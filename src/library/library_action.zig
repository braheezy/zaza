//! Wire format shared by shelf hosts: {"action":"launch_game","row":3}.
const std = @import("std");

pub const PatchOrder = struct {
    pub const capacity = 64;
    rows: [capacity]usize = undefined,
    len: usize = 0,
};

pub const Action = union(enum) {
    choose_cover: struct { row: usize, id: u32 },
    assign_rhdn: struct { row: usize, id: u32 },
    launch_order: PatchOrder,
    extract_patch: usize,
    launch_game: usize,
    continue_game: usize,
    game_details: usize,
    add_favorite: usize,
    remove_favorite: usize,
    choose_patch_base: usize,
    select_base: usize,
    back,
    close,
    rescan,
    open_rom,
    open_replay,
    sessions,
    players,
    settings,
    choose_folder,
    choose_folder_controller,

    pub fn decode(json: []const u8) ?Action {
        if (json.len > 2048) return null;
        var storage: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        const Message = struct { action: std.meta.Tag(Action), row: ?usize = null, id: ?u32 = null, rows: ?[]usize = null };
        const msg = std.json.parseFromSliceLeaky(Message, fixed.allocator(), json, .{}) catch return null;
        if (msg.action == .launch_order) {
            const rows = msg.rows orelse return null;
            if (msg.row != null or msg.id != null or rows.len < 2 or rows.len > PatchOrder.capacity) return null;
            var order = PatchOrder{ .len = rows.len };
            for (rows, 0..) |row, i| {
                if (std.mem.indexOfScalar(usize, rows[0..i], row) != null) return null;
                order.rows[i] = row;
            }
            return .{ .launch_order = order };
        }
        if (msg.rows != null) return null;
        if (msg.id != null and msg.action != .assign_rhdn and msg.action != .choose_cover) return null;
        return switch (msg.action) {
            .launch_order => unreachable,
            inline .choose_cover, .assign_rhdn => |tag| @unionInit(Action, @tagName(tag), .{ .row = msg.row orelse return null, .id = msg.id orelse return null }),
            inline .extract_patch, .game_details, .launch_game, .continue_game, .choose_patch_base, .select_base, .add_favorite, .remove_favorite => |tag| @unionInit(Action, @tagName(tag), msg.row orelse return null),
            inline .back, .close, .rescan, .open_rom, .open_replay, .sessions, .players, .settings, .choose_folder, .choose_folder_controller => |tag| if (msg.row == null) @unionInit(Action, @tagName(tag), {}) else null,
        };
    }
};

test "library bridge decodes named actions with only their expected arguments" {
    try std.testing.expectEqual(Action{ .continue_game = 4 }, Action.decode("{\"action\":\"continue_game\",\"row\":4}").?);
    try std.testing.expectEqual(Action{ .launch_game = 3 }, Action.decode("{\"action\":\"launch_game\",\"row\":3}").?);
    try std.testing.expectEqual(Action.open_replay, Action.decode("{\"action\":\"open_replay\"}").?);
    try std.testing.expectEqual(Action.open_rom, Action.decode("{\"action\":\"open_rom\"}").?);
    try std.testing.expectEqual(Action.players, Action.decode("{\"action\":\"players\"}").?);
    try std.testing.expectEqual(Action.sessions, Action.decode("{\"action\":\"sessions\"}").?);
    try std.testing.expectEqual(Action.settings, Action.decode("{\"action\":\"settings\"}").?);
    try std.testing.expectEqual(Action.rescan, Action.decode("{\"action\":\"rescan\"}").?);
    for ([_][]const u8{ "{}", "{\"action\":\"launch_game\"}", "{\"action\":\"unknown\"}", "{\"action\":\"select_base\",\"row\":-1}", "{\"action\":\"back\",\"row\":2}", "{\"action\":\"settings\",\"row\":2}" }) |bad|
        try std.testing.expectEqual(null, Action.decode(bad));
}

test "library patch order preserves row order and rejects ambiguous launches" {
    const order = Action.decode("{\"action\":\"launch_order\",\"rows\":[4,2,9]}").?.launch_order;
    try std.testing.expectEqualSlices(usize, &.{ 4, 2, 9 }, order.rows[0..order.len]);
    for ([_][]const u8{
        "{\"action\":\"launch_order\",\"rows\":[1,1]}",
        "{\"action\":\"launch_order\",\"rows\":[1]}",
        "{\"action\":\"launch_game\",\"rows\":[2,3],\"row\":2}",
    }) |bad| try std.testing.expect(Action.decode(bad) == null);
}
