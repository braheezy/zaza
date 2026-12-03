const gba = @import("gba");
const display = gba.display;

export var header linksection(".gbaheader") = gba.Header.init("RENDERREUSE", "ZRR1", "00", 0);

const visible_tile_rows = 20;
const foreground = &display.screenblocks[30];
const background = &display.screenblocks[31];

pub export fn main() void {
    display.ctrl.* = .{ .force_blank = true };
    display.bg_palette.colors[1] = .rgb(24, 4, 4);
    display.bg_palette.colors[2] = .rgb(4, 24, 4);
    display.bg_palette.colors[3] = .rgb(4, 4, 24);

    const tiles = &display.charblocks[0].tiles_4bpp;
    tiles[1].fill(1);
    tiles[2].fill(2);
    tiles[3].fill(3);
    for (0..32) |row| {
        for (0..32) |column| {
            const index = 32 * row + column;
            foreground.entries[index] = .{ .tile = if (column % 2 == 0) 1 else 2 };
            background.entries[index] = .{ .tile = 3 };
        }
    }
    display.bg_ctrl[0] = .{ .base_screenblock = 30 };
    display.bg_ctrl[1] = .{ .base_screenblock = 31, .priority = 1 };
    display.bg_scroll[0] = .zero;
    display.bg_scroll[1] = .zero;
    display.blend.ctrl = .{ .mode = .alpha, .a_bg0 = true, .b_bg1 = true };
    display.blend.alpha = .{ .a = 8, .b = 8, ._0 = 0, ._1 = 0 };
    display.ctrl.* = .{ .bg0 = true, .bg1 = true };
    display.status.vblank_interrupt = true;
    gba.interrupt.enable.vblank = true;
    gba.interrupt.master.enable = true;

    var keys: gba.input.KeysState = .{};
    var tile: u10 = 1;
    while (true) {
        gba.bios.vblankIntrWait();
        keys.poll();
        const rows: usize = if (keys.isPressed(.B))
            visible_tile_rows
        else
            @intFromBool(keys.isPressed(.A));
        if (rows != 0) {
            tile = 3 - tile;
            for (0..rows) |row| foreground.entries[32 * row + 8] = .{ .tile = tile };
        }
    }
}
