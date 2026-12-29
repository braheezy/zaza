//! OAM evaluation and OBJ VRAM fetch slots for the following scanline.
const std = @import("std");
const timing = @import("../core/timing.zig");
const pixels = @import("pixels.zig");
const SpriteTiming = @This();

const Stage = enum(u8) { attributes, third, wait_attributes, wait_third, wait_setup, finished };
pub const Access = struct {
    oam: bool = false,
    vram: bool = false,
};

epoch_start: ?i64 = null, // Relative to the retired display clock.
next_slot: u16 = 0,
next_index: u8 = 0,
stage: Stage = .attributes,
fetches: u8 = 0,
setup: u8 = 0,
candidate_fetches: u8 = 0,
candidate_affine: bool = false,
last_access: Access = .{},
// An OAM or control write prevents reconstructing the earlier slots from memory.
history: bool = false,

pub fn retire(self: *SpriteTiming, cycles: u64) void {
    const start = self.epoch_start orelse return;
    if (cycles >= @as(u64, @intCast(start + timing.cycles_per_line))) {
        self.* = .{};
    } else {
        self.epoch_start = start - @as(i64, @intCast(cycles));
    }
}

pub fn advance(self: *SpriteTiming, phase: u64, ahead: u64, control: u16, oam: *const [1024]u8) Access {
    const frame = (phase + ahead) % timing.cycles_per_frame;
    const line = frame / timing.cycles_per_line;
    const clock = frame % timing.cycles_per_line;
    const eval_line = if (clock >= 40) line else (line + timing.lines_per_frame - 1) % timing.lines_per_frame;
    if (eval_line >= 159 and eval_line != 227) {
        self.* = .{};
        return .{};
    }
    const relative = (clock + timing.cycles_per_line - 40) % timing.cycles_per_line;
    const start = @as(i64, @intCast(ahead)) - @as(i64, @intCast(relative));
    const slots: u16 = @intCast((relative + 1) / 2);
    if (self.epoch_start != start or self.next_slot > slots) self.* = .{ .epoch_start = start };
    const y = (eval_line + 1) % timing.lines_per_frame;
    while (self.next_slot < slots) {
        if (self.stage == .finished and self.fetches == 0) {
            self.next_slot = slots;
            self.last_access = .{};
            break;
        }
        // Disabled OBJ evaluation still walks the entry indices.
        if (control & 0x1000 == 0 and self.stage == .attributes and self.fetches == 0) {
            const skipped = @min(slots - self.next_slot, 128 - @as(u16, self.next_index));
            self.next_index += @intCast(skipped);
            self.next_slot += skipped;
            if (self.next_index == 128) self.stage = .finished;
            self.last_access = .{};
            continue;
        }
        self.last_access = self.step(@intCast(y), control, oam);
        self.next_slot += 1;
    }
    return if (relative & 1 != 0) self.last_access else .{};
}

fn step(self: *SpriteTiming, y: u8, control: u16, oam: *const [1024]u8) Access {
    var access: Access = .{};
    const clock = self.next_slot * 2;
    const free_hblank = control & 0x20 != 0;
    const oam_limit: u16 = if (free_hblank) 960 else 1230;
    const vram_limit: u16 = if (free_hblank) 958 else 1230;
    const setup_before = self.setup;
    if (self.fetches != 0 and setup_before == 0) {
        access.vram = clock <= vram_limit;
        self.fetches -= 1;
        if (self.fetches == 0) {
            self.stage = switch (self.stage) {
                .wait_attributes => .attributes,
                .wait_third => .third,
                else => self.stage,
            };
        }
    }
    switch (self.stage) {
        .attributes => {
            if (self.next_index == 128 or clock > oam_limit) {
                self.stage = .finished;
            } else {
                const index = self.next_index;
                self.next_index += 1;
                const busy = self.fetches != 0;
                access.oam = control & 0x1000 != 0;
                if (access.oam and self.latchCandidate(y, oam, index)) {
                    self.stage = if (busy) .wait_third else .third;
                } else if (self.next_index == 128) {
                    self.stage = .finished;
                } else {
                    self.stage = if (busy) .wait_attributes else .attributes;
                }
            }
        },
        .third => {
            access.oam = clock <= oam_limit;
            self.fetches = self.candidate_fetches;
            if (self.candidate_affine) {
                self.setup = 5;
                self.stage = .wait_setup;
            } else {
                self.stage = if (self.next_index == 128) .finished else .attributes;
            }
        },
        else => {},
    }
    if (setup_before != 0) {
        if (setup_before > 1) access.oam = clock <= oam_limit;
        if (setup_before == 2) self.stage = if (self.next_index == 128) .finished else .attributes;
        self.setup -= 1;
    }
    return access;
}

