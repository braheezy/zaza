//! Fallback for USB pads without an Apple extended gamepad profile.
const objc = @import("objc");
const input = @import("libzaza").input;
const Button = input.Button;
const Buttons = input.Buttons;
const Hid = @This();
const Layout = @import("controller_layout.zig");
const Ref = *anyopaque;
const Callback = *const fn (*Hid, i32, Ref, Ref) callconv(.c) void;
const send = objc.objc.msgSend;
const ns = objc.foundation;

extern "IOKit" fn IOHIDManagerCreate(?Ref, u32) ?Ref;
extern "IOKit" fn IOHIDManagerSetDeviceMatchingMultiple(Ref, Ref) void;
extern "IOKit" fn IOHIDManagerRegisterInputValueCallback(Ref, Callback, *Hid) void;
extern "IOKit" fn IOHIDManagerRegisterDeviceMatchingCallback(Ref, Callback, *Hid) void;
extern "IOKit" fn IOHIDDeviceGetProperty(Ref, *ns.String) ?*ns.String;
extern "IOKit" fn IOHIDManagerRegisterDeviceRemovalCallback(Ref, Callback, *Hid) void;
extern "IOKit" fn IOHIDManagerScheduleWithRunLoop(Ref, Ref, Ref) void;
extern "IOKit" fn IOHIDManagerUnscheduleFromRunLoop(Ref, Ref, Ref) void;
extern "IOKit" fn IOHIDManagerOpen(Ref, u32) i32;
extern "IOKit" fn IOHIDManagerClose(Ref, u32) i32;
extern "IOKit" fn IOHIDValueGetElement(Ref) Ref;
extern "IOKit" fn IOHIDValueGetLength(Ref) isize;
extern "IOKit" fn IOHIDValueGetIntegerValue(Ref) isize;
extern "IOKit" fn IOHIDElementGetDevice(Ref) Ref;
extern "IOKit" fn IOHIDElementGetUsagePage(Ref) u32;
extern "IOKit" fn IOHIDElementGetUsage(Ref) u32;
extern "IOKit" fn IOHIDElementGetLogicalMin(Ref) isize;
extern "IOKit" fn IOHIDElementGetLogicalMax(Ref) isize;
extern "CoreFoundation" fn CFRunLoopGetMain() Ref;
extern "CoreFoundation" const kCFRunLoopCommonModes: Ref;
extern "CoreFoundation" fn CFRelease(Ref) void;

manager: ?Ref = null,
device: ?Ref = null,
face: u32 = 0,
hat: Buttons = 0,
x: Buttons = 0,
y: Buttons = 0,
dpad: Buttons = 0,

pub fn start(self: *Hid) void {
    const manager = IOHIDManagerCreate(null, 0) orelse return;
    const Array = objc.objc.ExternClass("NSMutableArray", objc.objc.Id, ns.ObjectInterface, &.{});
    const Dictionary = objc.objc.ExternClass("NSMutableDictionary", objc.objc.Id, ns.ObjectInterface, &.{});
    const matches = send(Array.class(), "array", *objc.objc.Id, .{});
    for ([_]c_int{ 4, 5 }) |usage| {
        const match = send(Dictionary.class(), "dictionary", *objc.objc.Id, .{});
        send(match, "setObject:forKey:", void, .{ ns.Number.numberWithInt(1), ns.String.stringWithUTF8String("DeviceUsagePage") });
        send(match, "setObject:forKey:", void, .{ ns.Number.numberWithInt(usage), ns.String.stringWithUTF8String("DeviceUsage") });
        send(matches, "addObject:", void, .{match});
    }
    IOHIDManagerSetDeviceMatchingMultiple(manager, @ptrCast(matches));
    IOHIDManagerRegisterInputValueCallback(manager, changed, self);
    IOHIDManagerRegisterDeviceMatchingCallback(manager, connected, self);
    IOHIDManagerRegisterDeviceRemovalCallback(manager, removed, self);
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    self.manager = manager;
    if (IOHIDManagerOpen(manager, 0) != 0) self.stop();
}

