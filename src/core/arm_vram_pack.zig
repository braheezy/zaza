//! Batch ARM byte packing and halfword fills within a mapped VRAM interval.
const std = @import("std");
const Bus = @import("bus.zig");
const Cpu = @import("cpu.zig");
const timing = @import("timing.zig");

pub const mapped_entries = [_]u32{ first_byte, raster_entry, byte_texture[0] };

const first_byte = 0xe4d0_8001; // LDRB r8, [r0], #1.
const next_byte = 0xe4d0_3001; // LDRB r3, [r0], #1.
const store = 0xe481_8004; // STR r8, [r1], #4.
const subtract = 0xe252_2001; // SUBS r2, r2, #1.
const straight = [_]u32{
    first_byte, next_byte, 0xe188_8403, next_byte, 0xe188_8803, next_byte, 0xe188_8c03, store,
};
const counted = [_]u32{
    first_byte, subtract, 0x0aff_ff8f, // Stop on a partial word.
    0xe359_0001, 0x9481_8000, // CMP r9, #1; STRLS r8, [r1].
    next_byte,   0xe188_8403,
    subtract,    0x0aff_ff98,
    0xe359_0002, 0x9481_8000,
    next_byte,   0xe188_8803,
    subtract,    0x0aff_ffa1,
    0xe359_0003, 0x9481_8000,
    next_byte,   0xe188_8c03,
    store,       subtract,
};

pub inline fn starts(queue: [2]u32) bool {
    return queue[0] == first_byte and (queue[1] == next_byte or queue[1] == subtract);
}

pub inline fn startsFill(queue: [2]u32) bool {
    return queue[0] == queue[1] and queue[0] & 0xfff0_0fff == 0xe0c0_00b2;
}

const byte_texture = [_]u32{
    0xe08c_c002, 0xe1a0_664c, 0xe1a0_6416, 0xe08e_e005, 0xe186_664e,
    0xe7d3_6006, 0xe281_1001, 0xe151_0007, 0xe7c0_6001, 0xbaff_fff5,
};
const byte_texture_code = encodeWords(&byte_texture);
const transparent_byte_texture = [_]u32{
    0xe08c_c002, 0xe1a0_764c, 0xe1a0_7417, 0xe08e_e006, 0xe187_764e,
    0xe7d3_7007, 0xe281_1001, 0xe357_0000, 0x17c0_7001, 0xe151_0005,
    0xbaff_fff4,
};
const transparent_byte_texture_code = encodeWords(&transparent_byte_texture);

pub inline fn startsByteTexture(queue: [2]u32) bool {
    return queue[0] == byte_texture[0] and (queue[1] == byte_texture[1] or
        queue[1] == transparent_byte_texture[1]);
}

/// Sample fixed-point coordinates while drawing an indexed span in work RAM.
pub inline fn drawByteTexture(cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    return if (queue[1] == transparent_byte_texture[1])
        drawByteTextureSpan(true, cpu, bus, queue, limit, budget)
    else
        drawByteTextureSpan(false, cpu, bus, queue, limit, budget);
}

noinline fn drawByteTextureSpan(comptime transparent: bool, cpu: *Cpu, bus: *Bus, queue: *[2]u32, limit: usize, budget: u64) Cpu.InstructionRun {
    const pattern = if (transparent) &transparent_byte_texture_code else &byte_texture_code;
    const steps = pattern.len / 4;
    const pc = cpu.instruction_address;
    const code = bus.iwram[pc % bus.iwram.len ..];
    const byte_cycles = timing.ramAccessCycles(u8, 2);
    const internal_cycles = 2; // Register shift and load completion.
    const period = steps + 2 * byte_cycles + internal_cycles + 2;
    const capacity = @min(limit / steps, budget / period);
    if (capacity == 0 or bus.observed_read != null or bus.dma_active or bus.immediate_dma_at != null or
        code.len < pattern.len + 8 or (pc + pattern.len + 4) >> 24 != 3 or
        !std.mem.eql(u8, code[0..pattern.len], pattern)) return .{};

    const output = cpu.registers[0];
    const source = cpu.registers[3];
    const bound = cpu.registers[if (transparent) 5 else 7];
    const step_u = cpu.registers[2];
    const step_v = cpu.registers[if (transparent) 6 else 5];
    const shift: u8 = @truncate(cpu.registers[4]);
    var index = cpu.registers[1];
    var u = cpu.registers[12];
    var v = cpu.registers[14];
    var texel: u8 = undefined;
    var count: usize = 0;
    var skipped: u64 = 0;
    var taken = true;
    while (count < capacity and taken) {
        const next_u = u +% step_u;
        const next_v = v +% step_v;
        const column: u32 = @bitCast(@as(i32, @bitCast(next_u)) >> 12);
        const row: u32 = @bitCast(@as(i32, @bitCast(next_v)) >> 12);
        const offset = (if (shift < 32) column << @as(u5, @intCast(shift)) else 0) | row;
        const address = source +% offset;
        const next_index = index +% 1;
        const dest = output +% next_index;
        if (address >> 24 != 2 or dest >> 24 != 2) break;
        texel = bus.ewram[address % bus.ewram.len];
        if (transparent and texel == 0) {
            skipped += 1;
        } else {
            bus.ewram[dest % bus.ewram.len] = texel;
        }
        u = next_u;
        v = next_v;
        index = next_index;
        taken = @as(i32, @bitCast(index)) < @as(i32, @bitCast(bound));
        count += 1;
    }
    if (count == 0) return .{};
    cpu.registers[1] = index;
    cpu.registers[if (transparent) 7 else 6] = texel;
    cpu.registers[12] = u;
    cpu.registers[14] = v;
    cpu.writeFlags(Cpu.addWithCarry(index, ~bound, true).flags);
    cpu.internal_cycles += internal_cycles * count;
    if (!taken) {
        const next = pc + @as(u32, pattern.len);
        queue.* = .{ bus.iwramWord(next), bus.iwramWord(next + 4) };
        cpu.instruction_address = next;
    }
    const cycles = period * count - skipped * byte_cycles - @as(u64, if (taken) 0 else 2);
    return .{ .steps = steps * count, .cycles = cycles };
}

