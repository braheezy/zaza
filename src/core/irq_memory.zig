//! Records work RAM dependencies and writes while the ordinary CPU executes an IRQ prefix.
const std = @import("std");
const Bus = @import("bus.zig");
const Access = @import("timing.zig").Access;

/// A recorded location is relative to the current Bus, so copies and restores can reuse it.
pub inline fn wordBytes(bus: *Bus, offset: u32) *[4]u8 {
    return std.mem.asBytes(bus)[offset..][0..4];
}

const Word = struct {
    offset: u32,
    value: u32,
    mask: u32,
    step: u8,
};

pub const AccessLog = struct {
    offset: u32,
    mask: u32,
    value: u32,
    write: bool,
    step: u8,
};

/// A recorded prefix's final IWRAM lane values come from the last address that
/// drove each lane. Read them after applying live parameter and memory effects.
pub const IwramLanes = struct {
    pub const Lane = struct { offset: u32, step: u8 };
    lanes: [4]?Lane = @splat(null),

    pub fn fromLog(log: []const AccessLog) IwramLanes {
        var lanes: IwramLanes = .{};
        const base = @offsetOf(Bus, "iwram");
        for (log) |op| {
            if (op.offset < base or op.offset >= base + @sizeOf(@FieldType(Bus, "iwram"))) continue;
            for (&lanes.lanes, 0..) |*lane, i| {
                if (op.mask & (@as(u32, 0xff) << @as(u5, @intCast(8 * i))) != 0) lane.* = .{ .offset = op.offset, .step = op.step };
            }
        }
        return lanes;
    }

    pub fn apply(self: IwramLanes, bus: *Bus) void {
        for (self.lanes, 0..) |lane, i| {
            if (lane) |source| bus.noteIwramAccess(u8, @intCast(i), wordBytes(bus, source.offset)[i]);
        }
    }

    /// Drop accesses before the recorded interval and preserve the other lanes.
    pub fn since(self: IwramLanes, start: u8) IwramLanes {
        var result = self;
        for (&result.lanes) |*lane| {
            if (lane.*) |source| if (source.step < start) {
                lane.* = null;
            };
        }
        return result;
    }
};

pub const Effects = struct {
    inputs: [96]Word = undefined,
    outputs: [64]Word = undefined,
    reads: usize = 0,
    writes: usize = 0,

    /// Drop reads supplied by earlier writes and merge byte lanes at the same address.
    pub fn compile(self: *Effects, log: []const AccessLog) bool {
        self.reads = 0;
        self.writes = 0;
        for (log) |op| {
            var mask = op.mask;
            for (self.outputs[0..self.writes]) |*word| {
                if (word.offset != op.offset) continue;
                if (op.write) {
                    word.value = (word.value & ~mask) | (op.value & mask);
                    word.mask |= mask;
                    mask = 0;
                } else mask &= ~word.mask;
                break;
            }
            if (mask == 0) continue;
            const word: Word = .{ .offset = op.offset, .mask = mask, .value = op.value & mask, .step = op.step };
            if (op.write) {
                if (self.writes == self.outputs.len) return false;
                self.outputs[self.writes] = word;
                self.writes += 1;
            } else {
                for (self.inputs[0..self.reads]) |*input| {
                    if (input.offset != op.offset) continue;
                    input.value |= word.value;
                    input.mask |= mask;
                    break;
                } else {
                    if (self.reads == self.inputs.len) return false;
                    self.inputs[self.reads] = word;
                    self.reads += 1;
                }
            }
        }
        return true;
    }

    /// The live update supplies both the dependency and the write for this isolated word.
    pub fn removeUpdatedWord(self: *Effects, offset: u32) void {
        removeWord(&self.inputs, &self.reads, offset);
        removeWord(&self.outputs, &self.writes, offset);
    }

    fn removeWord(words: []Word, len: *usize, offset: u32) void {
        for (words[0..len.*], 0..) |word, i| {
            if (word.offset != offset) continue;
            len.* -= 1;
            std.mem.copyForwards(Word, words[i..len.*], words[i + 1 .. len.* + 1]);
            return;
        }
        unreachable; // The recorded full-word read and write both survived compilation.
    }

    /// Return the first instruction whose live memory dependency changed.
    pub fn mismatch(self: *const Effects, bus: *Bus) ?u8 {
        for (self.inputs[0..self.reads]) |word| {
            const bytes = wordBytes(bus, word.offset);
            if (std.mem.readInt(u32, bytes, .little) & word.mask != word.value) return word.step;
        }
        return null;
    }

    pub fn apply(self: *const Effects, bus: *Bus) void {
        for (self.outputs[0..self.writes]) |word| {
            const bytes = wordBytes(bus, word.offset);
            const preserved = if (word.mask == 0xffffffff) 0 else std.mem.readInt(u32, bytes, .little) & ~word.mask;
            std.mem.writeInt(u32, bytes, preserved | word.value, .little);
        }
    }
};

