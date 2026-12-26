//! Two peers run identical local link sessions. Only local input crosses
//! the wire, plus configuration and state fingerprints.
const std = @import("std");
const Io = std.Io;
const Buttons = @import("libzaza").input.Buttons;
const Peer = @This();
const Digest = [32]u8;

io: Io,
stream: Io.net.Stream,
host: bool,

pub const Endpoint = struct {
    host: bool,
    address: Io.net.IpAddress,

    pub fn parse(role: []const u8, ip: []const u8, port: []const u8) !Endpoint {
        const host = if (std.mem.eql(u8, role, "host")) true else if (std.mem.eql(u8, role, "join")) false else return error.InvalidRole;
        const number = try std.fmt.parseInt(u16, port, 10);
        if (!host and number == 0) return error.InvalidPort;
        return .{ .host = host, .address = try Io.net.IpAddress.parseIp4(ip, number) };
    }
};

pub fn open(io: Io, endpoint: Endpoint, fingerprint: Digest) !Peer {
    return openReporting(io, endpoint, fingerprint, null);
}

pub fn openReporting(io: Io, endpoint: Endpoint, fingerprint: Digest, port: ?*std.atomic.Value(u16)) !Peer {
    const stream = if (endpoint.host) accept: {
        var server = try endpoint.address.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        if (port) |bound| bound.store(server.socket.address.getPort(), .release) else std.debug.print("Netplay listening on {f}\n", .{server.socket.address});
        break :accept try server.accept(io);
    } else try endpoint.address.connect(io, .{ .mode = .stream });
    const peer: Peer = .{ .io = io, .stream = stream, .host = endpoint.host };
    errdefer peer.close();
    const hello = "ZAZALNK\x03".* ++ fingerprint;
    const remote = try peer.exchange(hello.len, hello);
    if (!std.mem.eql(u8, &hello, &remote)) return error.NetplayConfigMismatch;
    return peer;
}

pub fn close(self: Peer) void {
    self.stream.close(self.io);
}

// Each phase exchanges exactly one fixed-size record in each direction.
pub fn exchange(self: Peer, comptime size: usize, message: [size]u8) ![size]u8 {
    try self.send(size, message);
    return self.receive(size);
}

pub fn send(self: Peer, comptime size: usize, message: [size]u8) !void {
    var out: [size]u8 = undefined;
    var writer = self.stream.writer(self.io, &out);
    try writer.interface.writeAll(&message);
    try writer.interface.flush();
}

pub fn receive(self: Peer, comptime size: usize) ![size]u8 {
    // A temporary buffered reader can prefetch and lose a second record
    // when TCP delivers a burst. Read directly into the exact destination.
    var reader = self.stream.reader(self.io, &.{});
    var remote: [size]u8 = undefined;
    try reader.interface.readSliceAll(&remote);
    return remote;
}

pub fn inputs(self: Peer, frame: u64, count: u32, local: Buttons) ![2]Buttons {
    const keys = std.math.cast(Buttons, try self.begin(frame, count, local)) orelse return error.InvalidButtons;
    return self.order(local, keys);
}

pub fn order(self: Peer, local: Buttons, keys: Buttons) [2]Buttons {
    return if (self.host) .{ local, keys } else .{ keys, local };
}

// Bit 15 distinguishes a timed run from a manual step.
pub fn beginPlay(self: Peer, frame: u64, count: u32, delay: u8) !void {
    const mode = @as(u16, 0x8000) | delay;
    if (try self.begin(frame, count, mode) != mode) return error.NetplayStepMismatch;
}

fn begin(self: Peer, frame: u64, count: u32, mode: u16) !u16 {
    var packet: [14]u8 = undefined;
    std.mem.writeInt(u64, packet[0..8], frame, .little);
    std.mem.writeInt(u32, packet[8..12], count, .little);
    std.mem.writeInt(u16, packet[12..14], mode, .little);
    const remote = try self.exchange(packet.len, packet);
    if (!std.mem.eql(u8, packet[0..12], remote[0..12])) return error.NetplayStepMismatch;
    const other = std.mem.readInt(u16, remote[12..14], .little);
    if ((other ^ mode) & 0x8000 != 0) return error.NetplayStepMismatch;
    return other;
}

pub fn agrees(self: Peer, digest: Digest) !bool {
    const remote = try self.exchange(digest.len, digest);
    return std.mem.eql(u8, &digest, &remote);
}

pub fn verify(self: Peer, digest: Digest) !void {
    if (!try self.agrees(digest)) return error.NetplayScreenMismatch;
}