pub const raster_backedge = 0x1aff_ff70;
const raster = [_]u32{
    0xe1a0_5841, 0xe075_6843, 0xda00_0086, // Compute left edge and width, skipping empty rows.
    0xe08b_5005, 0xe315_0001, 0x0a00_0003,
    0xe575_9001, 0xe189_9407, 0xe0c5_90b2, 0xe246_6001, // Preserve the first pixel of an odd halfword.
    0xe1b0_60a6, 0xe266_6077, 0xe08f_f106, // Jump into the unrolled halfword stores.
} ++ [_]u32{0xe0c5_70b2} ** 120 ++ [_]u32{
    0x3a00_0003, 0xe1d5_60b0, 0xe206_6cff, 0xe186_6427, 0xe1c5_60b0, // Preserve the last pixel when needed.
    0xe081_1002, 0xe083_3004, 0xe28b_b0f0, 0xe250_0001, raster_backedge,
};
const raster_bytes = blk: {
    var bytes: [raster.len * 4]u8 = undefined;
    for (raster, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};
pub const raster_entry = raster[0];

pub inline fn startsRaster(queue: [2]u32) bool {
    return queue[0] == raster[0] and queue[1] == raster[1];
}

pub inline fn startsRasterCall(queue: [2]u32) bool {
    return queue[0] == 0xe58d_e048 and queue[1] == raster[0];
}

/// Retire the return-address save before entering the row batch from a call.
pub noinline fn rasterCall(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const address = cpu.registers[Cpu.stack_pointer] +% 72;
    const region: u8 = @truncate(address >> 24);
    if (limit == 0 or (region != 2 and region != 3) or address & 3 != 0 or
        bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    const data_cycles = timing.ramAccessCycles(u32, region);
    const cost = data_cycles + 1;
    if (cost > budget) return .{};
    const pc = cpu.instruction_address;
    if ((pc +% 8) >> 24 != 3) return .{};
    const slot = bus.ramWordSpan(address, 1) orelse return .{};
    // Fetch the second lookahead before the store can replace it.
    const lookahead = bus.iwramWord(pc + 8);
    std.mem.writeInt(u32, slot[0..4], cpu.registers[Cpu.link_register], .little);
    if (region == 3) bus.iwram_data_cycles += data_cycles;
    cpu.instruction_address = pc + 4;
    queue.* = .{ queue[1], lookahead };
    var span = rasterRows(cpu, bus, queue, limit - 1, budget - cost);
    span.steps += 1;
    span.cycles += cost;
    return span;
}

const texture_words = [_]u32{
    0xe208_acff, 0xe18a_ac28, 0xe7de_a00a, 0xe088_8009, // Index the first byte and advance the phase.
    0xe208_7cff, 0xe187_7c28, 0xe7de_7007, 0xe088_8009, // Index the second byte.
    0xe18a_a407, 0xe0c5_a0b2, // Pack both pixels into one VRAM halfword.
};
pub const texture_backedge = 0x5aff_ffad;
const texture_bytes = blk: {
    var bytes: [texture_words.len * 4]u8 = undefined;
    for (texture_words, 0..) |word, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    break :blk bytes;
};

pub inline fn startsTexture(queue: [2]u32) bool {
    return queue[0] == texture_words[0] and queue[1] == texture_words[1];
}

/// Retire complete pairs from a fixed-point indexed texture span.
pub noinline fn texture(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const base = cpu.registers[Cpu.link_register];
    const destination = cpu.registers[5];
    if (destination >> 24 != 6 or destination & 1 != 0 or
        bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active or bus.observed_read != null) return .{};
    const region: u8 = @truncate(base >> 24);
    const rom = base >= Bus.rom_base and base < 0x0d00_0000;
    const source = switch (region) {
        2 => bus.ewram[base % bus.ewram.len ..],
        3 => bus.iwram[base % bus.iwram.len ..],
        else => blk: {
            const offset = base & 0x01ff_ffff;
            if (!rom or offset >= bus.rom.len or (offset < 0xca and bus.hasCartridgeGpio())) return .{};
            break :blk bus.rom[offset..@min(bus.rom.len, 0x0200_0000)];
        },
    };
    const read = if (rom)
        timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, @truncate(base >> 25))
    else
        timing.ramAccessCycles(u8, region);
    const period = texture_words.len + 3 + 2 * @as(u64, read);
    const pc = cpu.instruction_address;
    const code = bus.iwram[pc % bus.iwram.len ..];
    const capacity: u32 = @intCast(@min(8, limit / texture_words.len, budget / period, (code.len -| 8) / texture_bytes.len));
    if (capacity == 0) return .{};
    const output = bus.ramTransferSpan(u16, destination, capacity) orelse return .{};
    var phase = cpu.registers[8];
    const stride = cpu.registers[9];
    var count: u32 = 0;
    var packed_color: u16 = undefined;
    var second: u8 = undefined;
    while (count < capacity) : (count += 1) {
        if (!std.mem.eql(u8, code[count * texture_bytes.len ..][0..texture_bytes.len], &texture_bytes)) break;
        const next = phase +% stride;
        const first_index = (phase & 0xff00) | (phase >> 24);
        const next_index = (next & 0xff00) | (next >> 24);
        if (first_index >= source.len or next_index >= source.len) break;
        second = source[next_index];
        packed_color = @as(u16, source[first_index]) | (@as(u16, second) << 8);
        bus.storeMappedVram(u16, destination + count * 2, output[count * 2 ..][0..2], packed_color);
        phase = next +% stride;
    }
    if (count == 0) return .{};
    cpu.registers[5] = destination + count * 2;
    cpu.registers[7] = second;
    cpu.registers[8] = phase;
    cpu.registers[10] = packed_color;
    cpu.internal_cycles += count * 2;
    if (region == 3) bus.iwram_data_cycles += count * 2;
    cpu.instruction_address = pc + count * @as(u32, texture_bytes.len);
    queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    return .{ .steps = count * texture_words.len, .cycles = count * period };
}

const masked_texture = [_]u32{
    0xe28a_a002, 0xe080_0001, // Advance the destination and phase on the backedge.
    0xe008_5120, 0xe185_5c20, 0xe7db_5005, // Read the first indexed texel.
    0xe080_0001,
    0xe008_6120, 0xe186_6c20, 0xe7db_6006, // Read the second indexed texel.
    0xe355_0000, 0x0a00_0029, 0xe356_0000,
    0x0a00_0012, 0xe185_5406, 0xe1ca_50b0,
    0xe25c_c002, 0xcaff_ffee,
};
const texture_low = [_]u32{
    0xe1da_60b0, 0xe206_6cff, 0xe185_5006, 0xe1ca_50b0, 0xe25c_c002, 0xcaff_ffd9,
};
const texture_high = [_]u32{
    0xe356_0000, 0x0aff_ffd7, 0xe1da_50b0, 0xe205_50ff, 0xe185_5406, 0xe1ca_50b0,
    0xe25c_c002, 0xcaff_ffc2,
};
const texture_low_offset = 0x80;
const texture_high_offset = 0xd4;
const masked_texture_bytes = encodeWords(&masked_texture);
const texture_low_bytes = encodeWords(&texture_low);
const texture_high_bytes = encodeWords(&texture_high);

fn encodeWords(comptime words: []const u32) [words.len * 4]u8 {
    var bytes: [words.len * 4]u8 = undefined;
    for (words, 0..) |word, index| std.mem.writeInt(u32, bytes[4 * index ..][0..4], word, .little);
    return bytes;
}

pub const masked_texture_entries = [_]u32{ masked_texture[0], masked_texture[2] };

pub inline fn startsMaskedTexture(queue: [2]u32) bool {
    return (queue[0] == masked_texture[0] and queue[1] == masked_texture[1]) or
        (queue[0] == masked_texture[2] and queue[1] == masked_texture[3]);
}

/// Retire fixed-point texture pairs with transparent texels preserving VRAM.
pub noinline fn drawMaskedTexture(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active or bus.observed_read != null) return .{};
    var has_prefix = queue[0] == masked_texture[0];
    const start = cpu.instruction_address -% @as(u32, if (has_prefix) 0 else 8);
    const code = bus.iwram[start % bus.iwram.len ..];
    if (start >> 24 != 3 or code.len < texture_high_offset + texture_high_bytes.len + 8) return .{};
    if (!std.mem.eql(u8, code[0..masked_texture_bytes.len], &masked_texture_bytes) or
        !std.mem.eql(u8, code[texture_low_offset..][0..texture_low_bytes.len], &texture_low_bytes) or
        !std.mem.eql(u8, code[texture_high_offset..][0..texture_high_bytes.len], &texture_high_bytes)) return .{};

    const base = cpu.registers[11];
    const rom_end = @min(bus.rom.len, 0x0200_0000);
    const offset = base -% Bus.rom_base;
    if (offset < 0x100 or offset >= rom_end) return .{};
    const source = bus.rom[offset..rom_end];
    const destination = cpu.registers[10] +% @as(u32, if (has_prefix) 2 else 0);
    const remaining: i32 = @bitCast(cpu.registers[12]);
    if (destination >> 24 != 6 or destination & 1 != 0 or remaining <= 0) return .{};
    const count = @min(64, (@as(u32, @intCast(remaining)) + 1) / 2);
    if ((destination +% (count - 1) * 2) >> 24 != 6) return .{};
    const output = bus.ramTransferSpan(u16, destination, count) orelse return .{};

    const read: u64 = timing.gamePakAccessCycles(u8, .nonsequential, bus.waitcnt, 0);
    const stride = cpu.registers[1];
    const mask = cpu.registers[8];
    var phase = cpu.registers[0];
    var pixels_left = remaining;
    var result: Cpu.InstructionRun = .{};
    var internal: u64 = 0;
    var result_color: u16 = undefined;
    var second_color: u16 = undefined;
    var last_address = destination;
    var exit = start;
    for (0..count) |pair| {
        const first_phase = phase +% (if (has_prefix) stride else 0);
        const second_phase = first_phase +% stride;
        const first_index = (mask & (first_phase >> 2)) | (first_phase >> 24);
        const second_index = (mask & (second_phase >> 2)) | (second_phase >> 24);
        if (first_index >= source.len or second_index >= source.len) break;
        const first = source[first_index];
        const second = source[second_index];
        const skip_store = first == 0 and second == 0;
        const masked_store = (first == 0) != (second == 0);
        const branch_taken = pixels_left > 2;
        const steps = @as(usize, if (masked_store) 19 else if (skip_store) 15 else 17) -
            @as(usize, if (has_prefix) 0 else 2);
        const refills = @as(u64, if (skip_store) 4 else if (masked_store) 2 else 0) +
            @as(u64, if (branch_taken) 2 else 0);
        const loads = @as(u64, if (masked_store) 3 else 2);
        const cycles = steps + refills + 2 * read + loads +
            @as(u64, if (masked_store) 2 else if (skip_store) 0 else 1);
        if (steps > limit - result.steps or cycles > budget - result.cycles) break;

        const bytes = output[2 * pair ..][0..2];
        last_address = destination + @as(u32, @intCast(pair)) * 2;
        result_color = @as(u16, first) | (@as(u16, second) << 8);
        second_color = second;
        if (masked_store) {
            if (first == 0) {
                result_color |= bytes[0];
            } else {
                second_color = @as(u16, bytes[1]) << 8;
                result_color |= second_color;
            }
        }
        if (!skip_store) bus.storeMappedVram(u16, last_address, bytes, result_color);
        phase = second_phase;
        pixels_left -= 2;
        result.steps += steps;
        result.cycles += cycles;
        internal += loads;

        if (!branch_taken) {
            const low_exit: u32 = texture_low_offset + texture_low_bytes.len;
            const high_exit: u32 = texture_high_offset + texture_high_bytes.len;
            exit = start + if (masked_store)
                (if (first == 0) high_exit else low_exit)
            else
                @as(u32, masked_texture_bytes.len);
            break;
        }
        has_prefix = true;
    }
    if (result.steps == 0) return result;
    cpu.registers[0] = phase;
    cpu.registers[5] = result_color;
    cpu.registers[6] = second_color;
    cpu.registers[10] = last_address;
    cpu.registers[12] = @bitCast(pixels_left);
    cpu.writeFlags(Cpu.addWithCarry(@as(u32, @intCast(pixels_left + 2)), ~@as(u32, 2), true).flags);
    cpu.internal_cycles += internal;
    cpu.instruction_address = exit;
    queue.* = .{ bus.iwramWord(exit), bus.iwramWord(exit + 4) };
    return result;
}