pub const Recorder = struct {
    bus: *Bus,
    log: [256]AccessLog = undefined,
    len: usize = 0,
    step: u8 = 0,
    eligible: bool = true,
    observe_display_status: bool = false,
    display_status: ?u16 = null,

    fn observe(self: *Recorder, comptime T: type, address: u32, value: T, write: bool, fetch: bool) void {
        const aligned = address & ~@as(u32, @sizeOf(T) - 1);
        const region = aligned >> 24;
        if (region == 2 or region == 3) {
            if (self.len == self.log.len) {
                self.eligible = false;
                return;
            }
            const size = if (region == 2) self.bus.ewram.len else self.bus.iwram.len;
            const shift: u5 = @intCast(8 * (aligned & 3));
            self.log[self.len] = .{
                .offset = @as(u32, if (region == 2) @offsetOf(Bus, "ewram") else @offsetOf(Bus, "iwram")) +
                    ((aligned & ~@as(u32, 3)) % @as(u32, @intCast(size))),
                .mask = @as(u32, std.math.maxInt(T)) << shift,
                .value = @as(u32, value) << shift,
                .write = write,
                .step = self.step,
            };
            self.len += 1;
            return;
        }
        if (!write and aligned < Bus.bios_size_bytes and !self.observe_display_status) return;
        if (!write and region >= 8 and region <= 12 and (aligned & 0x1ffffff) + @sizeOf(T) <= self.bus.rom.len and !self.bus.gpioRegister(aligned)) return;
        if (self.observe_display_status) {
            if (T == u16 and !write and !fetch and aligned == Bus.dispstat_address) {
                if (self.display_status == null or self.display_status == value) {
                    self.display_status = value;
                    return;
                }
            }
            self.eligible = false;
            return;
        }
        // Without a device event, IE, IF and IME depend only on their entry values
        // and on writes within the prefix. The cache guards and restores all three.
        const word = aligned & ~@as(u32, 3);
        if (!fetch and (word == Bus.ie_address or word == Bus.ime_address)) return;
        self.eligible = false;
    }

    pub fn fetch32(self: *Recorder, address: u32, access: Access) u32 {
        const value = self.bus.fetch32(address, access);
        self.observe(u32, address, value, false, true);
        return value;
    }

    pub fn fetch16(self: *Recorder, address: u32, access: Access) u16 {
        const value = self.bus.fetch16(address, access);
        self.observe(u16, address, value, false, true);
        return value;
    }

    pub fn fetchArmPair(self: *Recorder, address: u32) [2]u32 {
        const pair = self.bus.fetchArmPair(address);
        for (pair, 0..) |value, i| self.observe(u32, address +% @as(u32, @intCast(i * 4)), value, false, true);
        return pair;
    }

    pub fn fetchThumbPair(self: *Recorder, address: u32) [2]u32 {
        const pair = self.bus.fetchThumbPair(address);
        for (pair, 0..) |value, i| self.observe(u16, address +% @as(u32, @intCast(i * 2)), @truncate(value), false, true);
        return pair;
    }

    pub fn readData(self: *Recorder, comptime T: type, address: u32) T {
        const value = self.bus.readData(T, address);
        self.observe(T, address, value, false, false);
        return value;
    }

    pub fn writeData(self: *Recorder, comptime T: type, address: u32, value: T) void {
        self.observe(T, address, value, true, false);
        self.bus.writeData(T, address, value);
        // A replay must return to timed dispatch before a newly enabled IRQ arrives.
        if (self.bus.irq_assert_delay != 0) self.eligible = false;
    }

    pub fn transferRegisterWords(self: *Recorder, address: u32, words: []u32, load: bool) bool {
        if (!self.bus.transferRegisterWords(address, words, load)) return false;
        for (words, 0..) |value, i| self.observe(u32, address +% @as(u32, @intCast(i * 4)), value, !load, false);
        return true;
    }
};
