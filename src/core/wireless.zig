//! Local GBA Wireless Adapters. Every station has a separate serial clock.
//! Protocol and logic analyzer traces: gba-link-connection/docs/wireless_adapter.md
const std = @import("std");
const Emulator = @import("../lib.zig").Emulator;
const timing = @import("timing.zig");
const Network = @This();
const ready = 0x80000000;
const header: u32 = 0x99660000;
const never = std.math.maxInt(u64);

stations: [@import("link_cable.zig").capacity]Adapter = @splat(.{}),

const Packet = struct {
    bytes: [88]u8 = @splat(0),
    len: usize = 0,
    sizes: u32 = 0,

    fn append(self: *Packet, data: []const u8, shift: u5) void {
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
        self.sizes |= @as(u32, @intCast(data.len)) << shift;
    }
};

const Role = enum(u8) { idle, closed, hosting, scanning, connecting, connected };
const Adapter = struct {
    deadline: u64 = never,
    outgoing: u32 = 0,
    login: usize = 0,
    role: Role = .idle,
    config: u32 = 0,
    broadcast: [6]u32 = @splat(0),
    parent: ?usize = null,
    slot: u2 = 0,
    tx: Packet = .{},
    rx: Packet = .{},
    event: ?u8 = null,
    wait_deadline: u64 = never,
    phase: enum { command, parameters, ack, response, wait, event_ack } = .command,
    command: u8 = 0,
    count: usize = 0,
    cursor: usize = 0,
    words: [28]u32 = @splat(0),

    fn host(self: *const Adapter) bool {
        return self.role == .hosting or self.role == .closed;
    }

    fn push(self: *Adapter, value: u32) void {
        self.words[self.count] = value;
        self.count += 1;
    }

    fn reject(self: *Adapter, code: u32) void {
        self.command = 0x6e;
        self.count = 0;
        self.push(code);
    }

    fn signIn(self: *Adapter, word: u32) u32 {
        const key = [_]u16{ 0x494e, 0x494e, 0x494e, 0x544e, 0x544e, 0x4e45, 0x4e45, 0x4f44, 0x4f44, 0x8001 };
        const low: u16 = @truncate(word);
        if (low != key[self.login]) {
            self.login = if (low == key[0]) 1 else 0;
            return 0;
        }
        const n = self.login;
        self.login += 1;
        if (n == 0) return 0;
        return (@as(u32, low) << 16) | ~key[n - 1];
    }
};

// Station numbers provide stable, nonzero IDs within this local session.
fn id(i: usize) u32 {
    return @intCast(0x61f1 + i);
}

fn freeSlot(peers: []const Adapter, parent: usize) u8 {
    const server = &peers[parent];
    if (server.role != .hosting) return 0xff;
    var used: [4]bool = @splat(false);
    for (peers) |*peer| if (peer.parent == parent) {
        used[peer.slot] = true;
    };
    const capacity = 4 - ((server.config >> 16) & 3);
    for (used[0..capacity], 0..) |busy, i| if (!busy) return @intCast(i);
    return 0xff;
}

fn leave(peers: []Adapter, i: usize) void {
    for (peers) |*peer| if (peer.parent == i) {
        peer.parent = null;
        peer.role = .idle;
        peer.event = 0x29;
        peer.tx = .{};
        peer.rx = .{};
    };
    const a = &peers[i];
    a.role = .idle;
    a.parent = null;
    a.slot = 0;
    a.tx = .{};
    a.rx = .{};
    a.event = null;
}

fn slotShift(slot: u2) u5 {
    return 8 + 5 * @as(u5, slot);
}