/// Retire whole rows of a fixed-point, solid-color VRAM span loop.
pub noinline fn rasterRows(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const pc = cpu.instruction_address;
    const code = bus.iwram[pc % bus.iwram.len ..];
    if (!startsRaster(queue.*) or code.len < raster_bytes.len + 8 or
        bus.matrix != null or bus.immediate_dma_at != null or bus.dma_active or bus.observed_read != null or
        !std.mem.eql(u8, code[0..raster_bytes.len], &raster_bytes)) return .{};

    const color = cpu.registers[7];
    var rows = cpu.registers[0];
    var left = cpu.registers[1];
    var right = cpu.registers[3];
    var row = cpu.registers[11];
    var address = cpu.registers[5];
    var scratch = cpu.registers[6];
    var first = cpu.registers[9];
    var internal: u64 = 0;
    var result: Cpu.InstructionRun = .{};
    for (0..@min(128, rows)) |_| {
        const start: i32 = @as(i32, @bitCast(left)) >> 16;
        const width = (@as(i32, @bitCast(right)) >> 16) - start;
        const loop_cycles: u64 = if (rows == 1) 0 else 2;
        if (width <= 0) {
            const steps = 8;
            const cycles = steps + 2 + loop_cycles;
            if (steps > limit - result.steps or cycles > budget - result.cycles) break;
            address = @bitCast(start);
            scratch = @bitCast(width);
            result.steps += steps;
            result.cycles += cycles;
        } else {
            const pixel = row +% @as(u32, @bitCast(start));
            if (pixel >> 24 != 6) break;
            const leading = pixel & 1;
            const rest: u32 = @as(u32, @intCast(width)) - leading;
            const pairs = rest / 2;
            const trailing = rest & 1;
            if (pairs > 120) break;
            const edges = leading + trailing;
            const steps = 15 + pairs + 4 * edges;
            const cycles: u64 = steps + pairs + 3 * edges + (2 - 2 * leading) + 2 +
                (2 - 2 * trailing) + loop_cycles;
            if (steps > limit - result.steps or cycles > budget - result.cycles) break;
            const aligned = pixel - leading;
            const output = bus.ramTransferSpan(u16, aligned, pairs + edges) orelse break;
            if (leading != 0) {
                first = @as(u32, output[0]) | (color << 8);
                bus.storeMappedVram(u16, aligned, output[0..2], @truncate(first));
            }
            const fill_begin = leading * 2;
            const end = (leading + pairs) * 2;
            for (0..pairs) |i| {
                const byte = fill_begin + i * 2;
                bus.storeMappedVram(u16, aligned + @as(u32, @intCast(byte)), output[byte..][0..2], @truncate(color));
            }
            address = aligned + end;
            scratch = @as(u32, 119) -% pairs;
            if (trailing != 0) {
                scratch = (@as(u32, output[end + 1]) << 8) | (color >> 8);
                bus.storeMappedVram(u16, address, output[end..][0..2], @truncate(scratch));
            }
            internal += edges;
            result.steps += steps;
            result.cycles += cycles;
        }
        left +%= cpu.registers[2];
        right +%= cpu.registers[4];
        row +%= 240;
        rows -= 1;
    }
    if (result.steps == 0) return .{};
    cpu.registers[0] = rows;
    cpu.registers[1] = left;
    cpu.registers[3] = right;
    cpu.registers[5] = address;
    cpu.registers[6] = scratch;
    cpu.registers[9] = first;
    cpu.registers[11] = row;
    cpu.writeFlags(Cpu.addWithCarry(rows + 1, ~@as(u32, 1), true).flags);
    cpu.internal_cycles += internal;
    if (rows == 0) {
        cpu.instruction_address = pc + @as(u32, raster_bytes.len);
        queue.* = .{ bus.iwramWord(cpu.instruction_address), bus.iwramWord(cpu.instruction_address + 4) };
    }
    return result;
}

