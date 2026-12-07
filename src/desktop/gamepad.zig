//! macOS Game Controller input shared by the player and the library.
const std = @import("std");
const objc = @import("objc");
const input = @import("libzaza").input;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
hid: @import("hid_gamepad.zig") = .{},

pub const Layout = @import("controller_layout.zig");
pub const Physical = struct {
    held: u32 = 0,
    device: ?*Id = null,
    apple: bool = false,
    right_stick: @import("libzaza").Tilt.Axes = .{},

    pub fn motion(self: Physical) ?*Id {
        if (!self.apple) return null;
        return send(self.device.?, "motion", ?*Id, .{});
    }

    pub fn name(self: Physical) ?*objc.foundation.String {
        const device = self.device orelse return null;
        if (self.apple) return send(device, "vendorName", ?*objc.foundation.String, .{});
        return @import("hid_gamepad.zig").productName(device);
    }
};

/// Owned by the player on the AppKit thread. Balance only activation we requested.
pub const Motion = struct {
    profile: ?*Id = null,
    activated: bool = false,
    calibration: @import("motion_tilt.zig") = .{},

    pub fn pause(self: *Motion) void {
        if (self.activated) send(self.profile.?, "setSensorsActive:", void, .{false});
        self.activated = false;
        self.calibration.filtered = null;
    }

    pub fn stop(self: *Motion) void {
        if (self.profile) |p| {
            self.pause();
            p.release();
        }
        self.* = .{};
    }

    fn activate(self: *Motion, profile: *Id) void {
        if (self.profile != profile) {
            self.stop();
            self.profile = send(profile, "retain", *Id, .{});
        }
        if (send(profile, "sensorsRequireManualActivation", bool, .{}) and !send(profile, "sensorsActive", bool, .{})) {
            send(profile, "setSensorsActive:", void, .{true});
            self.activated = true;
        }
    }

    pub fn gyro(self: *Motion, profile: *Id) i8 {
        self.activate(profile);
        const Rate = extern struct { x: f64, y: f64, z: f64 };
        const rate = send(profile, "rotationRate", Rate, .{}).z;
        if (!std.math.isFinite(rate) or @abs(rate) < 0.05) return 0;
        // Core Motion reports counterclockwise roll in radians per second.
        return @intFromFloat(@round(std.math.clamp(-rate * 6.25, -100, 100)));
    }

    pub fn read(self: *Motion, profile: *Id) @import("libzaza").Tilt.Axes {
        self.activate(profile);
        const Acceleration = extern struct { x: f64, y: f64, z: f64 };
        const separated = send(profile, "hasGravityAndUserAcceleration", bool, .{});
        const value = if (separated) send(profile, "gravity", Acceleration, .{}) else send(profile, "acceleration", Acceleration, .{});
        return self.calibration.sample(.{ value.x, value.y, value.z }, !separated);
    }
};

fn pressed(owner: *Id, comptime name: [:0]const u8) bool {
    const button = send(owner, name, ?*Id, .{}) orelse return false;
    return send(button, "isPressed", bool, .{});
}

fn profileButtons(profile: *Id) u32 {
    var held: u32 = 0;
    inline for (.{
        "buttonA",     "buttonB",      "buttonX",       "buttonY",    "leftShoulder",         "rightShoulder",
        "leftTrigger", "rightTrigger", "buttonOptions", "buttonMenu", "leftThumbstickButton", "rightThumbstickButton",
    }, 1..) |name, number| {
        if (pressed(profile, name)) held |= Layout.face(number);
    }
    const dpad = send(profile, "dpad", *Id, .{});
    const stick = send(profile, "leftThumbstick", *Id, .{});
    inline for ([_]input.Button{ .left, .right, .up, .down }) |button| {
        if (pressed(dpad, @tagName(button))) held |= Layout.directionBits(button.mask(), false);
        const direction = send(stick, @tagName(button), *Id, .{});
        if (send(direction, "value", f32, .{}) >= 0.5) held |= Layout.directionBits(button.mask(), true);
    }
    return held;
}

fn stickAxis(stick: *Id, comptime axis: [:0]const u8) i8 {
    const value = send(send(stick, axis, *Id, .{}), "value", f32, .{});
    const magnitude = @min(@abs(value), 1);
    if (!(magnitude > 0.12)) return 0;
    const percent: i8 = @intFromFloat(@round((magnitude - 0.12) * (100.0 / 0.88)));
    return if (value < 0) -percent else percent;
}

pub fn physical(self: *const @This()) Physical {
    const Controllers = objc.objc.ExternClass("GCController", Id, objc.foundation.ObjectInterface, &.{});
    const pads = send(Controllers.class(), "controllers", *Id, .{});
    const count = send(pads, "count", usize, .{});
    for (0..count) |i| {
        const controller = send(pads, "objectAtIndex:", *Id, .{i});
        if (send(controller, "extendedGamepad", ?*Id, .{})) |profile| {
            const stick = send(profile, "rightThumbstick", *Id, .{});
            return .{ .held = profileButtons(profile), .device = controller, .apple = true, .right_stick = .{ .x = stickAxis(stick, "xAxis"), .y = -stickAxis(stick, "yAxis") } };
        }
    }
    return .{ .held = self.hid.physical(), .device = @ptrCast(self.hid.device) };
}

pub fn focused(window: anytype) bool {
    return send(window, "isKeyWindow", bool, .{}) and
        send(objc.app_kit.Application.sharedApplication(), "isActive", bool, .{});
}

pub fn startPolling(context: anytype, comptime update: fn (@TypeOf(context)) void, fast: bool) *Id {
    const Handler = struct {
        fn tick(block: *objc.foundation.BlockLiteral(@TypeOf(context)), _: *Id) callconv(.c) void {
            update(block.context);
        }
    };
    var block = objc.foundation.stackBlockLiteral(Handler.tick, context, null, null);
    const Timer = objc.objc.ExternClass("NSTimer", Id, objc.foundation.ObjectInterface, &.{});
    const timer = send(Timer.class(), "timerWithTimeInterval:repeats:block:", *Id, .{ @as(f64, if (fast) 1.0 / 60.0 else 0.125), true, block.asBlock() });
    send(objc.foundation.RunLoop.mainRunLoop(), "addTimer:forMode:", void, .{ timer, objc.app_kit.NSRunLoopCommonModes });
    return timer;
}
