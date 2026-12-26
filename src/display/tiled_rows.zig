// Completed composited rows share one reference image of VRAM, palette and latched OAM.
const std = @import("std");
const video = @import("video.zig");
const Display = @import("compositor.zig").Display;
pub const Revisions = struct { bg: u64, obj: u64 };
const Rows = @This();
const Valid = std.StaticBitSet(video.height);
const Key = struct {
    affine_bias: [2][2]i32,
    regs: [40]u16,
    control: u16,
    windows: [2]bool,
    green_swap: bool,
    stale_bg: bool = false,
    incoming_latch: u16,
    outgoing_latch: u16,
    changed_bg: u32 = 0,
    changed_palette: u32 = 0,
    dependencies: ?Display.RowDependencies = null,
};

text_snapshot_ready: bool = false,
text_generation: u64 = 0,
valid: Valid = .initEmpty(),
keys: [video.height]Key = undefined,
frame_snapshot_ready: bool = false,
has_snapshot: bool = false,
visible_vram_write: bool = false,
skip_frame: bool = false,
frame_bg_revision: u64 = 0,
frame_obj_revision: u64 = 0,
bg_revision: u64 = 0,
obj_revision: u64 = 0,
vram: [96 * 1024]u8 = undefined,
palette: [1024]u8 = undefined,
objects: @import("sprite_scanline.zig").ObjectSnapshot = .{},
bg_blocks: [video.height]Display.BgBlocks = undefined,
changed_bg_blocks: Display.BgBlocks = @splat(0),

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

noinline fn changedBackgroundPages(self: *Rows, live: *const [65536]u8) u32 {
    var changed: u32 = 0;
    var changed_blocks: Display.BgBlocks = @splat(0);
    for (0..32) |page| {
        const old = self.vram[page * 2048 ..][0..2048];
        const new = live[page * 2048 ..][0..2048];
        if (!std.mem.eql(u8, old, new)) {
            var blocks: u32 = 0;
            for (0..32) |block| {
                const offset = block * 64;
                if (!std.mem.eql(u8, old[offset..][0..64], new[offset..][0..64])) {
                    blocks |= @as(u32, 1) << @as(u5, @intCast(block));
                }
            }
            old.* = new.*;
            changed_blocks[page] = blocks;
            changed |= @as(u32, 1) << @as(u5, @intCast(page));
        }
    }
    if (changed != 0) self.changed_bg_blocks = changed_blocks;
    return changed;
}

fn backgroundMatches(self: *const Rows, key: *const Key, y: usize, mask: u32) bool {
    var pages = key.changed_bg & mask;
    if (pages == 0) return true;
    // An undrawn row can accumulate changes from multiple snapshots.
    if (key.stale_bg) return false;
    while (pages != 0) : (pages &= pages - 1) {
        const page = @ctz(pages);
        if (self.changed_bg_blocks[page] & self.bg_blocks[y][page] != 0) return false;
    }
    return true;
}

noinline fn revalidateDependencies(self: *Rows, key: *Key, display: Display, y: usize) bool {
    if (key.dependencies == null) {
        const changes = if (key.changed_bg != 0 and !key.stale_bg)
            &self.changed_bg_blocks
        else
            null;
        key.dependencies = display.rowDependencies(y, &self.bg_blocks[y], changes);
    }
    const deps = key.dependencies orelse return false;
    const obj: u32 = if (display.control & 0x1000 != 0) self.objects.palette_banks[y] else 0;
    if (key.changed_palette & ((obj << 16) | deps.palette) != 0) return false;
    if (!self.backgroundMatches(key, y, deps.bg)) return false;
    key.stale_bg = false;
    key.changed_bg = 0;
    key.changed_palette = 0;
    return true;
}

// After a write during visible drawing, give the next frame a cheap stability
// check. Streaming scenes then pay for two revision checks per frame.
pub fn startFrame(self: *Rows, revisions: Revisions) void {
    self.skip_frame = self.visible_vram_write;
    self.visible_vram_write = false;
    self.frame_snapshot_ready = false;
    if (self.skip_frame) {
        self.valid = .initEmpty();
        self.frame_bg_revision = revisions.bg;
        self.frame_obj_revision = revisions.obj;
    }
}