/// Retire consecutive, unconditional STRH instructions with post-increment by two.
pub noinline fn fill(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    if (bus.matrix != null or bus.dma_active or bus.immediate_dma_at != null) return .{};
    const word = queue[0];
    const base: u4 = @truncate(word >> 16);
    const source: u4 = @truncate(word >> 12);
    if (base == source or base == 15 or source == 15) return .{};
    const address = cpu.readRegister(base);
    if (address >> 24 != 6 or address & 1 != 0) return .{};

    const pc = cpu.instruction_address;
    const code = bus.iwram[pc % bus.iwram.len ..];
    const max_fill = 128;
    const cycles_per_store = 2;
    const capacity = @min(max_fill, limit, budget / cycles_per_store, (code.len -| 8) / 4);
    var count: u32 = 0;
    while (count < capacity) : (count += 1) {
        if (std.mem.readInt(u32, code[count * 4 ..][0..4], .little) != word) break;
    }
    if (count < 2) return .{};
    const output = bus.ramTransferSpan(u16, address, count) orelse return .{};
    const value: u16 = @truncate(cpu.readRegister(source));
    const samples: [max_fill]u16 = @splat(std.mem.nativeToLittle(u16, value));
    bus.copyMappedVram(u16, address, output, std.mem.sliceAsBytes(samples[0..count]));
    cpu.writeGeneralRegister(base, address + count * 2);
    cpu.instruction_address = pc + count * 4;
    queue.* = .{
        bus.iwramWord(cpu.instruction_address),
        bus.iwramWord(cpu.instruction_address + 4),
    };
    return .{ .steps = count, .cycles = cycles_per_store * count };
}

