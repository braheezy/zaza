//! Native drops for the single Mach window owned by each Linux player process.
//! Both backends run on the thread that pumps core.tick. Defer opening files
//! until the next command loop, outside the window lock and protocol callbacks.
const std = @import("std");
const linux = std.os.linux;
const mime = "text/uri-list";
const capacity = 16 * 1024;
var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
var pending: ?[]const u8 = null;

pub const Kind = enum { rom, replay };
pub fn kind(path: []const u8) ?Kind {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    if (std.ascii.endsWithIgnoreCase(path, ".gba")) return .rom;
    if (std.ascii.endsWithIgnoreCase(path, ".zip") or std.ascii.endsWithIgnoreCase(path, ".bk2")) return .replay;
    return null;
}

pub fn ready() bool {
    return pending != null;
}

pub fn take() ?[]const u8 {
    defer pending = null;
    return pending;
}

fn decode(list: []const u8, buf: []u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    var result: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        if (result != null or !std.ascii.startsWithIgnoreCase(line, "file:/")) return null;
        var path = line[5..];
        if (std.mem.startsWith(u8, path, "//")) {
            path = path[2..];
            const slash = std.mem.indexOfScalar(u8, path, '/') orelse return null;
            if (slash != 0 and !std.ascii.eqlIgnoreCase(path[0..slash], "localhost")) return null;
            path = path[slash..];
        }
        var n: usize = 0;
        while (path.len != 0) {
            if (n == buf.len) return null;
            switch (path[0]) {
                '#', '?' => return null,
                '%' => {
                    if (path.len < 3) return null;
                    const hi = std.fmt.charToDigit(path[1], 16) catch return null;
                    const lo = std.fmt.charToDigit(path[2], 16) catch return null;
                    buf[n] = hi << 4 | lo;
                    path = path[3..];
                },
                else => {
                    buf[n] = path[0];
                    path = path[1..];
                },
            }
            n += 1;
        }
        if (kind(buf[0..n]) == null) return null;
        result = buf[0..n];
    }
    return result;
}

fn submit(bytes: []const u8) bool {
    if (ready()) return false;
    pending = decode(bytes, &path_buf);
    return ready();
}

test "Linux drops accept one local cartridge or replay and decode file URLs once" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/tmp/a +%23.GBA", decode("# note\r\nfile:///tmp/a%20+%2523.GBA\r\n", &buf).?);
    try std.testing.expectEqualStrings("/a#b.ZIP", decode("file://localhost/a%23b.ZIP", &buf).?);
    try std.testing.expectEqualStrings("/a b.BK2", decode("file:///a%20b.BK2", &buf).?);
    for ([_][]const u8{ "", "https://host/a.zip", "file://host/a.gba", "file:///a.gba\nfile:///b.gba", "file:/x.ips", "file:/a%00.gba", "file:/a%zz.gba", "file:/a.gba?x.zip", "file:/a.gba/" }) |bad|
        try std.testing.expect(decode(bad, &buf) == null);
    try std.testing.expect(decode("file:/long.gba", buf[0..4]) == null);
}

