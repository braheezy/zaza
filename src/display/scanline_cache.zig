//! Tracks the source bytes and palette behind rows retained in the machine framebuffer.

const ScanlineCache = @This();
const Display = @import("compositor.zig").Display;
const video = @import("video.zig");
const ScanlineValidRows = @import("std").StaticBitSet(video.height);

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

/// Check whether the rendered row still matches its source and refresh the cached inputs on a miss.
pub fn reuse(
    self: *ScanlineCache,
    line: usize,
    source: ?Display.RowSource,
    bus: *@import("../core/bus.zig"),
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
                if (bus.bg_palette_dirty) {
                    const palette = bus.palette[0..512];
                    if (!mem.eql(u8, &self.palette, palette)) {
                        self.valid = .initEmpty();
                        self.palette = palette.*;
                    }
                    bus.bg_palette_dirty = !self.track_palette_writes;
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