test "An indexed ARM jump batches VRAM stores across the background boundary" {
    const Machine = @import("machine.zig");
    var machine: Machine = undefined;
    machine.initCartridge(&.{});
    const bus = &machine.bus;
    const pc = Bus.iwram_base + 0x200;
    bus.writeData(u32, pc, 0xe08f_f106); // ADD pc, pc, r6, LSL #2.
    for (0..20) |index| {
        bus.writeData(u32, pc + 8 + @as(u32, @intCast(4 * index)), 0xe0c5_70b2);
    }
    const destination = Bus.vram_base + 0xfff0;
    bus.writeData(u16, destination + 2, 0x527a); // An unchanged halfword.
    machine.cpu.instruction_address = pc;
    machine.cpu.cpsr = 0x1f;
    machine.cpu.registers[5] = destination;
    machine.cpu.registers[6] = 2;
    machine.cpu.registers[7] = 0x527a;
    machine.cpu.refillArmPipeline(bus);

    var reference = machine;
    const steps = 13;
    for (0..steps) |_| try reference.stepTimed();
    const budget = reference.elapsed_cycles;
    const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
    try std.testing.expectEqual(steps, run.steps);
    try std.testing.expectEqual(budget, run.cycles);
    bus.advanceWithinDisplayInterval(run.cycles);
    try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
    try std.testing.expectEqualDeep(reference.bus, machine.bus);
}