// Use Mach's translated headers and dynamically loaded Xlib functions.
pub fn X11(comptime c: type) type {
    return struct {
        const Atom = c.Atom;
        const Atoms = struct {
            XdndAware: Atom,
            XdndEnter: Atom,
            XdndPosition: Atom,
            XdndStatus: Atom,
            XdndLeave: Atom,
            XdndDrop: Atom,
            XdndFinished: Atom,
            XdndSelection: Atom,
            XdndTypeList: Atom,
            XdndActionCopy: Atom,
            ZAZA_DROP: Atom,
        };
        var atoms: Atoms = undefined;
        var uri: Atom = 0;
        var source: c.Window = 0;
        var accepts = false;
        var waiting = false;

        pub fn init(lib: anytype, display: *c.Display, window: c.Window) void {
            inline for (std.meta.fields(Atoms)) |f| @field(atoms, f.name) = lib.XInternAtom(display, f.name, 0);
            uri = lib.XInternAtom(display, mime, 0);
            const version: c_ulong = 5;
            _ = lib.XChangeProperty(display, window, atoms.XdndAware, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&version), 1);
        }

        fn property(lib: anytype, display: *c.Display, window: c.Window, types: bool) bool {
            var actual: Atom = 0;
            var format: c_int = 0;
            var count: c_ulong = 0;
            var left: c_ulong = 0;
            var data: [*c]u8 = null;
            const target = if (types) atoms.XdndTypeList else atoms.ZAZA_DROP;
            const expected = if (types) c.XA_ATOM else uri;
            if (lib.XGetWindowProperty(display, window, target, 0, capacity / 4, @intFromBool(!types), expected, &actual, &format, &count, &left, &data) != 0 or data == null) return false;
            defer _ = lib.XFree(data);
            if (left != 0 or actual != expected) return false;
            if (types) {
                const items: [*]const Atom = @ptrCast(@alignCast(data));
                return format == 32 and std.mem.indexOfScalar(Atom, items[0..count], uri) != null;
            }
            return format == 8 and submit(data[0..count]);
        }

        fn reply(lib: anytype, x: anytype, message: Atom, ok: bool) void {
            var event = std.mem.zeroes(c.XEvent);
            event.xclient.type = c.ClientMessage;
            event.xclient.window = source;
            event.xclient.message_type = message;
            event.xclient.format = 32;
            event.xclient.data.l[0] = @bitCast(x.window);
            event.xclient.data.l[1] = @intFromBool(ok);
            if (message == atoms.XdndStatus) event.xclient.data.l[1] |= 2;
            if (ok) event.xclient.data.l[if (message == atoms.XdndStatus) @as(usize, 4) else 2] = @bitCast(atoms.XdndActionCopy);
            _ = lib.XSendEvent(x.display, source, 0, 0, &event);
        }

        pub fn handle(lib: anytype, x: anytype, event: *const c.XEvent) bool {
            if (event.type == c.SelectionNotify and event.xselection.selection == atoms.XdndSelection and waiting) {
                waiting = false;
                const ok = event.xselection.requestor == x.window and event.xselection.property == atoms.ZAZA_DROP and property(lib, x.display, x.window, false);
                reply(lib, x, atoms.XdndFinished, ok);
                source = 0;
                return true;
            }
            if (event.type != c.ClientMessage or event.xclient.format != 32 or event.xclient.window != x.window) return false;
            const msg = event.xclient.message_type;
            const words = event.xclient.data.l;
            const sender: c.Window = @bitCast(words[0]);
            if (msg == atoms.XdndEnter and sender != 0) {
                source = sender;
                waiting = false;
                accepts = if (words[1] & 1 != 0) property(lib, x.display, source, true) else std.mem.indexOfScalar(c_long, words[2..5], @bitCast(uri)) != null;
            } else if (sender != source or source == 0) return false else if (msg == atoms.XdndPosition) {
                reply(lib, x, atoms.XdndStatus, accepts and !ready());
            } else if (msg == atoms.XdndLeave) {
                if (!waiting) source = 0;
            } else if (msg == atoms.XdndDrop) {
                if (accepts and !ready()) {
                    waiting = true;
                    _ = lib.XConvertSelection(x.display, atoms.XdndSelection, uri, atoms.ZAZA_DROP, x.window, @bitCast(words[2]));
                } else {
                    reply(lib, x, atoms.XdndFinished, false);
                    source = 0;
                }
            } else return false;
            return true;
        }
    };
}

