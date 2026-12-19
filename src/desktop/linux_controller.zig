//! The player owns optional evdev devices associated with the active joystick.
//! Never use an unrelated controller's motor or motion sensor.
const std = @import("std");
const linux = std.os.linux;
const input = @import("linux_input");
const Motion = @import("motion_tilt.zig");
const Controller = @This();
const fd_t = linux.fd_t;

binding: u32 = 0,
motor: ?fd_t = null,
effect: i16 = -1,
length: u16 = 0,
next_pulse: i96 = 0,
sensor: ?fd_t = null,
tilt_available: bool = false,
gyro_available: bool = false,
use_tilt: bool = false,
use_gyro: bool = true,
calibration: Motion = .{},

pub fn close(self: *Controller) void {
    // Closing the evdev file also removes its uploaded force feedback effects.
    self.disableMotor();
    if (self.sensor) |fd| _ = linux.close(fd);
    self.* = .{};
}

pub fn disableMotor(self: *Controller) void {
    if (self.motor) |fd| _ = linux.close(fd);
    self.motor = null;
    self.effect = -1;
    self.length = 0;
    self.next_pulse = 0;
}

pub fn attach(self: *Controller, io: std.Io, binding: u32) void {
    if (binding == self.binding) return;
    self.close();
    if (binding == 0) return;
    self.binding = binding;
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/sys/class/input/js{d}/device", .{(binding & 255) - 1}) catch unreachable;
    const joystick = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    defer joystick.close(io);
    self.probe(io, joystick, true);

    // Controllers such as the DualSense expose motion on a separate input
    // node under the same HID device. Virtual joysticks may have no parent.
    const siblings = joystick.openDir(io, "device/input", .{ .iterate = true }) catch return;
    defer siblings.close(io);
    var it = siblings.iterate();
    while (it.next(io) catch null) |entry| {
        if (self.sensor != null) break;
        if (!std.mem.startsWith(u8, entry.name, "input")) continue;
        const dir = siblings.openDir(io, entry.name, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        self.probe(io, dir, false);
    }
}

fn probe(self: *Controller, io: std.Io, dir: std.Io.Dir, joystick: bool) void {
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "event")) continue;
        var buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintZ(&buf, "/dev/input/{s}", .{entry.name}) catch continue;
        const result = linux.open(path, .{ .CLOEXEC = true, .NONBLOCK = true, .ACCMODE = if (joystick) .RDWR else .RDONLY }, 0);
        if (linux.errno(result) != .SUCCESS) continue;
        const fd: fd_t = @intCast(result);
        if (joystick) {
            if (self.motor == null and hasBit(fd, 0x20 + input.EV_FF, input.FF_RUMBLE)) {
                self.motor = fd;
                continue;
            }
        } else if (hasBit(fd, 0x09, input.INPUT_PROP_ACCELEROMETER)) {
            self.tilt_available = gravity(fd) != null;
            self.gyro_available = axis(fd, input.ABS_RZ) != null;
            if (self.tilt_available or self.gyro_available) {
                self.sensor = fd;
                return;
            }
        }
        _ = linux.close(fd);
    }
}

// EVIOCGBIT and EVIOCGPROP return the number of bytes copied.
fn hasBit(fd: fd_t, comptime request: u8, comptime bit: usize) bool {
    const bits = @bitSizeOf(usize);
    var mask: [bit / bits + 1]usize = @splat(0);
    const rc = linux.ioctl(fd, linux.IOCTL.IOR('E', request, @TypeOf(mask)), @intFromPtr(&mask));
    return linux.errno(rc) == .SUCCESS and mask[bit / bits] & (@as(usize, 1) << (bit % bits)) != 0;
}

// EVIOCGABS returns the current value even if the event queue overflowed.
// INPUT_PROP_ACCELEROMETER specifies counts per g and per degree/second.
fn axis(fd: fd_t, comptime code: u8) ?f64 {
    var info: input.input_absinfo = .{};
    if (linux.ioctl(fd, linux.IOCTL.IOR('E', 0x40 + code, input.input_absinfo), @intFromPtr(&info)) != 0) return null;
    return normalized(info);
}