fn latchCandidate(self: *SpriteTiming, y: u8, oam: *const [1024]u8, index: u8) bool {
    const offset = @as(usize, index) * 8;
    const first = pixels.readHalf(oam, offset);
    const second = pixels.readHalf(oam, offset + 2);
    const affine = first & 0x100 != 0;
    const double_size = first & 0x200 != 0;
    if (!affine and double_size) return false;
    const width, const height = pixels.objectDimensions(@truncate(first >> 14), @truncate(second >> 14));
    const scale: usize = if (double_size) 2 else 1;
    if (y -% @as(u8, @truncate(first)) >= height * scale) return false;
    const x = second & 511;
    if (x >= 240 and x + width * scale <= 512) return false;
    self.candidate_affine = affine;
    self.candidate_fetches = @intCast(width * scale / @as(usize, if (affine) 1 else 2));
    return true;
}

pub fn valid(self: SpriteTiming) bool {
    const start = self.epoch_start orelse return false;
    return self.history and start > -timing.cycles_per_line and start < timing.cycles_per_line and
        self.next_slot > 0 and self.next_slot <= timing.cycles_per_line / 2 and self.next_index <= 128 and
        self.fetches <= 128 and self.setup <= 5 and self.candidate_fetches <= 128;
}

test "sprite evaluation retains attributes sampled before a write" {
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| std.mem.writeInt(u16, oam[i * 8 ..][0..2], 0x0200, .little);
    std.mem.writeInt(u16, oam[0..2], 1, .little);
    std.mem.writeInt(u16, oam[2..4], 0xc000, .little);
    var eval: SpriteTiming = .{};
    try std.testing.expect(eval.advance(0, 41, 0x1000, &oam).oam);
    std.mem.writeInt(u16, oam[2..4], 0, .little);
    try std.testing.expect(eval.advance(0, 107, 0x1000, &oam).vram);
    try std.testing.expect(!eval.advance(0, 109, 0x1000, &oam).vram);
}

test "affine evaluator reads four coefficients and respects HBlank free" {
    var oam: [1024]u8 = @splat(0);
    for (0..128) |i| {
        std.mem.writeInt(u16, oam[i * 8 ..][0..2], 0x0301, .little);
        std.mem.writeInt(u16, oam[i * 8 + 2 ..][0..2], 0xc000, .little);
    }
    var eval: SpriteTiming = .{};
    for ([_]u64{ 41, 43, 45, 47, 49, 51, 53 }) |clock| {
        const access = eval.advance(0, clock, 0x1020, &oam);
        try std.testing.expect(access.oam);
        try std.testing.expect(!access.vram);
    }
    try std.testing.expect(eval.advance(0, 55, 0x1020, &oam).vram);
    try std.testing.expect(!eval.advance(0, 1001, 0x1020, &oam).vram);
    try std.testing.expect(!eval.advance(0, 1003, 0x1020, &oam).oam);
    eval = .{};
    try std.testing.expect(eval.advance(0, 1003, 0x1000, &oam).vram);
    try std.testing.expect(eval.advance(0, timing.cycles_per_line + 1, 0x1000, &oam).vram);
    try std.testing.expect(!eval.advance(0, 159 * timing.cycles_per_line + 41, 0x1000, &oam).vram);
}
