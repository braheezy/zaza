//! Per-window AppKit transport for library actions. Callbacks run on the modal UI thread.
const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const Class = objc.objc.Class;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Action = @import("library_action.zig").Action;
const Bridge = @This();

pending: ?Action = null,

extern "objc" fn sel_registerName([*:0]const u8) *anyopaque;
extern "objc" fn objc_lookUpClass([*:0]const u8) ?*Class;
extern "objc" fn objc_allocateClassPair(*Class, [*:0]const u8, usize) ?*Class;
extern "objc" fn objc_registerClassPair(*Class) void;
extern "objc" fn class_addMethod(*Class, *anyopaque, *const anyopaque, [*:0]const u8) bool;
extern "objc" fn objc_setAssociatedObject(*Id, *const anyopaque, ?*Id, usize) void;
extern "objc" fn objc_getAssociatedObject(*Id, *const anyopaque) ?*Id;

var context_key: u8 = 0;

fn class(comptime name: []const u8) *Class {
    return objc.objc.ExternClass(name, Id, objc.foundation.ObjectInterface, &.{}).class();
}

fn receive(handler: *Id, _: *anyopaque, _: *Id, message: *Id) callconv(.c) void {
    const context = objc_getAssociatedObject(handler, &context_key) orelse return;
    const self = send(context, "pointerValue", *Bridge, .{});
    if (self.pending != null) return;
    const frame = send(message, "frameInfo", *Id, .{});
    if (!send(frame, "isMainFrame", bool, .{})) return;
    const body = send(message, "body", *Id, .{});
    if (!send(body, "isKindOfClass:", bool, .{class("NSString")})) return;
    const n = send(body, "lengthOfBytesUsingEncoding:", usize, .{@as(usize, 4)}); // UTF-8
    if (n > 128) return;
    const bytes = send(body, "UTF8String", ?[*]const u8, .{}) orelse return;
    self.pending = Action.decode(bytes[0..n]);
}

fn handlerClass() !*Class {
    const name = "ZazaLibraryMessageHandler";
    if (objc_lookUpClass(name)) |cls| return cls;
    const cls = objc_allocateClassPair(class("NSObject"), name, 0) orelse return error.BridgeUnavailable;
    if (!class_addMethod(cls, sel_registerName("userContentController:didReceiveScriptMessage:"), &receive, "v@:@@")) return error.BridgeUnavailable;
    objc_registerClassPair(cls);
    return cls;
}

pub fn install(self: *Bridge, config: *Id) !void {
    const controller = send(config, "userContentController", *Id, .{});
    const handler = send(try handlerClass(), "new", *Id, .{});
    defer handler.release();
    const context = send(class("NSValue"), "valueWithPointer:", *Id, .{self});
    objc_setAssociatedObject(handler, &context_key, context, 1); // retain nonatomic
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    send(controller, "addScriptMessageHandler:contentWorld:name:", void, .{ handler, world, string("zaza") });
    // Only the injected main-frame script sees the message handler. Shelf markup needs no script permission.
    const script =
        \\if (location.origin === 'https://library.zaza.invalid') {
        \\  document.addEventListener('click', event => {
        \\    const button = event.target.closest('button[data-action]');
        \\    if (!button) return;
        \\    const message = { action: button.dataset.action };
        \\    if (button.hasAttribute('data-row')) message.row = Number(button.dataset.row);
        \\    window.webkit.messageHandlers.zaza.postMessage(JSON.stringify(message));
        \\  });
        \\}
    ;
    const user_script = send(send(class("WKUserScript"), "alloc", *Id, .{}), "initWithSource:injectionTime:forMainFrameOnly:inContentWorld:", *Id, .{ string(script ++ "\n" ++ @embedFile("library_carousel.js")), @as(isize, 0), true, world });
    defer user_script.release();
    send(controller, "addUserScript:", void, .{user_script});
}

pub fn uninstall(config: *Id) void {
    const controller = send(config, "userContentController", *Id, .{});
    const world = send(class("WKContentWorld"), "defaultClientWorld", *Id, .{});
    send(controller, "removeScriptMessageHandlerForName:contentWorld:", void, .{ string("zaza"), world });
}