// Clients stage one packet. A host transmission clocks both directions and
// collects client payloads in slot order without inter-word padding.
fn send(peers: []Adapter, i: usize, args: []const u32, retransmit: bool) void {
    const a = &peers[i];
    if (!a.host() and a.role != .connected) return a.reject(1);
    if (!retransmit) {
        if (args.len == 0) return a.reject(2);
        const shift = if (a.host()) 0 else slotShift(a.slot);
        const size = args[0] >> shift;
        if (size > (if (a.host()) @as(u32, 87) else 16) or args[0] != size << shift) return a.reject(2);
        if (args.len == 1 and size <= 4) {
            a.tx.len = size;
        } else {
            if ((size + 3) / 4 != args.len - 1) return a.reject(2);
            for (args[1..], 0..) |word, n| std.mem.writeInt(u32, a.tx.bytes[4 * n ..][0..4], word, .little);
            a.tx.len = size;
        }
        a.tx.sizes = args[0];
        @memset(a.tx.bytes[size..], 0);
    }
    if (!a.host()) return;
    var received: Packet = .{};
    for (0..4) |slot| {
        for (peers) |*peer| {
            if (peer.parent != i or peer.slot != slot or peer.role != .connected) continue;
            peer.rx = a.tx;
            peer.event = 0x28;
            received.append(peer.tx.bytes[0..peer.tx.len], slotShift(peer.slot));
            peer.tx = .{};
        }
    }
    if (received.len != 0) a.rx = received;
    a.event = 0x28;
}

fn execute(peers: []Adapter, i: usize) void {
    const a = &peers[i];
    const n = a.count;
    a.count = 0;
    a.cursor = 0;
    a.phase = .ack;
    if (n > a.words.len) return a.reject(2);
    const args = a.words[0..n];
    const expected: usize = switch (a.command) {
        0x16 => 6,
        0x17, 0x1f, 0x30 => 1,
        0x24, 0x25 => n,
        else => 0,
    };
    if (n != expected) return a.reject(2);
    switch (a.command) {
        0x10, 0x3d => {
            leave(peers, i);
            a.config = 0;
            a.broadcast = @splat(0);
        },
        0x11 => {
            var signal: u32 = 0;
            for (peers, 0..) |*p, j| {
                if (p.role == .connected and (p.parent == i or i == j))
                    signal |= @as(u32, 0xff) << (@as(u5, p.slot) * 8);
            }
            a.push(signal);
        },
        0x12 => a.push(8585495),
        0x13 => {
            const mask: u32 = if (a.role == .connected) @as(u32, 1) << a.slot else 0;
            const device = if (a.host() or a.role == .connected) id(i) else 0;
            a.push((@as(u32, @intFromEnum(a.role)) << 24) | (mask << 16) | device);
        },
        0x14, 0x1a, 0x1b => {
            if (a.command != 0x14 and a.role != .hosting) return a.reject(1);
            if (a.command == 0x14) a.push(freeSlot(peers, i));
            for (peers, 0..) |*p, j| {
                if (p.parent == i and p.role == .connected) a.push((@as(u32, p.slot) << 16) | id(j));
            }
            if (a.command == 0x1b) a.role = .closed;
        },
        0x15 => {
            for (a.broadcast) |word| a.push(word);
            a.push(a.config);
            if (a.host()) a.push(0x101);
        },
        0x16 => a.broadcast = args[0..6].*,
        0x17 => {
            if (args[0] >> 22 & 3 == 2) return a.reject(2);
            a.config = args[0];
        },
        0x19 => {
            if (!a.host()) leave(peers, i);
            a.role = .hosting;
        },
        0x1c => {
            leave(peers, i);
            a.role = .scanning;
        },
        0x1d, 0x1e => {
            if (a.role != .scanning) return a.reject(1);
            for (peers, 0..) |*p, j| {
                if (p.role != .hosting) continue;
                a.push(id(j) | (@as(u32, freeSlot(peers, j)) << 16));
                for (p.broadcast) |word| a.push(word);
            }
            if (a.command == 0x1e) a.role = .idle;
        },
        0x1f => {
            leave(peers, i);
            a.role = .connecting;
            for (peers, 0..) |_, j| {
                if (args[0] != id(j)) continue;
                const slot = freeSlot(peers, j);
                if (slot == 0xff) break;
                a.parent = j;
                a.slot = @intCast(slot);
                break;
            }
        },
        0x20, 0x21 => {
            if (a.role != .connecting) return a.reject(1);
            const ok = a.parent != null and peers[a.parent.?].role == .hosting;
            a.push(if (ok) id(i) | (@as(u32, a.slot) << 16) else 0x01000000);
            if (a.command == 0x21) {
                if (ok) a.role = .connected else leave(peers, i);
            }
        },
        0x24, 0x25, 0x37 => send(peers, i, args, a.command == 0x37),
        0x26 => {
            if (a.rx.len != 0) {
                a.push(a.rx.sizes);
                for (0..(a.rx.len + 3) / 4) |k| a.push(std.mem.readInt(u32, a.rx.bytes[4 * k ..][0..4], .little));
                a.rx = .{};
            }
            a.event = null;
        },
        0x27 => {},
        0x30 => {
            const mask = args[0];
            for (peers, 0..) |*peer, j| {
                if (peer.parent != null and (peer.parent == i or j == i) and mask & (@as(u32, 1) << peer.slot) != 0) {
                    leave(peers, j);
                    peer.event = 0x29;
                }
            }
        },
        else => a.reject(2),
    }
}

