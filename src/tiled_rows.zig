// Completed composited rows share one reference image of VRAM, palette and latched OAM.
const std = @import("std");
const video = @import("video.zig");
const Display = @import("display.zig").Display;
const Bus = @import("bus.zig");
const Rows = @This();
const Valid = std.StaticBitSet(video.height);
const Key = struct {
    regs: [40]u16,
    control: u16,
    windows: [2]bool,
    green_swap: bool,
    incoming_latch: u16,
    outgoing_latch: u16,
    changed_bg: u32 = 0,
    changed_palette: u32 = 0,
    dependencies: ?Display.RowDependencies = null,
};

valid: Valid = .initEmpty(),
keys: [video.height]Key = undefined,
needs_snapshot: bool = true,
has_snapshot: bool = false,
visible_vram_write: bool = false,
skip_frame: bool = false,
frame_bg_revision: u64 = 0,
frame_obj_revision: u64 = 0,
bg_revision: u64 = 0,
obj_revision: u64 = 0,
vram: [96 * 1024]u8 = undefined,
palette: [1024]u8 = undefined,
oam: [1024]u8 = undefined,
object_palette_banks: [video.height]u16 = undefined,

fn changedPages(comptime size: usize, saved: *[32 * size]u8, live: *const [32 * size]u8) u32 {
    var changed: u32 = 0;
    for (0..32) |i| {
        const old = saved[i * size ..][0..size];
        const new = live[i * size ..][0..size];
        if (!std.mem.eql(u8, old, new)) {
            old.* = new.*;
            changed |= @as(u32, 1) << @intCast(i);
        }
    }
    return changed;
}

// After a write during visible drawing, give the next frame a cheap stability
// check. Streaming scenes then pay for two revision checks per frame.
pub fn startFrame(self: *Rows, bus: *const Bus) void {
    self.skip_frame = self.visible_vram_write;
    self.visible_vram_write = false;
    self.needs_snapshot = true;
    if (self.skip_frame) {
        self.valid = .initEmpty();
        self.frame_bg_revision = bus.bg_vram_revision;
        self.frame_obj_revision = bus.obj_vram_revision;
    }
}

pub fn finishFrame(self: *Rows, bus: *const Bus) void {
    if (self.skip_frame) self.visible_vram_write = self.vramChanged(bus);
}

fn vramChanged(self: *const Rows, bus: *const Bus) bool {
    return self.frame_bg_revision != bus.bg_vram_revision or self.frame_obj_revision != bus.obj_vram_revision;
}

fn begin(self: *Rows, bus: *const Bus, display: Display) void {
    self.needs_snapshot = false;
    self.frame_bg_revision = bus.bg_vram_revision;
    self.frame_obj_revision = bus.obj_vram_revision;
    if (!self.has_snapshot) {
        self.vram = display.vram.*;
        self.oam = display.oam.*;
        self.palette = display.palette.*;
        Display.objectPaletteBanks(display.oam, &self.object_palette_banks);
        self.has_snapshot = true;
    } else {
        const bg = if (self.bg_revision == self.frame_bg_revision) 0 else changedPages(2048, self.vram[0..65536], display.vram[0..65536]);
        const obj = if (self.obj_revision == self.frame_obj_revision) 0 else changedPages(1024, self.vram[65536..], display.vram[65536..]);
        const pal = changedPages(32, &self.palette, display.palette);
        const moved = !std.mem.eql(u8, &self.oam, display.oam);
        if (moved or obj != 0) {
            Display.invalidateObjectRows(&self.valid, &self.oam, display.oam, obj);
            if (moved) {
                self.oam = display.oam.*;
                Display.objectPaletteBanks(display.oam, &self.object_palette_banks);
            }
        }
        if (bg != 0 or pal != 0 or obj != 0 or moved) {
            var it = self.valid.iterator(.{});
            while (it.next()) |line| {
                // Bitmap pixels can occupy both BG and OBJ VRAM pages.
                if (self.keys[line].control & 7 >= 3) {
                    self.valid.unset(line);
                    continue;
                }
                self.keys[line].changed_bg |= bg;
                self.keys[line].changed_palette |= pal;
            }
        }
    }
    self.bg_revision = self.frame_bg_revision;
    self.obj_revision = self.frame_obj_revision;
}