test "solid raster spans preserve odd edges and retire empty and terminal rows" {
    const Machine = @import("machine.zig");
    const cases = [_]struct { row: u32, stack: ?u32, bitmap: bool = false }{
        .{ .row = Bus.vram_base + 0xffee, .stack = null, .bitmap = true },
        .{ .row = Bus.vram_base + 0xffef, .stack = Bus.ewram_base + 0x100 },
        .{ .row = Bus.vram_base + 0xffee, .stack = Bus.iwram_base + 0x800 },
    };
    for (cases) |case| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x200;
        const start = if (case.stack != null) pc + 16 else pc + 4;
        if (case.stack) |stack| {
            bus.writeData(u32, pc, 0xeb00_0001); // BL to the stack save before the raster loop.
            bus.writeData(u32, pc + 12, 0xe58d_e048);
            machine.cpu.registers[Cpu.stack_pointer] = stack;
        } else {
            bus.writeData(u32, pc, 0xeaff_ffff); // Branch to the next instruction, entering the raster loop mid-batch.
        }
        if (case.bitmap) bus.writeData(u16, Bus.dispcnt_address, 4);
        @memcpy(bus.iwram[start % bus.iwram.len ..][0..raster_bytes.len], &raster_bytes);
        @memset(bus.vram[0xffe0..0x10300], 0x2e);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[0..5].* = .{ 4, 1 << 16, 2 << 16, 7 << 16, 0 };
        machine.cpu.registers[7] = 0x0012_ab89;
        machine.cpu.registers[11] = case.row;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const end = start + @as(u32, raster_bytes.len);
        var steps: usize = 0;
        while (reference.cpu.instruction_address != end and steps < 128) : (steps += 1)
            try reference.stepTimed();
        try std.testing.expectEqual(end, reference.cpu.instruction_address);
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(budget, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "ARM byte texture spans match scalar reads, writes and branch timing" {
    const Machine = @import("machine.zig");
    for ([_]usize{ 3, 5 }) |count| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        @memcpy(bus.iwram[0x100..][0..byte_texture_code.len], &byte_texture_code);
        for (bus.ewram[0x300..0x400], 0..) |*byte, i| byte.* = @truncate(i * 23);
        machine.cpu.instruction_address = pc;
        machine.cpu.cpsr = 0x1f;
        machine.cpu.registers[0..6].* = .{ Bus.ewram_base + 0x500, 0xffff_fffe, 4096, Bus.ewram_base + 0x300, 4, 4096 };
        machine.cpu.registers[7] = 3;
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        const steps = count * byte_texture.len;
        for (0..steps) |_| try reference.stepTimed();
        const elapsed = reference.elapsed_cycles;
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, elapsed + 2, false);
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(elapsed, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

test "ARM byte texture spans preserve zero texels, flags and branch timing" {
    const Machine = @import("machine.zig");
    for ([_]usize{ 3, 5 }) |count| {
        var machine: Machine = undefined;
        machine.initCartridge(&.{});
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        const source = Bus.ewram_base + 0x300;
        const output = Bus.ewram_base + 0x500;
        @memcpy(bus.iwram[0x100..][0..transparent_byte_texture_code.len], &transparent_byte_texture_code);
        for (bus.ewram[0x300..0x400], 0..) |*byte, i| byte.* = @truncate(i * 23);
        bus.ewram[0x300 + 34] = 0;
        @memset(bus.ewram[0x4ff..0x504], 0x46);
        machine.cpu.instruction_address = pc;
        machine.cpu.cpsr = 0x1f;
        machine.cpu.registers[0..7].* = .{ output, 0xffff_fffe, 4096, source, 4, 3, 4096 };
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        const steps = count * transparent_byte_texture.len;
        for (0..steps) |_| try reference.stepTimed();
        const elapsed = reference.elapsed_cycles;
        const run = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, elapsed + 3 + 2, false);
        try std.testing.expectEqual(steps, run.steps);
        try std.testing.expectEqual(elapsed, run.cycles);
        bus.advanceWithinDisplayInterval(run.cycles);
        try std.testing.expectEqual(@as(u8, 0x46), bus.ewram[0x500]);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}

test "fixed-point texture pairs match timed cartridge and work RAM reads" {
    const Machine = @import("machine.zig");
    var rom: [512]u8 = undefined;
    for (&rom, 0..) |*byte, index| byte.* = @truncate(index * 3 + 19);
    for ([_]u32{ Bus.rom_base, Bus.ewram_base }) |source| {
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const pc = Bus.iwram_base + 0x100;
        @memcpy(bus.ewram[0..rom.len], &rom);
        bus.writeData(u32, pc, 0xe08f_f106); // Branch into the first texture pair.
        for (0..3) |index| {
            @memcpy(bus.iwram[0x108 + index * texture_bytes.len ..][0..texture_bytes.len], &texture_bytes);
        }
        bus.writeData(u16, Bus.waitcnt_address, 0x4317);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc;
        machine.cpu.registers[5] = Bus.vram_base + 0xfffc;
        machine.cpu.registers[8] = 0x0300_0100;
        machine.cpu.registers[9] = 0x0100_0000;
        machine.cpu.registers[Cpu.link_register] = source;
        machine.cpu.refillArmPipeline(bus);
        var reference = machine;
        const steps = 1 + texture_words.len * 3;
        for (0..steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles - machine.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), steps, budget, false);
        try std.testing.expectEqual(steps, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

test "masked texture pairs preserve transparent bytes and both branch exits" {
    const Machine = @import("machine.zig");
    const Fixture = struct {
        texels: [4]u8,
        pixels: u32,
        skip_prefix: bool = false,
        steps: usize,
    };
    for ([_]Fixture{
        .{ .texels = .{ 12, 34, 56, 78 }, .pixels = 4, .skip_prefix = true, .steps = 32 },
        .{ .texels = .{ 12, 0, 56, 78 }, .pixels = 2, .steps = 19 },
        .{ .texels = .{ 0, 34, 0, 0 }, .pixels = 3, .steps = 34 },
        .{ .texels = .{ 0, 0, 56, 78 }, .pixels = 2, .steps = 15 },
        .{ .texels = .{ 12, 34, 56, 78 }, .pixels = 4, .steps = 17 },
    }) |fixture| {
        var rom: [0x200]u8 = @splat(0);
        rom[0x140..0x144].* = fixture.texels;
        var machine: Machine = undefined;
        machine.initCartridge(&rom);
        const bus = &machine.bus;
        const start_offset = 0x100;
        const pc = Bus.iwram_base + start_offset;
        const code = bus.iwram[start_offset..];
        @memcpy(code[0..masked_texture_bytes.len], &masked_texture_bytes);
        @memcpy(code[texture_low_offset..][0..texture_low_bytes.len], &texture_low_bytes);
        @memcpy(code[texture_high_offset..][0..texture_high_bytes.len], &texture_high_bytes);
        const destination = Bus.vram_base + 0x100;
        bus.writeData(u32, destination, 0x7030_6020);
        machine.cpu.cpsr = 0x1f;
        machine.cpu.instruction_address = pc + @as(u32, if (fixture.skip_prefix) 8 else 0);
        machine.cpu.registers[0] = if (fixture.skip_prefix) 0x100 else 0xff00_0100;
        machine.cpu.registers[1] = 0x0100_0000;
        machine.cpu.registers[8] = 0x0fc0;
        machine.cpu.registers[10] = if (fixture.skip_prefix) destination else destination - 2;
        machine.cpu.registers[11] = Bus.rom_base + 0x100;
        machine.cpu.registers[12] = fixture.pixels;
        machine.cpu.refillArmPipeline(bus);

        var reference = machine;
        for (0..fixture.steps) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const span = machine.cpu.runMappedArm(bus, bus.codeMapping(.iwram), fixture.steps, budget, false);
        try std.testing.expectEqual(fixture.steps, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, machine.cpu);
        try std.testing.expectEqualDeep(reference.bus, machine.bus);
    }
}

pub noinline fn copy(
    cpu: *Cpu,
    bus: *Bus,
    queue: *[2]u32,
    limit: usize,
    budget: u64,
) Cpu.InstructionRun {
    const source = cpu.registers[0];
    const destination = cpu.registers[1];
    if (source >> 24 != 6 or destination >> 24 != 6 or destination & 3 != 0 or
        cpu.mode() == .fiq or
        bus.matrix != null or bus.observed_read != null or bus.immediate_dma_at != null or
        bus.dma_active) return .{};
    const pc = cpu.instruction_address;
    const offset = pc % bus.iwram.len;
    const code = bus.iwram[offset..];
    const count_bytes = queue[1] == subtract;
    const remaining = cpu.registers[2];
    if (count_bytes and remaining == 0) return .{};
    const byte_count: u32 = if (count_bytes) @min(remaining, 4) else 4;
    const partial = byte_count < 4;
    const steps: usize = if (count_bytes) byte_count * 6 - 3 else straight.len;
    const instructions: []const u32 = if (count_bytes) counted[0..steps] else &straight;
    const size = steps * 4;
    if (code.len < size + 8 or limit < steps) return .{};
    if (!matches(code, instructions)) return .{};

    const threshold = cpu.registers[9];
    const partial_stores: u64 = if (count_bytes)
        byte_count - @max(1, @min(byte_count, threshold))
    else
        0;
    // A partial word takes a two-fetch branch instead of the final two-beat store.
    const period = steps + 2 + 2 * byte_count + partial_stores * 2;
    if (budget < period) return .{};
    const exit = if (partial)
        @import("arm.zig").armBranchTarget(
            pc + @as(u32, @intCast(size - 4)),
            instructions[steps - 1],
        )
    else
        0;
    if (partial and (exit >> 24 != 3 or (exit + 4) >> 24 != 3)) return .{};
    var count: u32 = 1;
    if (!count_bytes) {
        const capacity = @min(4, limit / steps, budget / period, (code.len - 8) / size);
        while (count < capacity) : (count += 1) {
            if (!matches(code[count * size ..], instructions)) break;
        }
    }

    const input = bus.ramTransferSpan(u8, source, count * byte_count) orelse return .{};
    const output = bus.ramTransferSpan(u32, destination, count) orelse return .{};
    if (count_bytes) {
        // Intermediate stores can feed subsequent source bytes in an overlapping copy.
        const from = @intFromPtr(input.ptr);
        const to = @intFromPtr(output.ptr);
        if (partial_stores != 0 and from < to + 4 and to < from + byte_count) return .{};
    }

    var word: u32 = undefined;
    for (0..count) |index| {
        const address = destination + @as(u32, @intCast(index * 4));
        const bytes = output[index * 4 ..][0..4];
        const samples = input[index * byte_count ..];
        word = switch (byte_count) {
            1 => samples[0],
            2 => std.mem.readInt(u16, samples[0..2], .little),
            3 => std.mem.readInt(u24, samples[0..3], .little),
            4 => std.mem.readInt(u32, samples[0..4], .little),
            else => unreachable,
        };
        if (count_bytes) {
            if (byte_count > 1 and threshold <= 1) {
                bus.storeMappedVram(u32, address, bytes, word & 0xff);
            }
            if (byte_count > 2 and threshold <= 2) {
                bus.storeMappedVram(u32, address, bytes, word & 0xffff);
            }
            if (!partial and threshold <= 3) {
                bus.storeMappedVram(u32, address, bytes, word & 0xff_ffff);
            }
        }
        if (!partial) bus.storeMappedVram(u32, address, bytes, word);
    }
    if (count_bytes) {
        const before = remaining - (byte_count - 1);
        const last = Cpu.addWithCarry(before, ~@as(u32, 1), true);
        cpu.registers[2] = last.value;
        cpu.writeFlags(last.flags);
    }
    cpu.registers[0] = source + count * byte_count;
    if (!partial) cpu.registers[1] = destination + count * 4;
    if (byte_count != 1) cpu.registers[3] = word >> @intCast((byte_count - 1) * 8);
    cpu.registers[8] = word;
    cpu.instruction_address = if (partial) exit else pc + @as(u32, @intCast(count * size));
    queue.* = .{
        bus.iwramWord(cpu.instruction_address),
        bus.iwramWord(cpu.instruction_address + 4),
    };
    cpu.internal_cycles += count * byte_count;
    return .{ .steps = count * steps, .cycles = count * period };
}

fn matches(code: []const u8, instructions: []const u32) bool {
    for (instructions, 0..) |word, i| {
        if (std.mem.readInt(u32, code[i * 4 ..][0..4], .little) != word) return false;
    }
    return true;
}

test "ARM byte packing preserves ordered VRAM stores and flags" {
    const Machine = @import("machine.zig");
    for (0..5) |bytes| {
        const with_count = bytes != 0;
        var initial: Machine = undefined;
        initial.initCartridge(&.{});
        const bus = &initial.bus;
        const pc = Bus.iwram_base + 0x500;
        const input = Bus.vram_base + 1;
        const destination = Bus.vram_base + if (with_count) @as(u32, 32) else 4;
        for (0..16) |i| {
            const address = Bus.vram_base + @as(u32, @intCast(i * 2));
            bus.writeData(u16, address, @intCast(0x101 * i));
        }
        const pattern: []const u32 = if (with_count) &counted else &straight;
        const groups: usize = if (with_count) 1 else 4;
        for (0..groups) |group| {
            for (pattern, 0..) |word, i| {
                bus.writeData(u32, pc + @as(u32, @intCast((group * pattern.len + i) * 4)), word);
            }
        }
        initial.cpu.instruction_address = pc;
        initial.cpu.registers[0] = input;
        initial.cpu.registers[1] = destination;
        initial.cpu.registers[2] = @intCast(bytes);
        initial.cpu.registers[9] = 2;
        initial.cpu.refillArmPipeline(bus);
        var reference = initial;
        const limit = if (with_count) bytes * 6 - 3 else groups * pattern.len;
        for (0..limit) |_| try reference.stepTimed();
        const budget = reference.elapsed_cycles;
        const span = initial.cpu.runMappedArm(bus, bus.codeMapping(.iwram), limit, budget, false);
        try std.testing.expectEqual(limit, span.steps);
        try std.testing.expectEqual(budget, span.cycles);
        bus.advanceWithinDisplayInterval(span.cycles);
        try std.testing.expectEqualDeep(reference.cpu, initial.cpu);
        try std.testing.expectEqualDeep(reference.bus, bus.*);
    }
}