fn exchange(peers: []Adapter, i: usize, word: u32, now: u64) u32 {
    const a = &peers[i];
    if (a.login < 10) return a.signIn(word);
    switch (a.phase) {
        .command => {
            if (word >> 16 != 0x9966) return ready;
            a.command = @truncate(word);
            a.count = (word >> 8) & 0xff;
            a.cursor = 0;
            a.phase = .parameters;
            if (a.count == 0) execute(peers, i);
        },
        .parameters => {
            if (a.cursor < a.words.len) a.words[a.cursor] = word;
            a.cursor += 1;
            if (a.cursor == a.count) execute(peers, i);
        },
        .ack => {
            a.phase = if (a.count == 0) .command else .response;
            if (a.command == 0x3d) a.login = 0;
            if (a.command == 0x25 or a.command == 0x27 or a.command == 0x37) {
                a.phase = .wait;
                const frames = a.config & 0xff;
                a.wait_deadline = if (frames == 0) never else now + frames * timing.cycles_per_frame;
            }
            return header | (@as(u32, @intCast(a.count)) << 8) | 0x80 | a.command;
        },
        .response => {
            const value = a.words[a.cursor];
            a.cursor += 1;
            if (a.cursor == a.count) a.phase = .command;
            return value;
        },
        .wait => {
            const event = a.event orelse 0x27;
            a.event = null;
            a.phase = .event_ack;
            return header | event;
        },
        .event_ack => a.phase = .command,
    }
    return ready;
}

// Service transfers on the shared timeline. Complete all due words before
// checking external-clock waiters so station order cannot hide a new event.
pub fn service(self: *Network, players: []const *Emulator, clocks: []const u64, now: u64) u64 {
    const peers = self.stations[0..players.len];
    for (peers, players, 0..) |*a, player, i| {
        const port = &player.machine.bus.serial;
        const regs = &port.registers;
        if (regs[0x15] & 0xc0 == 0x80 and regs[0x14] & 0x22 == 0x22) {
            leave(peers, i);
            a.* = .{};
        }
        if (regs[0x15] & 0x80 != 0 or port.mode() != 1 or regs[8] & 0x80 == 0) {
            a.deadline = never;
        } else if (a.deadline <= now) {
            a.deadline = never;
            const reply = exchange(peers, i, a.outgoing, now);
            std.mem.writeInt(u32, regs[0..4], reply, .little);
            regs[8] &= 0x7f;
            if (regs[9] & 0x40 != 0) player.machine.bus.requestInterrupt(1 << 7);
        }
    }
    var next: u64 = never;
    for (peers, players, clocks) |*a, player, clock| {
        const port = &player.machine.bus.serial;
        const ctrl = port.registers[8];
        const internal = ctrl & 1 != 0;
        const so = ctrl & 8 != 0;
        port.link.?.status = if (port.mode() == 1 and so != internal) 4 else 0;
        if (port.registers[0x15] & 0x80 != 0 or port.mode() != 1 or ctrl & 0x80 == 0) continue;
        if (a.deadline == never) {
            if (internal == (a.phase == .wait or a.phase == .event_ack)) continue;
            if (a.phase == .wait and a.event == null and now < a.wait_deadline) {
                next = @min(next, a.wait_deadline);
                continue;
            }
            a.outgoing = std.mem.readInt(u32, port.registers[0..4], .little);
            a.deadline = clock + if (internal) port.normalDuration() else @as(u32, 32 * 8 + 6);
        }
        next = @min(next, a.deadline);
    }
    return next;
}