fn registersMatch(key: *const Key, display: Display) bool {
    const a = &key.regs;
    const b = &display.registers.values;
    if (std.mem.eql(u16, a, b)) return true;
    // BGnCNT occupies 0..4, scroll pairs 4..12, and the two affine
    // transforms 12..28. Games can update inactive layers between frames.
    const mode = display.control & 7;
    if (mode >= 3) return false;
    for (0..4) |i| {
        if (display.control & (@as(u16, 0x100) << @intCast(i)) == 0) continue;
        const text = mode == 0 or (mode == 1 and i < 2);
        const affine = (mode == 1 and i == 2) or (mode == 2 and i >= 2);
        if (!text and !affine) continue;
        if (a[i] != b[i]) return false;
        if (text and !std.mem.eql(u16, a[4 + i * 2 ..][0..2], b[4 + i * 2 ..][0..2])) return false;
        if (affine and !std.mem.eql(u16, a[12 + (i - 2) * 8 ..][0..8], b[12 + (i - 2) * 8 ..][0..8])) return false;
    }
    // Horizontal window bounds and masks only participate when a window is enabled.
    if (display.control & 0xe000 != 0 and !std.mem.eql(u16, a[28..34], b[28..34])) return false;
    // MOSAIC through BLDY, including the reserved halfword after MOSAIC.
    return std.mem.eql(u16, a[34..39], b[34..39]);
}

pub fn reuse(self: *Rows, bus: *const Bus, display: Display, y: usize, latch: *u16) bool {
    if (display.control & 7 > 5 or display.control & 0x80 != 0 or display.bg_pixel_mask != null) {
        self.valid.unset(y);
        return false;
    }
    if (self.needs_snapshot) self.begin(bus, display);
    if (self.vramChanged(bus)) self.visible_vram_write = true;
    if (self.visible_vram_write or !std.mem.eql(u8, &self.palette, display.palette) or
        (display.control & 0x1000 != 0 and !std.mem.eql(u8, &self.oam, display.oam)))
    {
        self.valid.unset(y);
        return false;
    }
    const key = &self.keys[y];
    if (self.valid.isSet(y) and key.control == display.control and key.green_swap == display.green_swap and
        key.incoming_latch == latch.* and std.mem.eql(bool, &key.windows, &display.vertical_windows.active) and registersMatch(key, display))
    {
        // The map pages themselves are dependencies, so a changed map cannot
        // validate an old row using a new set of tile or palette references.
        var clean = true;
        if (key.changed_bg != 0 or key.changed_palette != 0) {
            const deps = key.dependencies orelse display.rowDependencies(y);
            key.dependencies = deps;
            const obj: u32 = if (display.control & 0x1000 != 0) self.object_palette_banks[y] else 0;
            clean = key.changed_bg & deps.bg == 0 and key.changed_palette & ((obj << 16) | deps.palette) == 0;
        }
        if (clean) {
            key.changed_bg = 0;
            key.changed_palette = 0;
            latch.* = key.outgoing_latch;
            return true;
        }
    }
    self.valid.set(y);
    key.* = .{
        .regs = display.registers.values,
        .control = display.control,
        .windows = display.vertical_windows.active,
        .green_swap = display.green_swap,
        .incoming_latch = latch.*,
        .outgoing_latch = undefined,
    };
    return false;
}

pub fn recordLatch(self: *Rows, y: usize, latch: u16) void {
    if (self.valid.isSet(y)) self.keys[y].outgoing_latch = latch;
}
