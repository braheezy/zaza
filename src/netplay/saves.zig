//! Only the selected writer loads a station's battery file. Its peer gets
//! the initial cartridge bytes, never a file path or a writable handle.
const std = @import("std");
const gba = @import("libzaza");
const Peer = @import("peer.zig");

pub const Policy = enum(u8) {
    temporary,
    each,
    host,

    pub fn owns(self: Policy, host: bool, player: usize) bool {
        return switch (self) {
            .temporary => false,
            .each => host == (player == 0),
            .host => host,
        };
    }
};

// Loading a battery image can resolve the EEPROM size on just one peer.
// Both sides agree on the cartridge family before exchanging any data.
pub fn family(kind: gba.SaveMemory.Kind) gba.SaveMemory.Kind {
    return switch (kind) {
        .eeprom512, .eeprom8k => .eeprom,
        else => kind,
    };
}

pub fn sync(peer: Peer, policy: Policy, cable: *gba.LinkCable) !void {
    if (policy == .temporary) return;
    // Station order keeps even two large flash images flowing one way at a time.
    for (cable.players[0..2], 0..) |player, i| {
        const memory = player.saveMemory();
        if (memory.kind == .none) continue;
        if (policy.owns(peer.host, i)) {
            const bytes = memory.bytes();
            var size: [4]u8 = undefined;
            std.mem.writeInt(u32, &size, @intCast(bytes.len), .little);
            try peer.send(size.len, size);
            if (bytes.len == 0) continue;
            var stream = peer.stream.writer(peer.io, &.{});
            try stream.interface.writeAll(bytes);
            try stream.interface.flush();
        } else {
            const size = try peer.receive(4);
            const length = std.mem.readInt(u32, &size, .little);
            if (memory.kind == .eeprom and length == 0) continue;
            const kind = try memory.kind.forSaveSize(length);
            var stream = peer.stream.reader(peer.io, &.{});
            try stream.interface.readSliceAll(memory.storage[0..kind.size()]);
            memory.kind = kind;
        }
    }
}
