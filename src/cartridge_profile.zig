const std = @import("std");

/// Select the idle-loop optimization only for a verified cartridge revision.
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

    pub inline fn repeatThumbPoll(comptime profile: Profile, cpu: anytype, bus: anytype, limit: usize, interval: u64) ?Run {
        return switch (profile) {
            .standard => null,
            .advance_wars_2_usa => if (cpu.instruction_address == aw2_key_sampled and
                interval > 143 and limit >= 29) repeatAw2Poll(cpu, bus, limit, interval) else null,
        };
    }
};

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

const Run = struct { instructions: usize, cycles: u64 };
const aw2_key_sampled = 0x0803_6E1E;

// At this Thumb instruction the guest has just loaded KEYINPUT. Its two busy
// callbacks test the byte at 03004094 and return when it is nonzero. Their
// only stores on that path push r4, r5 and LR. The keypad call then replaces
// the saved LR. Require all three words to already have their final values.
fn repeatAw2Poll(cpu: anytype, bus: anytype, limit: usize, interval: u64) ?Run {
    const regs = &cpu.registers;
    const keys: u32 = @as(u10, ~bus.pressed_buttons);
    if (bus.iwram[0x4094] == 0 or keys & 0xF == 0 or
        cpu.cpsr & 0xF000_003F != 0x2000_003F or
        regs[0] != 0x0400_0130 or regs[1] != keys or regs[2] != 0x03FF or
        regs[4] != 0x0300_40EC or regs[14] != 0x0803_6E0D) return null;
    const sp = regs[13];
    if (sp & 3 != 0 or sp < 0x0300_7008 or sp > 0x0300_7FFC or
        bus.iwramWord(sp) != regs[14] or bus.iwramWord(sp - 4) != regs[5] or
        bus.iwramWord(sp - 8) != regs[4]) return null;

    // Measured and checked against single stepping at this WAITCNT and FIFO
    // phase. Both paths restore the same instruction queue, latches and flags.
    const queue = cpu.pipeline orelse return null;
    const fifo = bus.cartridge_prefetch;
    if (bus.waitcnt != 0x45B7 or fifo.next_address != aw2_key_sampled + 4 or
        fifo.halfword_cycles != 2 or fifo.progress != 2 or !bus.next_fetch_nonsequential or
        queue[0] != 0x4A0B or queue[1] != 0x1C10 or bus.prefetch_word != 0x1C10_1C10 or
        bus.next_rom_data_address != null or bus.dma_bus_word != null or
        bus.sound_dma_requests != 0 or bus.timer_elapsed != 0) return null;

    const Period = struct { instructions: usize, cycles: u64, internal: u64, rom_fetch: u64 };
    const period: Period = switch (bus.iwramWord(regs[4])) {
        0x0803_68E9 => .{ .instructions = 29, .cycles = 143, .internal = 9, .rom_fetch = 104 },
        0x0803_69BD => .{ .instructions = 31, .cycles = 156, .internal = 10, .rom_fetch = 110 },
        else => return null,
    };
    const repeats: usize = @intCast(@min(limit / period.instructions, (interval - 1) / period.cycles));
    if (repeats == 0) return null;
    const cycles = period.cycles * repeats;
    const internal = period.internal * repeats;
    cpu.internal_cycles += internal;
    bus.cpu_internal_cycles += internal;
    bus.bus_cycles += cycles - internal;
    bus.rom_fetch_cycles += period.rom_fetch * repeats;
    bus.iwram_data_cycles += 10 * @as(u64, repeats);
    return .{ .instructions = period.instructions * repeats, .cycles = cycles };
}

test "a modified cartridge with the same size and game code keeps standard execution" {
    const rom = try std.testing.allocator.alloc(u8, revisions[0].size);
    defer std.testing.allocator.free(rom);
    @memset(rom, 0);
    @memcpy(rom[0xAC..0xB0], revisions[0].code);
    try std.testing.expectEqual(Profile.standard, Profile.detect(rom));
    try std.testing.expectEqual(Profile.standard, Profile.detect(rom[0..4]));
}
