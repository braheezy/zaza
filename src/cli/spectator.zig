//! Read-only loopback preview. HTTP workers see only serialized observations.
const std = @import("std");
const gba = @import("libzaza");
const png = @import("../media/png.zig");
const Io = std.Io;
const Spectator = @This();

const Event = struct { frame: u64, text: []const u8, commentary: bool };
const Preview = struct { id: usize, frames: u64, inputs: []const u8, image: ?[]const u8 };

io: Io,
gpa: std.mem.Allocator,
title: []const u8,
peers: []const *gba.Emulator = &.{},
journal: ?Io.File = null,
jobs: Io.Group = .init,
mutex: Io.Mutex = .init,
revision: u64 = 0,
json: []const u8 = "",
log: [12]Event = undefined,
len: usize = 0,
// Sequence numbers follow viewing order even across checkpoint restores.
samples: [1800][]const u8 = undefined,
first: u64 = 0,
next_sample: u64 = 0,
sample_bytes: usize = 0,

pub fn openLog(self: *Spectator, path: []const u8) !void {
    const file = try Io.Dir.cwd().createFile(self.io, path, .{ .exclusive = true });
    errdefer file.close(self.io);
    try file.writeStreamingAll(self.io, "{\"version\":1}\n");
    self.journal = file;
}

// Write complete lines before publishing to local readers. Never hold the
// viewer mutex during disk I/O or let a failed log interrupt emulation.
fn record(self: *Spectator, kind: []const u8, bytes: []const u8) void {
    const file = self.journal orelse return;
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(self.io, &buffer);
    writeEvent(&writer.interface, kind, bytes) catch {
        std.log.err("spectator log write failed, recording stopped", .{});
        file.close(self.io);
        self.journal = null;
    };
}

fn writeEvent(out: *Io.Writer, kind: []const u8, bytes: []const u8) !void {
    try out.print("{{\"{s}\":{s}}}\n", .{ kind, bytes });
    try out.flush();
}

pub fn finishLog(self: *Spectator) !void {
    const file = self.journal orelse return error.SpectatorLogFailed;
    try file.writeStreamingAll(self.io, "{\"end\":true}\n");
}

pub fn start(self: *Spectator) !void {
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(self.io, .{});
    errdefer server.deinit(self.io);
    const port = server.socket.address.getPort();
    try self.jobs.concurrent(self.io, serve, .{ self, server });
    std.debug.print("Spectator at http://127.0.0.1:{d}/\n", .{port});
}

pub fn deinit(self: *Spectator) void {
    self.jobs.cancel(self.io);
    if (self.journal) |file| file.close(self.io);
    self.gpa.free(self.json);
    while (self.first < self.next_sample) self.evict();
    for (self.log[0..self.len]) |event| self.gpa.free(event.text);
}

fn serve(self: *Spectator, listener: Io.net.Server) void {
    var server = listener;
    defer server.deinit(self.io);
    var clients: Io.Group = .init;
    defer clients.cancel(self.io);
    while (true) {
        const stream = server.accept(self.io) catch return;
        clients.async(self.io, respond, .{ self, stream });
    }
}

