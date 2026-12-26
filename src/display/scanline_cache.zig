//! Tracks the source bytes and palette behind rows retained in the machine framebuffer.

const ScanlineCache = @This();
const Display = @import("compositor.zig").Display;
const video = @import("video.zig");
const ScanlineValidRows = @import("std").StaticBitSet(video.height);

pub const Revisions = @import("tiled_rows.zig").Revisions;
// Borrowed only while the frame runner is active.
worker: ?*@import("worker.zig") = null,
// Waking a worker costs more than reusing a screen of cached rows. Allow
// alternating heavy/light frames before switching back to inline drawing.
active_rows: usize = 0,
light_frames: u2 = 0,
streaming_vram: bool = false,
// Host preference for an unobserved frame. Never serialized.
skip_pixels: bool = false,
// Only the frame runner owns palette memory between scanlines.
track_palette_writes: bool = false,
forced_blank: ScanlineValidRows = .initEmpty(),
effects: Display.EffectsCache = .{},
valid: ScanlineValidRows = .initEmpty(),
// No rows are valid yet. Zero-valued defaults let the compiler clear this
// cache without embedding a half-megabyte initializer in the binary.
format: @import("std").meta.Tag(Display.RowSource) = .direct,
source_bytes: [video.bitmap_size_bytes]u8 = undefined,
palette: [512]u8 = @splat(0),
aligned_text: [video.height]?Display.AlignedTextRow = @splat(null),
tiled: @import("tiled_rows.zig") = .{},
// Keep the worker's counter away from the producer's active_rows.
composited_rows: usize = 0,

pub fn finishWorkload(self: *ScanlineCache, extra: usize) void {
    // Full-screen effects can still coincide with a guest sleeping through
    // scanout. Both CPU and compositor need work for parallelism to pay off.
    if (!self.tiled.visible_vram_write) self.streaming_vram = false;
    // Each enhanced row draws three more samples, so even a short burst
    // of CPU work can cover the handoff in a transformed scene.
    const min_active: usize = if (extra >= video.height / 2) video.height / 16 else video.height / 4;
    if (self.streaming_vram) {
        self.light_frames = 2;
    } else if (self.active_rows < min_active or self.composited_rows + 3 * extra < video.height / 2) {
        self.light_frames +|= 1;
    } else {
        self.light_frames = 0;
    }
}

/// Check whether the rendered row still matches its source and refresh the cached inputs on a miss.
fn reuse(
    self: *ScanlineCache,
    line: usize,
    source: ?Display.RowSource,
    colors: *const [1024]u8,
    palette_dirty: *bool,
) bool {
    const row = source orelse {
        if (self.valid.isSet(line)) self.valid.unset(line);
        return false;
    };
    const mem = @import("std").mem;
    switch (row) {
        inline else => |bytes, format| {
            if (self.format != format) {
                self.valid = .initEmpty();
                self.format = format;
            }
            if (comptime format == .indexed) {
                if (palette_dirty.*) {
                    const palette = colors[0..512];
                    if (!mem.eql(u8, &self.palette, palette)) {
                        self.valid = .initEmpty();
                        self.palette = palette.*;
                    }
                    palette_dirty.* = !self.track_palette_writes;
                }
            }

            const row_bytes = bytes.len;
            const cached = self.source_bytes[line * row_bytes ..][0..row_bytes];
            if (self.valid.isSet(line) and (cached == bytes or mem.eql(u8, cached, bytes)))
                return true;
            if (cached != bytes) cached.* = bytes.*;
            self.valid.set(line);
            return false;
        },
    }
}

/// Only the drawing thread accesses these outputs until the frame runner returns.
pub const Output = struct {
    cache: *ScanlineCache,
    frame: *video.Frame,
    affine: ?*video.AffineFrame,
    latch: *u16,

    pub fn draw(self: Output, line: usize, input: Display, revisions: Revisions, palette_dirty: *bool) void {
        const cache = self.cache;
        var display = input;
        const control = display.control;
        if (control & 0x80 != 0) {
            if (!cache.forced_blank.isSet(line)) {
                self.frame[line] = @splat(video.decodeColor(0x7FFF));
                cache.forced_blank.set(line);
                // Every other row cache describes pixels that the white fill replaced.
                cache.valid.unset(line);
                cache.tiled.valid.unset(line);
                cache.effects.valid.unset(line);
            }
            return;
        }
        cache.forced_blank.unset(line);

        display.objects = &cache.tiled.objects;
        if (self.affine) |out| display.renderAffineSamples(line, out, self.latch.*);
        // A validated tiled row already contains its final pixels and outgoing VRAM latch.
        // Check it before fetching a single text background again on the next frame.
        // Sprite evaluation is the extra cost that favors the composited cache here.
        const early_tiled = control & 0x1007 == 0x1000 and !cache.tiled.skip_frame;
        if (early_tiled and cache.tiled.reuse(revisions, display, line, self.latch)) return;
        defer if (early_tiled) cache.tiled.recordLatch(line, self.latch.*);
        var text_pixels: [4][video.width]u8 = undefined;
        var text_cache: Display.TextRowCache = .{
            .revision = revisions.bg,
            .previous = if (cache.format == .indexed and
                cache.valid.isSet(line)) cache.aligned_text[line] else null,
            .pixels = cache.source_bytes[line * video.width ..][0..video.width],
        };
        const source = display.plainRowSource(line, &text_pixels, self.latch, &text_cache, &cache.tiled.objects);
        cache.aligned_text[line] = text_cache.next;
        if (source != null) {
            cache.effects.valid.unset(line);
            if (!early_tiled) cache.tiled.valid.unset(line);
        }
        if (!cache.reuse(line, source, display.palette, palette_dirty)) {
            const row = &self.frame[line];
            if (source) |plain| {
                display.renderPlainRow(row, plain);
            } else {
                const tiled = &cache.tiled;
                if (early_tiled or tiled.skip_frame or !tiled.reuse(revisions, display, line, self.latch)) {
                    var lookup = cache.effects.begin(line);
                    display.effects_row = &lookup;
                    if (early_tiled and cache.track_palette_writes and tiled.text_snapshot_ready and tiled.frame_snapshot_ready and !tiled.visible_vram_write)
                        display.text_generation = tiled.text_generation;
                    cache.composited_rows += 1;
                    display.renderLine(line, row, self.latch);
                    if (!early_tiled and !tiled.skip_frame) tiled.recordLatch(line, self.latch.*);
                }
            }
        }
    }
};
