//! Linux joystick API. Read the kernel maps because button and axis numbers
//! depend on the controller. Only accept devices with gamepad face buttons.
const std = @import("std");
const linux = std.os.linux;
const input = @import("libzaza").input;
const Layout = @import("controller_layout.zig");
const Motion = @import("libzaza").Tilt.Axes;
const Gamepad = @This();

const Event = extern struct { time: u32, value: i16, kind: u8, number: u8 };
const Axes = [64]u8;
const Buttons = [512]u16;
fd: ?linux.fd_t = null,
index: u8 = 0,
axes: Axes = undefined,
buttons: Buttons = undefined,
held: u32 = 0,
triggers: u32 = 0,
stick: input.Buttons = 0,
hat: input.Buttons = 0,
right_stick: Motion = .{},

/// Like the macOS controller callbacks, publish a single coherent sample.
/// Only the worker touches the device, including during hotplug and removal.
pub const Listener = struct {
    motion: std.atomic.Value(u16) = .init(0),
    physical: std.atomic.Value(u32) = .init(0),
    // Low byte is the js index plus one. A new generation distinguishes
    // reconnects on the same port while the UI is in a dialog.
    binding: std.atomic.Value(u32) = .init(0),
    connected: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    stop_fd: linux.fd_t = undefined,

    pub fn start(self: *Listener) !void {
        const stop = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        errdefer for (stop) |fd| {
            _ = linux.close(fd);
        };
        self.stop_fd = stop[1];
        self.thread = try std.Thread.spawn(.{}, listen, .{ self, stop[0] });
    }

    pub fn close(self: *Listener) void {
        const thread = self.thread orelse return;
        // Closing the writer wakes poll even when a connected pad is idle.
        _ = linux.close(self.stop_fd);
        thread.join();
        self.thread = null;
    }

    pub fn sample(self: *const Listener) input.Buttons {
        return (Layout{}).map(self.physical.load(.acquire)).buttons;
    }

    fn listen(self: *Listener, stop: linux.fd_t) void {
        defer _ = linux.close(stop);
        var pad: Gamepad = .{};
        defer pad.close();
        defer self.physical.store(0, .release);
        var generation: u32 = 0;
        defer self.binding.store(0, .release);
        while (true) {
            if (pad.fd == null) {
                pad.connect();
                generation +%= 256;
                self.binding.store(if (pad.fd != null) generation | (pad.index + 1) else 0, .release);
            }
            self.connected.store(pad.fd != null, .release);
            if (!self.wait(stop, &pad)) return;
        }
    }

    fn wait(self: *Listener, stop: linux.fd_t, pad: *Gamepad) bool {
        var fds = [_]linux.pollfd{
            .{ .fd = stop, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pad.fd orelse -1, .events = linux.POLL.IN, .revents = 0 },
        };
        // A negative descriptor is ignored. Retry discovery once per second
        // only while disconnected.
        _ = std.posix.poll(&fds, if (pad.fd == null) 1000 else -1) catch |err| {
            std.log.warn("Gamepad polling stopped ({s})", .{@errorName(err)});
            return false;
        };
        if (fds[0].revents != 0) return false;
        if (fds[1].revents != 0) {
            if (fds[1].revents & linux.POLL.IN != 0) pad.read() else pad.close();
            self.motion.store(@bitCast(pad.right_stick), .release);
            self.physical.store(pad.held | pad.triggers | Layout.directionBits(pad.stick, true) | Layout.directionBits(pad.hat, false), .release);
        }
        return true;
    }
};

pub fn close(self: *Gamepad) void {
    if (self.fd) |fd| _ = linux.close(fd);
    self.* = .{};
}

