//! Mach owns the display connections. Submit focus requests on its next tick.
const std = @import("std");
var pending: ?[:0]const u8 = null;

pub fn request(token: [:0]const u8) void {
    pending = token;
}

pub fn x11(comptime c: type, lib: anytype, x: anytype) void {
    if (pending == null) return;
    pending = null;
    var event = std.mem.zeroes(c.XEvent);
    event.xclient.type = c.ClientMessage;
    event.xclient.window = x.window;
    event.xclient.message_type = lib.XInternAtom(x.display, "_NET_ACTIVE_WINDOW", c.False);
    event.xclient.format = 32;
    event.xclient.data.l[0] = 2; // EWMH window switcher
    _ = lib.XSendEvent(x.display, x.root_window, c.False, c.SubstructureRedirectMask | c.SubstructureNotifyMask, &event);
}

pub fn Wayland(comptime c: type) type {
    return struct {
        var manager: ?*c.struct_wl_proxy = null;
        // xdg-activation-v1, version 1. GTK requests the token on the
        // originating seat. Only the target can supply its own wl_surface.
        var types = [_][*c]const c.struct_wl_interface{ null, null };
        const methods = [_]c.struct_wl_message{
            .{ .name = "destroy", .signature = "", .types = &types },
            .{ .name = "get_activation_token", .signature = "n", .types = &types },
            .{ .name = "activate", .signature = "so", .types = &types },
        };
        const interface = c.struct_wl_interface{ .name = "xdg_activation_v1", .version = 1, .method_count = methods.len, .methods = &methods };
        pub fn bind(registry: ?*c.struct_wl_registry, name: u32) void {
            manager = @ptrCast(c.wl_registry_bind(registry, name, &interface, 1));
        }
        pub fn poll(lib: anytype, surface: anytype) void {
            const token = pending orelse return;
            pending = null;
            if (token.len == 0) return;
            var args = [_]c.union_wl_argument{ .{ .s = token.ptr }, .{ .o = @ptrCast(surface) } };
            _ = lib.wl_proxy_marshal_array_flags(manager orelse return, 2, null, 1, 0, &args);
        }
    };
}

// libdecor's GTK plugin initializes GTK 3 in the player, which crashes
// GTK 4 when a dialog opens. Select the sibling Cairo plugin for the
// duration of libdecor_new only. Respect an explicit plugin directory.
const DlInfo = extern struct { path: [*:0]const u8, base: ?*anyopaque, symbol: ?[*:0]const u8, address: ?*anyopaque };
extern "c" fn dladdr(*const anyopaque, *DlInfo) c_int;
extern "c" fn mkdtemp([*:0]u8) ?[*:0]u8;
extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;
extern "c" fn unsetenv([*:0]const u8) c_int;

pub fn decorations(create: anytype, display: anytype, listener: anytype) @TypeOf(create(display, listener)) {
    const key = "LIBDECOR_PLUGIN_DIR";
    if (std.c.getenv(key) != null) return create(display, listener);
    var info: DlInfo = undefined;
    if (dladdr(@ptrCast(create), &info) == 0) return create(display, listener);
    const dir = std.fs.path.dirname(std.mem.span(info.path)) orelse return create(display, listener);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cairo = std.fmt.bufPrintZ(&path, "{s}/libdecor/plugins-1/libdecor-cairo.so", .{dir}) catch return create(display, listener);
    var tmp = "/tmp/zaza-decor-XXXXXX".*;
    const folder = mkdtemp(&tmp) orelse return create(display, listener);
    defer _ = std.c.rmdir(folder);
    var buf: [80]u8 = undefined;
    const link = std.fmt.bufPrintZ(&buf, "{s}/libdecor-cairo.so", .{folder}) catch unreachable;
    if (std.c.symlink(cairo, link) != 0) return create(display, listener);
    defer _ = std.c.unlink(link);
    if (setenv(key, folder, 0) != 0) return create(display, listener);
    defer _ = unsetenv(key);
    return create(display, listener);
}
