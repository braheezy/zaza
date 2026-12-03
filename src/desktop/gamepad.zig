//! macOS Game Controller input shared by the player and the library.
const objc = @import("objc");
const input = @import("libzaza").input;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
hid: @import("hid_gamepad.zig") = .{},

pub const State = struct {
    buttons: input.Buttons = 0,
    library: bool = false,
};

fn pressed(owner: *Id, comptime name: [:0]const u8) bool {
    const button = send(owner, name, ?*Id, .{}) orelse return false;
    return send(button, "isPressed", bool, .{});
}

pub fn readProfile(profile: *Id) State {
    var state: State = .{ .library = pressed(profile, "buttonY") };
    inline for (.{
        .{ "buttonA", .a },      .{ "buttonB", .b },       .{ "buttonMenu", .start },
        .{ "leftShoulder", .l }, .{ "rightShoulder", .r },
    }) |mapping| {
        const button: input.Button = mapping[1];
        if (pressed(profile, mapping[0])) state.buttons |= button.mask();
    }
    if (pressed(profile, "buttonOptions") or pressed(profile, "buttonX"))
        state.buttons |= input.Button.select.mask();
    const dpad = send(profile, "dpad", *Id, .{});
    const stick = send(profile, "leftThumbstick", *Id, .{});
    inline for ([_]input.Button{ .left, .right, .up, .down }) |button| {
        const direction = send(stick, @tagName(button), *Id, .{});
        if (pressed(dpad, @tagName(button)) or send(direction, "value", f32, .{}) >= 0.5)
            state.buttons |= button.mask();
    }
    return state;
}

pub fn read(self: *const @This()) State {
    const Controllers = objc.objc.ExternClass("GCController", Id, objc.foundation.ObjectInterface, &.{});
    const pads = send(Controllers.class(), "controllers", *Id, .{});
    const count = send(pads, "count", usize, .{});
    for (0..count) |i| {
        const controller = send(pads, "objectAtIndex:", *Id, .{i});
        if (send(controller, "extendedGamepad", ?*Id, .{})) |profile| return readProfile(profile);
    }
    return self.hid.state();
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