pub fn stop(self: *Hid) void {
    const manager = self.manager orelse return;
    IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    _ = IOHIDManagerClose(manager, 0);
    CFRelease(manager);
    self.* = .{};
}

pub fn productName(device: Ref) ?*ns.String {
    return IOHIDDeviceGetProperty(device, ns.String.stringWithUTF8String("Product"));
}

fn connected(self: *Hid, result: i32, _: Ref, device: Ref) callconv(.c) void {
    if (result == 0 and self.device == null) self.device = device;
}

fn removed(self: *Hid, _: i32, _: Ref, device: Ref) callconv(.c) void {
    if (device == self.device) self.* = .{ .manager = self.manager };
}

fn changed(self: *Hid, result: i32, _: Ref, value: Ref) callconv(.c) void {
    if (result != 0 or IOHIDValueGetLength(value) > @sizeOf(isize)) return;
    const element = IOHIDValueGetElement(value);
    const device = IOHIDElementGetDevice(element);
    if (self.device != null and self.device != device) return;
    const page = IOHIDElementGetUsagePage(element);
    const usage = IOHIDElementGetUsage(element);
    if (!self.apply(page, usage, IOHIDValueGetIntegerValue(value), IOHIDElementGetLogicalMin(element), IOHIDElementGetLogicalMax(element))) return;
    self.device = device;
}

fn axis(value: isize, min: isize, max: isize, low: Button, high: Button) Buttons {
    if (min >= max) return 0;
    const extent = @as(i128, max) - min;
    const offset = (@as(i128, value) - min) * 4;
    if (offset < extent) return low.mask();
    if (offset > 3 * extent) return high.mask();
    return 0;
}

pub fn apply(self: *Hid, page: u32, usage: u32, value: isize, min: isize, max: isize) bool {
    if (page == 9 and usage >= 1 and usage <= 24) {
        const bit = Layout.face(usage);
        if (value != 0) self.face |= bit else self.face &= ~bit;
        return true;
    }
    if (page != 1) return false;
    switch (usage) {
        0x30 => self.x = axis(value, min, max, .left, .right),
        0x31 => self.y = axis(value, min, max, .up, .down),
        0x39 => {
            const up = Button.up.mask();
            const down = Button.down.mask();
            const left = Button.left.mask();
            const right = Button.right.mask();
            const compass = [_]Buttons{ up, up | right, right, down | right, down, down | left, left, up | left };
            const n = @as(i128, value) - min;
            const index = if (@as(i128, max) - min == 3) n * 2 else n;
            self.hat = if (index >= 0 and index < compass.len) compass[@intCast(index)] else 0;
        },
        0x90...0x93 => {
            const directions = [_]Button{ .up, .down, .right, .left };
            const bit = directions[usage - 0x90].mask();
            if (value != 0) self.dpad |= bit else self.dpad &= ~bit;
        },
        else => return false,
    }
    return true;
}

pub fn physical(self: *const Hid) u32 {
    return self.face | Layout.directionBits(self.dpad | self.hat, false) | Layout.directionBits(self.x | self.y, true);
}

test "USB gamepad releases independent direction sources and clears held buttons on unplug" {
    const expectEqual = @import("std").testing.expectEqual;
    var device: u8 = 0;
    var other: u8 = 0;
    var hid: Hid = .{ .device = &device };
    _ = hid.apply(1, 0x30, 255, 0, 255); // Stick right.
    _ = hid.apply(1, 0x39, 1, 0, 7); // Hat up-right.
    _ = hid.apply(9, 1, 1, 0, 1);
    try expectEqual(Button.up.mask() | Button.right.mask() | Button.a.mask(), (Layout{}).map(hid.physical()).buttons);
    _ = hid.apply(1, 0x39, 8, 0, 7); // Hat neutral.
    removed(&hid, 0, &other, &other);
    try expectEqual(Button.right.mask() | Button.a.mask(), (Layout{}).map(hid.physical()).buttons);
    removed(&hid, 0, &device, &device);
    try expectEqual(@as(Buttons, 0), (Layout{}).map(hid.physical()).buttons);
    try expectEqual(@as(?Ref, null), hid.device);
}
