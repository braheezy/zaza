//! Records work RAM dependencies and writes while the ordinary CPU executes an IRQ prefix.
const std = @import("std");
const Bus = @import("bus.zig");
const Access = @import("timing.zig").Access;

const Word = struct {
    address: u32,
    value: u32,
    mask: u32,
    step: u8,
};

const AccessLog = struct {
    address: u32,
    mask: u32,
    value: u32,
    write: bool,
    step: u8,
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
                if (word.address != op.address) continue;
                if (op.write) {
                    word.value = (word.value & ~mask) | (op.value & mask);
                    word.mask |= mask;
                    mask = 0;
                } else mask &= ~word.mask;
                break;
            }
            if (mask == 0) continue;
            const word: Word = .{ .address = op.address, .mask = mask, .value = op.value & mask, .step = op.step };
            if (op.write) {
                if (self.writes == self.outputs.len) return false;
                self.outputs[self.writes] = word;
                self.writes += 1;
            } else {
                for (self.inputs[0..self.reads]) |*input| {
                    if (input.address != op.address) continue;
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

    /// Return the first instruction whose live memory dependency changed.
    pub fn mismatch(self: *const Effects, bus: *Bus) ?u8 {
        for (self.inputs[0..self.reads]) |word| {
            const bytes = bus.workRamBytes(u32, word.address).?;
            if (std.mem.readInt(u32, bytes, .little) & word.mask != word.value) return word.step;
        }
        return null;
    }

    pub fn apply(self: *const Effects, bus: *Bus) void {
        for (self.outputs[0..self.writes]) |word| {
            const bytes = bus.workRamBytes(u32, word.address).?;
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
                .address = (region << 24) | ((aligned & ~@as(u32, 3)) % @as(u32, @intCast(size))),
                .mask = @as(u32, std.math.maxInt(T)) << shift,
                .value = @as(u32, value) << shift,
                .write = write,
                .step = self.step,
            };
            self.len += 1;
            return;
        }
        if (!write and aligned < Bus.bios_size_bytes) return;
        if (!write and region >= 8 and region <= 12 and (aligned & 0x1ffffff) + @sizeOf(T) <= self.bus.rom.len and !self.bus.gpioRegister(aligned)) return;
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
    }

    pub fn transferRegisterWords(self: *Recorder, address: u32, words: []u32, load: bool) bool {
        if (!self.bus.transferRegisterWords(address, words, load)) return false;
        for (words, 0..) |value, i| self.observe(u32, address +% @as(u32, @intCast(i * 4)), value, !load, false);
        return true;
    }
};
