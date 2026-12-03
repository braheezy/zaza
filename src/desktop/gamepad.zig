//! macOS Game Controller input shared by the player and the library.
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

    pub fn name(self: Physical) ?*objc.foundation.String {
        const device = self.device orelse return null;
        if (self.apple) return send(device, "vendorName", ?*objc.foundation.String, .{});
        return @import("hid_gamepad.zig").productName(device);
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

pub fn physical(self: *const @This()) Physical {
    const Controllers = objc.objc.ExternClass("GCController", Id, objc.foundation.ObjectInterface, &.{});
    const pads = send(Controllers.class(), "controllers", *Id, .{});
    const count = send(pads, "count", usize, .{});
    for (0..count) |i| {
        const controller = send(pads, "objectAtIndex:", *Id, .{i});
        if (send(controller, "extendedGamepad", ?*Id, .{})) |profile|
            return .{ .held = profileButtons(profile), .device = controller, .apple = true };
    }
    return .{ .held = self.hid.physical(), .device = @ptrCast(self.hid.device) };
}

pub fn focused(window: anytype) bool {
    return send(window, "isKeyWindow", bool, .{}) and
        send(objc.app_kit.Application.sharedApplication(), "isActive", bool, .{});
}

pub fn startPolling(context: anytype, comptime update: fn (@TypeOf(context)) void) *Id {
    const Handler = struct {
        fn tick(block: *objc.foundation.BlockLiteral(@TypeOf(context)), _: *Id) callconv(.c) void {
            update(block.context);
        }
    };
    var block = objc.foundation.stackBlockLiteral(Handler.tick, context, null, null);
    const Timer = objc.objc.ExternClass("NSTimer", Id, objc.foundation.ObjectInterface, &.{});
    const timer = send(Timer.class(), "timerWithTimeInterval:repeats:block:", *Id, .{ @as(f64, 1.0 / 60.0), true, block.asBlock() });
    send(objc.foundation.RunLoop.mainRunLoop(), "addTimer:forMode:", void, .{ timer, objc.app_kit.NSRunLoopCommonModes });
    return timer;
}
