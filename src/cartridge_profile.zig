const std = @import("std");
const timing = @import("timing.zig");

/// Select only revisions measured against ordinary execution. Code in RAM must
/// still be checked against the live instruction queue and memory on each use.
pub const Profile = enum {
    standard,
    advance_wars_2_usa,

    pub fn detect(rom: []const u8) Profile {
        for (revisions) |revision| {
            if (rom.len != revision.size or !std.mem.eql(u8, rom[0xAC..0xB0], revision.code))
                continue;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(rom, &digest, .{});
            if (std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), revision.sha256)) return revision.profile;
        }
        return .standard;
    }

    // The IWRAM runner offers only unbanked ARM execution before its next device
    // deadline. A declined block must leave every guest register untouched.
    pub inline fn runIwramBlock(comptime profile: Profile, cpu: anytype, bus: anytype, queue: [2]u32, limit: usize, budget: u64) ?Block {
        return switch (profile) {
            .standard => null,
            .advance_wars_2_usa => if (cpu.instruction_address == aw2_mix_pc and
                limit >= aw2_mix_words.len and budget >= aw2_mix_words.len + 3 * 4)
                tryAw2Mix(&cpu.registers, bus, queue)
            else
                null,
        };
    }
};

const Block = struct { instructions: u8, internal_cycles: u8 };

const Revision = struct {
    profile: Profile,
    code: *const [4]u8,
    size: usize,
    sha256: *const [64]u8,
};

const revisions = [_]Revision{.{
    .profile = .advance_wars_2_usa,
    .code = "AW2E",
    .size = 8 * 1024 * 1024,
    .sha256 = "ef3cc89273f9df88020f07751ea6306b25c39df01893822fe431550eedf9b134",
}};

// This straight-line block has no data accesses, flag writes or branches. Its
// three MULs take at most four internal cycles each, plus eight fetch cycles.
const aw2_mix_pc: u32 = 0x0300_12AC;
const aw2_mix_words = [_]u32{
    0xE009_019E, 0xE080_9BC9, 0xE00C_099A, 0xE3CC_C8FF,
    0xE08C_6466, 0xE00C_099B, 0xE3CC_C8FF, 0xE08C_7467,
};

fn tryAw2Mix(r: *[15]u32, bus: anytype, queue: [2]u32) ?Block {
    if (queue[0] != aw2_mix_words[0] or queue[1] != aw2_mix_words[1]) return null;
    inline for (aw2_mix_words[2..], 2..) |word, i| {
        if (bus.iwramWord(aw2_mix_pc + i * 4) != word) return null;
    }

    const product: i32 = @bitCast(r[14] *% r[1]);
    const sample = r[0] +% @as(u32, @bitCast(product >> 23));
    r[9] = sample;
    const left = (r[10] *% sample) & 0xFF00_FFFF;
    r[6] = left +% std.math.rotr(u32, r[6], 8);
    const right = (r[11] *% sample) & 0xFF00_FFFF;
    r[12] = right;
    r[7] = right +% std.math.rotr(u32, r[7], 8);
    return .{ .instructions = aw2_mix_words.len, .internal_cycles = timing.multiplyCycles(r[1], true) + 2 * timing.multiplyCycles(sample, true) };
}

test "a modified cartridge with the same size and game code keeps standard execution" {
    const rom = try std.testing.allocator.alloc(u8, revisions[0].size);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    @memcpy(rom[0xAC..0xB0], revisions[0].code);
    try std.testing.expectEqual(Profile.standard, Profile.detect(rom));
    try std.testing.expectEqual(Profile.standard, Profile.detect(rom[0..4]));
}