// Wayland delivers both clipboard and drag offers to the data device. Only
// request bytes after a drop, and read them without blocking the frame loop.
pub fn Wayland(comptime c: type) type {
    return struct {
        const Device = ?*c.wl_data_device;
        const Offer = ?*c.wl_data_offer;
        const Context = ?*anyopaque;
        var offered: Offer = null;
        var has_uri = false;
        var drag: Offer = null;
        var transfer: Offer = null;
        var fd: i32 = -1;
        var bytes: [capacity + 1]u8 = undefined;
        var used: usize = 0;
        var ticks: usize = 0;

        pub fn init(lib: anytype, manager: ?*c.wl_data_device_manager, seat: ?*c.wl_seat) void {
            if (manager == null or seat == null) return;
            // The get_data_device constructor takes a null new_id followed by
            // the seat. Mach's variadic shim stops at the first null argument.
            var args = [_]c.union_wl_argument{ .{ .o = null }, .{ .o = @ptrCast(seat) } };
            const device: Device = @ptrCast(lib.wl_proxy_marshal_array_flags(
                @ptrCast(manager),
                c.WL_DATA_DEVICE_MANAGER_GET_DATA_DEVICE,
                lib.wl_data_device_interface,
                c.wl_data_device_manager_get_version(manager),
                0,
                &args,
            ) orelse return);
            _ = c.wl_data_device_add_listener(device, &listener, null);
        }

        const listener: c.wl_data_device_listener = .{
            .data_offer = offer,
            .enter = enter,
            .leave = leave,
            .motion = motion,
            .drop = drop,
            .selection = selection,
        };
        const types: c.wl_data_offer_listener = .{ .offer = offeredType, .source_actions = action, .action = action };

        fn offer(_: Context, _: Device, id: Offer) callconv(.c) void {
            offered = id;
            has_uri = false;
            _ = c.wl_data_offer_add_listener(id, &types, null);
        }

        fn offeredType(_: Context, id: Offer, value: [*c]const u8) callconv(.c) void {
            if (id == offered and std.mem.eql(u8, std.mem.span(value), mime)) has_uri = true;
        }

        fn action(_: Context, _: Offer, _: u32) callconv(.c) void {}
        fn motion(_: Context, _: Device, _: u32, _: c.wl_fixed_t, _: c.wl_fixed_t) callconv(.c) void {}

        fn selection(_: Context, _: Device, id: Offer) callconv(.c) void {
            if (id == offered) offered = null;
            if (id != null) c.wl_data_offer_destroy(id);
        }

        fn enter(_: Context, _: Device, serial: u32, _: ?*c.wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, id: Offer) callconv(.c) void {
            if (id == null) return;
            const ok = id == offered and has_uri and transfer == null and !ready();
            offered = null;
            if (c.wl_data_offer_get_version(id) >= 3)
                c.wl_data_offer_set_actions(id, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
            c.wl_data_offer_accept(id, serial, if (ok) mime else null);
            if (ok) drag = id else c.wl_data_offer_destroy(id);
        }

        fn leave(_: Context, _: Device) callconv(.c) void {
            if (drag) |id| c.wl_data_offer_destroy(id);
            drag = null;
        }

        fn drop(_: Context, _: Device) callconv(.c) void {
            const id = drag orelse return;
            drag = null;
            var pipe: [2]i32 = undefined;
            if (linux.pipe2(&pipe, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) {
                c.wl_data_offer_destroy(id);
                return;
            }
            c.wl_data_offer_receive(id, mime, pipe[1]);
            _ = linux.close(pipe[1]);
            transfer = id;
            fd = pipe[0];
            used = 0;
            ticks = 0;
        }

        pub fn poll() void {
            const id = transfer orelse return;
            ticks += 1;
            while (ticks < 300 and used < bytes.len) {
                const n = linux.read(fd, bytes[used..].ptr, bytes.len - used);
                switch (linux.errno(n)) {
                    .AGAIN => return,
                    .INTR => continue,
                    .SUCCESS => {
                        if (n == 0) {
                            if (submit(bytes[0..used]) and c.wl_data_offer_get_version(id) >= 3) c.wl_data_offer_finish(id);
                            break;
                        }
                        used += n;
                    },
                    else => break,
                }
            }
            _ = linux.close(fd);
            c.wl_data_offer_destroy(id);
            transfer = null;
        }
    };
}