pub fn finishFrame(self: *Rows, revisions: Revisions) void {
    if (self.skip_frame) self.visible_vram_write = self.vramChanged(revisions);
}

fn vramChanged(self: *const Rows, revisions: Revisions) bool {
    return self.frame_bg_revision != revisions.bg or self.frame_obj_revision != revisions.obj;
}

fn begin(self: *Rows, revisions: Revisions, display: Display) void {
    self.frame_snapshot_ready = true;
    self.text_snapshot_ready = display.control & 0x1007 == 0x1000 and display.control & 0x0f00 != 0;
    self.frame_bg_revision = revisions.bg;
    self.frame_obj_revision = revisions.obj;
    if (!self.has_snapshot) {
        self.vram = display.vram.*;
        self.objects.update(display.oam);
        self.palette = display.palette.*;
        self.has_snapshot = true;
    } else {
        // Direct host edits between frame calls do not increment the guest write counter.
        const same_bg = self.bg_revision == self.frame_bg_revision and
            (!self.text_snapshot_ready or std.mem.eql(u8, self.vram[0..65536], display.vram[0..65536]));
        const bg = if (same_bg) 0 else self.changedBackgroundPages(display.vram[0..65536]);
        if (bg != 0) self.text_generation +%= 1;
        const obj = if (self.obj_revision == self.frame_obj_revision) 0 else changedPages(1024, self.vram[65536..], display.vram[65536..]);
        const pal = changedPages(32, &self.palette, display.palette);
        const moved = !self.objects.matches(display.oam);
        if (moved or obj != 0) {
            Display.invalidateObjectRows(&self.valid, &self.objects.oam, display.oam, obj);
            if (moved) self.objects.update(display.oam);
        }
        if (bg != 0 or pal != 0 or obj != 0 or moved) {
            var it = self.valid.iterator(.{});
            while (it.next()) |line| {
                // Bitmap pixels can occupy both BG and OBJ VRAM pages.
                if (self.keys[line].control & 7 >= 3) {
                    self.valid.unset(line);
                    continue;
                }
                const key = &self.keys[line];
                if (bg != 0 and key.changed_bg != 0) key.stale_bg = true;
                key.changed_bg |= bg;
                key.changed_palette |= pal;
            }
        }
    }
    self.bg_revision = self.frame_bg_revision;
    self.obj_revision = self.frame_obj_revision;
}

fn registersMatch(key: *const Key, display: Display) bool {
    const a = &key.regs;
    const b = &display.registers.values;
    const mode = display.control & 7;
    if (mode != 0 and !std.meta.eql(key.affine_bias, display.affine_bias)) return false;
    if (std.mem.eql(u16, a, b)) return true;
    // BGnCNT occupies 0..4, scroll pairs 4..12, and the two affine
    // transforms 12..28. Games can update inactive layers between frames.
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

pub fn reuse(self: *Rows, revisions: Revisions, display: Display, y: usize, latch: *u16) bool {
    if (display.control & 7 > 5 or display.control & 0x80 != 0 or display.bg_pixel_mask != null) {
        self.valid.unset(y);
        return false;
    }
    if (!self.frame_snapshot_ready) self.begin(revisions, display);
    if (self.vramChanged(revisions)) self.visible_vram_write = true;
    if (self.visible_vram_write or !std.mem.eql(u8, &self.palette, display.palette) or
        (display.control & 0x1000 != 0 and !self.objects.matchesRow(display.oam, y)))
    {
        self.valid.unset(y);
        return false;
    }
    const key = &self.keys[y];
    if (self.valid.isSet(y) and key.control == display.control and key.green_swap == display.green_swap and
        key.incoming_latch == latch.* and std.mem.eql(bool, &key.windows, &display.vertical_windows.active) and registersMatch(key, display))
    {
        if ((key.changed_bg == 0 and key.changed_palette == 0) or
            self.revalidateDependencies(key, display, y))
        {
            latch.* = key.outgoing_latch;
            return true;
        }
    }
    self.valid.set(y);
    key.* = .{
        .affine_bias = display.affine_bias,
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