fn normalized(info: input.input_absinfo) ?f64 {
    if (info.resolution <= 0) return null;
    return @as(f64, @floatFromInt(info.value)) / @as(f64, @floatFromInt(info.resolution));
}

fn gravity(fd: fd_t) ?@Vector(3, f64) {
    // The accelerometer measures support against gravity.
    return .{ -(axis(fd, input.ABS_X) orelse return null), -(axis(fd, input.ABS_Y) orelse return null), -(axis(fd, input.ABS_Z) orelse return null) };
}

pub fn tilt(self: *Controller) ?@import("libzaza").Tilt.Axes {
    if (!self.use_tilt or !self.tilt_available) return null;
    return self.calibration.sample(gravity(self.sensor orelse return null) orelse return null, true);
}

pub fn gyro(self: *const Controller) ?i8 {
    if (!self.use_gyro or !self.gyro_available) return null;
    const degrees = axis(self.sensor orelse return null, input.ABS_RZ) orelse return null;
    return Motion.turnRate(std.math.degreesToRadians(degrees));
}

fn send(fd: fd_t, id: i16, value: i32) !void {
    const event: input.input_event = .{ .type = input.EV_FF, .code = @intCast(id), .value = value };
    if (linux.write(fd, std.mem.asBytes(&event), @sizeOf(input.input_event)) != @sizeOf(input.input_event)) return error.RumbleUnavailable;
}

pub fn stop(self: *Controller) void {
    if (self.effect >= 0 and self.next_pulse != 0) send(self.motor.?, self.effect, 0) catch {};
    self.next_pulse = 0;
}

// Hardware limits each pulse, so a paused or stalled player cannot leave
// the motor running. Brief cartridge pulses still last at least 50 ms.
pub fn pulse(self: *Controller, now: i96, testing: bool) !void {
    const fd = self.motor orelse return error.RumbleUnavailable;
    if (!testing and now < self.next_pulse) return;
    const length: u16 = if (testing) 250 else 50;
    if (length != self.length) {
        var effect: input.ff_effect = .{ .type = input.FF_RUMBLE, .id = self.effect, .replay = .{ .length = length } };
        effect.u.rumble = .{ .strong_magnitude = 0x9000, .weak_magnitude = 0x6000 };
        if (linux.ioctl(fd, linux.IOCTL.IOW('E', 0x80, input.ff_effect), @intFromPtr(&effect)) != 0 or effect.id < 0) return error.RumbleUnavailable;
        self.effect = effect.id;
        self.length = length;
    }
    try send(fd, self.effect, 1);
    self.next_pulse = now + @as(i96, if (testing) 250 else 30) * std.time.ns_per_ms;
}

test "Linux controller uses evdev resolution and the shared gyro scale" {
    try std.testing.expect(normalized(.{ .value = 1 }) == null);
    try std.testing.expectEqual(-0.5, normalized(.{ .value = -4096, .resolution = 8192 }).?);
    const dps = normalized(.{ .value = 1440, .resolution = 16 }).?;
    try std.testing.expectEqual(-10, Motion.turnRate(std.math.degreesToRadians(dps)));
    try std.testing.expectEqual(0, Motion.turnRate(0.04));
    try std.testing.expectEqual(100, Motion.turnRate(-20));
}

test "Linux controller stops a rumble effect on focus loss and forgets unplugged devices" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer _ = linux.close(pipe[0]);
    var device: Controller = .{ .binding = 1, .motor = pipe[1], .length = 50, .effect = 3 };
    defer device.close();
    const now = std.time.ns_per_s;
    try device.pulse(now, false);
    try device.pulse(now + std.time.ns_per_ms, false);
    device.stop();
    var events: [3]input.input_event = undefined;
    try std.testing.expectEqual(2 * @sizeOf(input.input_event), linux.read(pipe[0], std.mem.asBytes(&events), @sizeOf(@TypeOf(events))));
    try std.testing.expectEqual(input.EV_FF, events[0].type);
    try std.testing.expectEqual(3, events[0].code);
    try std.testing.expectEqual(1, events[0].value);
    try std.testing.expectEqual(0, events[1].value);
    device.attach(std.testing.io, 0);
    try std.testing.expect(device.motor == null and device.tilt() == null and device.gyro() == null);
    try std.testing.expectError(error.RumbleUnavailable, device.pulse(now, true));
}
