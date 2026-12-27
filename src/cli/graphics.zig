//! Read-only display observations at the current session boundary.
const std = @import("std");
const gba = @import("libzaza");
const Machine = @TypeOf(@as(gba.Emulator, undefined).machine);
const Writer = std.Io.Writer;

pub const Request = struct {
    layer: ?u2 = null,
    diff: bool = false,
    from: ?[]const u8 = null,
    offset: usize = 0,

    pub fn parse(words: *std.mem.TokenIterator(u8, .any)) !Request {
        const verb = words.next() orelse return .{};
        const diff = std.mem.eql(u8, verb, "diff");
        if (!diff and !std.mem.eql(u8, verb, "tiles")) return error.InvalidGraphicsQuery;
        const index = words.next() orelse return error.MissingLayer;
        const layer = std.fmt.parseInt(u2, index, 10) catch return error.InvalidLayer;
        var request: Request = .{ .layer = layer, .diff = diff };
        if (diff and std.mem.startsWith(u8, words.peek() orelse "", "from=")) {
            request.from = words.next().?["from=".len..];
            if (request.from.?.len == 0) return error.InvalidCheckpointName;
        }
        if (words.next()) |option| {
            if (!std.mem.startsWith(u8, option, "offset=")) return error.UnexpectedArgument;
            request.offset = std.fmt.parseInt(usize, option["offset=".len..], 10) catch return error.InvalidOffset;
        }
        if (words.next() != null) return error.UnexpectedArgument;
        return request;
    }
};

pub const Background = struct {
    id: u2,
    kind: enum { text, affine, bitmap },
    priority: u16,
    scroll_x: ?u16 = null,
    scroll_y: ?u16 = null,
    ref_x_256: ?i32 = null,
    ref_y_256: ?i32 = null,
    width_tiles: usize = 0,
    height_tiles: usize = 0,
    map_base: ?usize = null,
    char_base: ?usize = null,

    pub fn read(machine: *const Machine, id: u2) ?Background {
        const display = machine.bus.dispcnt;
        if (display & (@as(u16, 0x100) << id) == 0) return null;
        const regs = &machine.bus.display_registers;
        const n: u32 = id;
        const control = regs.stored(0x04000008 + n * 2);
        var bg: Background = .{
            .id = id,
            .priority = control & 3,
            .kind = switch (display & 7) {
                0 => .text,
                1 => if (id < 2) .text else if (id == 2) .affine else return null,
                2 => if (id >= 2) .affine else return null,
                3...5 => if (id == 2) .bitmap else return null,
                else => return null,
            },
        };
        if (bg.kind == .text) {
            bg.scroll_x = regs.stored(0x04000010 + n * 4);
            bg.scroll_y = regs.stored(0x04000012 + n * 4);
            bg.width_tiles = if (control & 0x4000 != 0) 64 else 32;
            bg.height_tiles = if (control & 0x8000 != 0) 64 else 32;
        } else {
            bg.ref_x_256 = regs.affineReference(0x04000028 + (n - 2) * 16);
            bg.ref_y_256 = regs.affineReference(0x0400002c + (n - 2) * 16);
            if (bg.kind == .bitmap) return bg;
            bg.width_tiles = @as(usize, 16) << @intCast(control >> 14);
            bg.height_tiles = bg.width_tiles;
        }
        bg.map_base = @as(usize, (control >> 8) & 31) * 0x800;
        bg.char_base = @as(usize, (control >> 2) & 3) * 0x4000;
        return bg;
    }

    fn entry(bg: Background, machine: *const Machine, index: usize) ?u16 {
        const vram = machine.bus.vram[0..0x10000];
        if (bg.kind == .affine) return vram[(bg.map_base.? + index) % vram.len];
        // Text maps use 32x32 screen blocks, even on a 64-tile-wide layer.
        const x = index % bg.width_tiles;
        const y = index / bg.width_tiles;
        const block = (y / 32) * (bg.width_tiles / 32) + x / 32;
        const address = bg.map_base.? + block * 0x800 + ((y % 32) * 32 + x % 32) * 2;
        if (address >= vram.len) return null;
        return std.mem.readInt(u16, vram[address..][0..2], .little);
    }
};

fn reply(writer: *Writer, frame: u64, data: anytype) !void {
    try writer.print("ok {d} ", .{frame});
    try std.json.Stringify.value(data, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeByte('\n');
    try writer.flush();
}

pub fn write(writer: *Writer, frame: u64, machine: *const Machine, request: Request, baseline: ?*const Machine) !void {
    if (request.layer) |id| {
        const bg = Background.read(machine, id) orelse return error.NoTilemap;
        if (bg.kind == .bitmap) return error.NoTilemap;
        const original: ?Background = if (baseline) |other| Background.read(other, id) orelse return error.IncompatibleTilemap else null;
        if (original) |previous| {
            if (previous.kind != bg.kind or previous.width_tiles != bg.width_tiles or previous.height_tiles != bg.height_tiles)
                return error.IncompatibleTilemap;
        }
        const Cell = struct { x: usize, y: usize, entry: ?u16, tile: ?u16, before: ?u16 };
        var cells: [32]Cell = undefined;
        var count: usize = 0;
        var used: usize = 0;
        for (0..bg.width_tiles * bg.height_tiles) |i| {
            const value = bg.entry(machine, i);
            const before = if (baseline) |other| original.?.entry(other, i) else null;
            if (baseline != null and value == before) continue;
            if (count >= request.offset and used < cells.len) {
                cells[used] = .{
                    .x = i % bg.width_tiles,
                    .y = i / bg.width_tiles,
                    .entry = value,
                    .tile = if (value) |raw| raw & 0x3ff else null,
                    .before = before,
                };
                used += 1;
            }
            count += 1;
        }
        const next: ?usize = if (request.offset < count and request.offset + used < count) request.offset + used else null;
        return reply(writer, frame, .{ .bg = bg, .count = count, .next = next, .cells = cells[0..used] });
    }
    var layers: [4]Background = undefined;
    var backgrounds: std.ArrayList(Background) = .initBuffer(&layers);
    for (0..4) |i| if (Background.read(machine, @intCast(i))) |bg| {
        backgrounds.appendAssumeCapacity(bg);
    };
    const display = machine.bus.dispcnt;
    var objects: [128]gba.Sprite = undefined;
    var sprites: std.ArrayList(gba.Sprite) = .initBuffer(&objects);
    if (display & 0x1000 != 0) {
        for (0..128) |i| if (gba.Sprite.read(&machine.bus.oam, i)) |obj| {
            sprites.appendAssumeCapacity(obj);
        };
    }
    try reply(writer, frame, .{ .mode = display & 7, .forced_blank = display & 0x80 != 0, .backgrounds = backgrounds.items, .sprites = sprites.items });
}