fn connect(self: *Gamepad) void {
    for (0..16) |i| {
        var buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintZ(&buf, "/dev/input/js{d}", .{i}) catch unreachable;
        const result = linux.open(path, .{ .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(result) != .SUCCESS) continue;
        const fd: linux.fd_t = @intCast(result);
        // JSIOCGAXMAP and JSIOCGBTNMAP from linux/joystick.h.
        if (linux.ioctl(fd, linux.IOCTL.IOR('j', 0x32, Axes), @intFromPtr(&self.axes)) == 0 and
            linux.ioctl(fd, linux.IOCTL.IOR('j', 0x34, Buttons), @intFromPtr(&self.buttons)) == 0 and
            std.mem.indexOfScalar(u16, &self.buttons, 0x130) != null)
        {
            self.index = @intCast(i);
            self.fd = fd;
            return;
        }
        _ = linux.close(fd);
    }
}

fn read(self: *Gamepad) void {
    const fd = self.fd.?;
    var events: [32]Event = undefined;
    const n = linux.read(fd, std.mem.asBytes(&events), @sizeOf(@TypeOf(events)));
    switch (linux.errno(n)) {
        .AGAIN, .INTR => {},
        .SUCCESS => if (n == 0) self.close() else for (events[0 .. n / @sizeOf(Event)]) |event| self.update(event),
        else => self.close(),
    }
}

fn update(self: *Gamepad, event: Event) void {
    // Initial state events have bit 7 set.
    switch (event.kind & 0x7f) {
        1 => {
            const mask = switch (self.buttons[event.number]) {
                0x130 => Layout.face(1), // South
                0x131 => Layout.face(2), // East
                0x133 => Layout.face(3), // North
                0x134 => Layout.face(4), // West
                0x136...0x13e => |code| Layout.face(code - 0x136 + 5),
                0x220 => Layout.directionBits(input.Button.up.mask(), false),
                0x221 => Layout.directionBits(input.Button.down.mask(), false),
                0x222 => Layout.directionBits(input.Button.left.mask(), false),
                0x223 => Layout.directionBits(input.Button.right.mask(), false),
                else => return,
            };
            if (event.value != 0) self.held |= mask else self.held &= ~mask;
        },
        2 => {
            if (event.number >= self.axes.len) return;
            const axis = self.axes[event.number];
            if (axis == 3 or axis == 4) {
                const value = @import("gameplay_input.zig").stickAxis(@as(f32, @floatFromInt(event.value)) / 32767.0);
                if (axis == 3) self.right_stick.x = value else self.right_stick.y = value;
                return;
            }
            if (axis == 2 or axis == 5) {
                const mask = Layout.face(if (axis == 2) 7 else 8);
                if (event.value > 0) self.triggers |= mask else self.triggers &= ~mask;
                return;
            }
            const bits = switch (axis) {
                0, 1 => &self.stick,
                16, 17 => &self.hat,
                else => return,
            };
            const negative: input.Button = if (axis & 1 == 0) .left else .up;
            const positive: input.Button = if (axis & 1 == 0) .right else .down;
            bits.* &= ~(negative.mask() | positive.mask());
            if (event.value <= -16384) bits.* |= negative.mask();
            if (event.value >= 16384) bits.* |= positive.mask();
        },
        else => {},
    }
}

test "Linux gamepad maps initial buttons and keeps D-pad and stick independent" {
    var pad: Gamepad = .{};
    pad.buttons[3] = 0x130;
    pad.axes[2] = 16;
    pad.axes[4] = 0;
    pad.update(.{ .time = 0, .value = 1, .kind = 0x81, .number = 3 });
    pad.update(.{ .time = 0, .value = -32767, .kind = 2, .number = 2 });
    pad.update(.{ .time = 0, .value = 32767, .kind = 2, .number = 4 });
    pad.update(.{ .time = 0, .value = 0, .kind = 2, .number = 4 });
    try std.testing.expectEqual(input.Button.a.mask() | input.Button.left.mask(), pad.held | pad.hat | pad.stick);
    pad.close();
    try std.testing.expectEqual(0, pad.held | pad.hat | pad.stick);
}

test "Linux gamepad listener publishes input, clears it on unplug and accepts a replacement" {
    var listener: Listener = .{};
    const stop = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = linux.close(stop[0]);
    var pad: Gamepad = .{};
    defer pad.close();

    for ([_]input.Button{ .a, .b }, 0..) |button, i| {
        const js = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
        pad.fd = js[0];
        pad.buttons[0] = @intCast(0x130 + i);
        {
            defer _ = linux.close(js[1]);
            const event: Event = .{ .time = 0, .value = 1, .kind = 0x81, .number = 0 };
            try std.testing.expectEqual(@sizeOf(Event), linux.write(js[1], std.mem.asBytes(&event), @sizeOf(Event)));
            try std.testing.expect(listener.wait(stop[0], &pad));
            try std.testing.expectEqual(button.mask(), listener.sample());
        }
        try std.testing.expect(listener.wait(stop[0], &pad));
        try std.testing.expect(pad.fd == null);
        try std.testing.expectEqual(0, listener.sample());
    }
    _ = linux.close(stop[1]);
    try std.testing.expect(!listener.wait(stop[0], &pad));
}

test "Linux gamepad maps trigger axes and left stick click to shortcuts" {
    var pad: Gamepad = .{};
    pad.axes[1] = 2;
    pad.axes[2] = 5;
    pad.buttons[0] = 0x13d;
    pad.update(.{ .time = 0, .value = 32767, .kind = 2, .number = 1 });
    pad.update(.{ .time = 0, .value = 32767, .kind = 2, .number = 2 });
    pad.update(.{ .time = 0, .value = 1, .kind = 1, .number = 0 });
    const state = (Layout{}).map(pad.held | pad.triggers);
    try std.testing.expect(state.fast and state.save);
    try std.testing.expect(state.load);
}

test "Linux gamepad right stick applies the shared sensor dead zone and resets on unplug" {
    var pad: Gamepad = .{};
    pad.axes[0] = 3;
    pad.axes[1] = 4;
    pad.update(.{ .time = 0, .kind = 0x82, .number = 0, .value = -32768 });
    pad.update(.{ .time = 0, .kind = 2, .number = 1, .value = 32767 });
    try std.testing.expectEqual(Motion{ .x = -100, .y = 100 }, pad.right_stick);
    pad.update(.{ .time = 0, .kind = 2, .number = 0, .value = 3000 });
    try std.testing.expectEqual(0, pad.right_stick.x);
    pad.close();
    try std.testing.expectEqual(Motion{}, pad.right_stick);
}
