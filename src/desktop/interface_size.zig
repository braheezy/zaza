//! Interface sizes are in AppKit points. WebKit supplies the display's backing pixels.
const objc = @import("objc");
const Id = objc.objc.Id;
const Rect = objc.core_graphics.Rect;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;

pub const percentages = [_]usize{ 100, 125, 150 };
const key = "ZazaInterfaceSizePercent";

fn defaults() *Id {
    const Defaults = objc.objc.ExternClass("NSUserDefaults", Id, objc.foundation.ObjectInterface, &.{});
    return send(Defaults.class(), "standardUserDefaults", *Id, .{});
}

pub fn load() usize {
    const saved = send(defaults(), "integerForKey:", isize, .{string(key)});
    for (percentages) |percent| {
        if (saved == percent) return percent;
    }
    return 100;
}

pub fn store(percent: usize) void {
    for (percentages) |allowed| {
        if (allowed == percent) {
            send(defaults(), "setInteger:forKey:", void, .{ @as(isize, @intCast(percent)), string(key) });
            return;
        }
    }
}

/// Enlarge the content and its window together until the active screen is full.
pub fn sizePanel(panel: *Id, web: *Id) void {
    const zoom = @as(f64, @floatFromInt(load())) / 100.0;
    send(web, "setPageZoom:", void, .{zoom});
    var content = send(web, "bounds", Rect, .{});
    content.size.width = @round(content.size.width * zoom);
    content.size.height = @round(content.size.height * zoom);
    var frame = send(panel, "frameRectForContentRect:", Rect, .{content});
    if (objc.app_kit.Screen.mainScreen()) |screen| {
        const visible = send(screen, "visibleFrame", Rect, .{});
        frame.size.width = @min(visible.size.width, frame.size.width);
        frame.size.height = @min(visible.size.height, frame.size.height);
        frame.origin.x = visible.origin.x + @floor((visible.size.width - frame.size.width) / 2);
        frame.origin.y = visible.origin.y + @floor((visible.size.height - frame.size.height) / 2);
    }
    send(panel, "setFrame:display:", void, .{ frame, false });
}
