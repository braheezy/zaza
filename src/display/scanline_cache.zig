//! Tracks the source bytes and palette behind rows retained in the machine framebuffer.

const ScanlineCache = @This();
const Display = @import("compositor.zig").Display;
const video = @import("video.zig");
const ScanlineValidRows = @import("std").StaticBitSet(video.height);

forced_blank: ScanlineValidRows = .initEmpty(),
effects: Display.EffectsCache = .{},
valid: ScanlineValidRows = .initEmpty(),
format: @import("std").meta.Tag(Display.RowSource) = .indexed,
source_bytes: [video.bitmap_size_bytes]u8 = undefined,
palette: [512]u8 = @splat(0),
aligned_text: [video.height]?Display.AlignedTextRow = @splat(null),
tiled: @import("tiled_rows.zig") = .{},

/// Check whether the rendered row still matches its source and refresh the cached inputs on a miss.
pub fn reuse(
    self: *ScanlineCache,
    line: usize,
    source: ?Display.RowSource,
    palette: *const [512]u8,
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
                if (!mem.eql(u8, &self.palette, palette)) {
                    self.valid = .initEmpty();
                    self.palette = palette.*;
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
