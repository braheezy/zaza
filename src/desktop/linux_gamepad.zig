//! Linux joystick API. Read the kernel maps because button and axis numbers
//! depend on the controller. Only accept devices with gamepad face buttons.
const std = @import("std");
const linux = std.os.linux;
const input = @import("libzaza").input;
const Gamepad = @This();

const Event = extern struct { time: u32, value: i16, kind: u8, number: u8 };
const Axes = [64]u8;
const Buttons = [512]u16;
fd: ?linux.fd_t = null,
axes: Axes = undefined,
buttons: Buttons = undefined,
held: input.Buttons = 0,
stick: input.Buttons = 0,
hat: input.Buttons = 0,
retry: i96 = 0,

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
            self.fd = fd;
            return;
        }
        _ = linux.close(fd);
    }
}

pub fn poll(self: *Gamepad, now: i96) input.Buttons {
    if (self.fd == null and now >= self.retry) {
        self.retry = now + std.time.ns_per_s;
        self.connect();
    }
    const fd = self.fd orelse return 0;
    var events: [32]Event = undefined;
    const n = linux.read(fd, std.mem.asBytes(&events), @sizeOf(@TypeOf(events)));
    switch (linux.errno(n)) {
        .AGAIN, .INTR => {},
        .SUCCESS => for (events[0 .. n / @sizeOf(Event)]) |event| self.update(event),
        else => self.close(),
    }
    return self.held | self.stick | self.hat;
}

fn update(self: *Gamepad, event: Event) void {
    // Initial state events have bit 7 set.
    switch (event.kind & 0x7f) {
        1 => {
            const button: input.Button = switch (self.buttons[event.number]) {
                0x130 => .a, // BTN_SOUTH
                0x131 => .b, // BTN_EAST
                0x136 => .l,
                0x137 => .r,
                0x13a => .select,
                0x13b => .start,
                0x220 => .up,
                0x221 => .down,
                0x222 => .left,
                0x223 => .right,
                else => return,
            };
            if (event.value != 0) self.held |= button.mask() else self.held &= ~button.mask();
        },
        2 => {
            if (event.number >= self.axes.len) return;
            const axis = self.axes[event.number];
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
