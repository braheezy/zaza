//! Bus accesses of a CPU instruction interrupted by a frame-spanning DMA.
//! Reexecute the instruction from its original registers after the grant,
//! reusing completed reads and skipping writes already committed to the bus.
const Bus = @import("bus.zig");
const Access = @import("timing.zig").Access;

pub const Kind = enum { arm, thumb, irq };
const Operation = enum { fetch16, fetch32, read8, read16, read32, write8, write16, write32 };
const Entry = struct {
    operation: Operation = .fetch16,
    address: u32 = 0,
    value: u32 = 0,
};

pub const Replay = struct {
    kind: Kind,
    // A register-list load can perform 16 data reads and three fetches.
    entries: [20]Entry = @splat(.{}),
    count: u8 = 0,

    pub fn valid(self: Replay) bool {
        return self.count <= self.entries.len;
    }
};

pub const Cursor = struct {
    bus: *Bus,
    replay: *Replay,
    index: u8 = 0,
    paused: bool = false,
    invalid: bool = false,

    fn previous(self: *Cursor, operation: Operation, address: u32) ?Entry {
        if (self.index == self.replay.count) return null;
        const entry = self.replay.entries[self.index];
        self.index += 1;
        if (entry.operation != operation or entry.address != address) self.invalid = true;
        return entry;
    }

    fn ready(self: *Cursor) bool {
        if (self.paused or self.invalid) return false;
        const before = self.bus.bus_cycles;
        self.bus.arbitrateDma();
        if (self.bus.dma_grant != null or (self.bus.bus_cycles != before and self.bus.bus_cycles >= self.bus.dma_stop_at)) {
            self.paused = true;
            return false;
        }
        return true;
    }

    fn record(self: *Cursor, operation: Operation, address: u32, value: u32) void {
        if (self.replay.count == self.replay.entries.len) {
            self.invalid = true;
            return;
        }
        self.replay.entries[self.replay.count] = .{ .operation = operation, .address = address, .value = value };
        self.replay.count += 1;
        self.index += 1;
    }

    pub fn fetch16(self: *Cursor, address: u32, access: Access) u16 {
        if (self.previous(.fetch16, address)) |entry| return @truncate(entry.value);
        if (!self.ready()) return 0;
        const value = self.bus.fetch16(address, access);
        self.record(.fetch16, address, value);
        return value;
    }

    pub fn fetch32(self: *Cursor, address: u32, access: Access) u32 {
        if (self.previous(.fetch32, address)) |entry| return entry.value;
        if (!self.ready()) return 0;
        const value = self.bus.fetch32(address, access);
        self.record(.fetch32, address, value);
        return value;
    }

    pub fn readData(self: *Cursor, comptime T: type, address: u32) T {
        const operation: Operation = switch (T) {
            u8 => .read8,
            u16 => .read16,
            u32 => .read32,
            else => unreachable,
        };
        if (self.previous(operation, address)) |entry| return @truncate(entry.value);
        if (!self.ready()) return 0;
        const value = self.bus.readData(T, address);
        self.record(operation, address, value);
        return value;
    }

    pub fn writeData(self: *Cursor, comptime T: type, address: u32, value: T) void {
        const operation: Operation = switch (T) {
            u8 => .write8,
            u16 => .write16,
            u32 => .write32,
            else => unreachable,
        };
        if (self.previous(operation, address)) |entry| {
            if (entry.value != value) self.invalid = true;
            return;
        }
        if (!self.ready()) return;
        self.bus.writeData(T, address, value);
        self.record(operation, address, value);
    }
};