fn respond(self: *Spectator, stream: Io.net.Stream) void {
    defer stream.close(self.io);
    var in: [8192]u8 = undefined;
    var out: [4096]u8 = undefined;
    var reader = stream.reader(self.io, &in);
    var writer = stream.writer(self.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    const method = request.head.method;
    if (method != .GET and method != .HEAD)
        return request.respond("", .{ .status = .method_not_allowed, .keep_alive = false }) catch {};
    const target = request.head.target;
    const path = std.mem.sliceTo(target, '?');
    const page = std.mem.eql(u8, path, "/");
    const playback = std.mem.eql(u8, path, "/playback.json");
    if (!page and !playback and !std.mem.eql(u8, path, "/session.json"))
        return request.respond("", .{ .status = .not_found, .keep_alive = false }) catch {};
    const bytes = if (page) @embedFile("spectator.html") else (if (playback) self.chunk(target[path.len..]) catch return else self.snapshot(target[path.len..])) orelse
        return request.respond("", .{ .status = .no_content, .keep_alive = false, .extra_headers = &.{
            .{ .name = "cache-control", .value = "no-store" },
        } }) catch {};
    defer if (!page) self.gpa.free(bytes);
    request.respond(bytes, .{ .keep_alive = false, .extra_headers = &.{
        .{ .name = "content-type", .value = if (page) "text/html; charset=utf-8" else "application/json" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    } }) catch {};
}

fn evict(self: *Spectator) void {
    const bytes = self.samples[self.first % self.samples.len];
    self.sample_bytes -= bytes.len;
    self.gpa.free(bytes);
    self.first += 1;
}

pub fn capture(self: *Spectator, machine: *const gba.Emulator, frame: u64) void {
    self.append(machine, frame) catch |err| std.log.warn("spectator capture failed: {s}", .{@errorName(err)});
}

fn append(self: *Spectator, machine: *const gba.Emulator, frame: u64) !void {
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    var data: Io.Writer.Allocating = .init(self.gpa);
    defer data.deinit();
    try std.json.Stringify.value(.{
        .id = self.next_sample,
        .peers = try self.peerScreens(scratch.allocator()),
        .frame = frame,
        .buttons = machine.machine.bus.pressed_buttons,
        .image = try image(scratch.allocator(), machine),
    }, .{}, &data.writer);
    const bytes = try data.toOwnedSlice();
    self.record("sample", bytes);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    while (self.next_sample - self.first >= self.samples.len or self.sample_bytes + bytes.len > 64 * 1024 * 1024)
        self.evict();
    self.samples[self.next_sample % self.samples.len] = bytes;
    self.sample_bytes += bytes.len;
    self.next_sample += 1;
}

fn chunk(self: *Spectator, query: []const u8) !?[]const u8 {
    const prefix = "?from=";
    if (!std.mem.startsWith(u8, query, prefix)) return null;
    const from = std.fmt.parseInt(u64, query[prefix.len..], 10) catch return null;
    var data: Io.Writer.Allocating = .init(self.gpa);
    defer data.deinit();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const begin = @max(self.first, from);
    if (begin >= self.next_sample) return null;
    try data.writer.writeByte('[');
    var i = begin;
    while (i < self.next_sample and i - begin < 24) : (i += 1) {
        if (i != begin) try data.writer.writeByte(',');
        try data.writer.writeAll(self.samples[i % self.samples.len]);
    }
    try data.writer.writeByte(']');
    return try data.toOwnedSlice();
}

fn snapshot(self: *Spectator, query: []const u8) ?[]const u8 {
    const prefix = "?since=";
    const since = if (std.mem.startsWith(u8, query, prefix)) std.fmt.parseInt(u64, query[prefix.len..], 10) catch 0 else 0;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (since == self.revision) return null;
    return self.gpa.dupe(u8, self.json) catch null;
}

const Peer = struct { buttons: u16, image: ?[]const u8 };

fn peerScreens(self: *Spectator, a: std.mem.Allocator) ![]const Peer {
    const screens = try a.alloc(Peer, self.peers.len);
    for (self.peers, screens) |machine, *screen| {
        screen.* = .{ .buttons = machine.machine.bus.pressed_buttons, .image = try image(a, machine) };
    }
    return screens;
}

fn image(a: std.mem.Allocator, machine: *const gba.Emulator) !?[]const u8 {
    var pixels: gba.video.Frame = undefined;
    machine.snapshotFrame(&pixels) catch return null;
    var encoded: Io.Writer.Allocating = .init(a);
    try png.write(&encoded.writer, a, &pixels);
    const base64 = std.base64.standard.Encoder;
    return base64.encode(try a.alloc(u8, base64.calcSize(encoded.written().len)), encoded.written());
}

pub fn update(self: *Spectator, state: anytype, batch: anytype, map: anytype, text: []const u8, commentary: bool) void {
    self.publish(state, batch, map, text, commentary) catch |err| std.log.warn("spectator update failed: {s}", .{@errorName(err)});
}

fn publish(self: *Spectator, state: anytype, batch: anytype, map: anytype, text: []const u8, commentary: bool) !void {
    if (text.len != 0 and std.unicode.utf8ValidateSlice(text)) {
        const copy = try self.gpa.dupe(u8, text);
        if (self.len == self.log.len) {
            self.len -= 1;
            self.gpa.free(self.log[self.len].text);
        }
        std.mem.copyBackwards(Event, self.log[1 .. self.len + 1], self.log[0..self.len]);
        self.log[0] = .{ .frame = state.frame, .text = copy, .commentary = commentary };
        self.len += 1;
    }
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const previews = try a.alloc(Preview, @min(12, batch.results.len));
    for (previews, batch.results[0..previews.len], 1..) |*preview, result, id| {
        var inputs: Io.Writer.Allocating = .init(a);
        for (result.sequence.steps, 0..) |step, i| {
            if (i >= 4) {
                try inputs.writer.writeAll(", …");
                break;
            }
            if (i != 0) try inputs.writer.writeAll(", ");
            try inputs.writer.print("{d} {s}", .{ step.frames, step.inputs });
        }
        preview.* = .{ .id = id, .frames = result.sequence.frames, .inputs = inputs.written(), .image = try image(a, result.machine) };
    }
    var data: Io.Writer.Allocating = .init(self.gpa);
    defer data.deinit();
    try std.json.Stringify.value(.{
        .revision = self.revision + 1,
        .peers = try self.peerScreens(a),
        .first = self.first,
        .latest = self.next_sample -| 1,
        .game = if (std.unicode.utf8ValidateSlice(self.title)) self.title else "Game Boy Advance",
        .frame = state.frame,
        .buttons = state.machine.machine.bus.pressed_buttons,
        .image = try image(a, state.machine),
        .candidates = previews,
        .count = batch.results.len,
        .events = self.log[0..self.len],
        .map = map.entries.values(),
    }, .{}, &data.writer);
    const next = try data.toOwnedSlice();
    self.record("session", next);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.gpa.free(self.json);
    self.json = next;
    self.revision += 1;
}
