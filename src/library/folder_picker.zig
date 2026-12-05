//! Controller folder selection for the macOS game library.
const std = @import("std");
const objc = @import("objc");
const Gamepad = @import("../desktop/gamepad.zig");
const dialog = @import("../desktop/windows/web_dialog.zig");
const input = @import("libzaza").input;
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;

pub const Mode = enum { desktop, controller };

pub fn choose(allocator: std.mem.Allocator, io: std.Io, pad: *const Gamepad, mode: Mode, current: ?[:0]const u8) !?[:0]const u8 {
    if (mode == .desktop) {
        const Panel = objc.objc.ExternClass("NSOpenPanel", Id, objc.foundation.ObjectInterface, &.{});
        const panel = send(Panel.class(), "openPanel", *Id, .{});
        send(panel, "setCanChooseDirectories:", void, .{true});
        send(panel, "setCanChooseFiles:", void, .{false});
        send(panel, "setPrompt:", void, .{string("Use Library Folder")});
        if (send(panel, "runModal", isize, .{}) != 1) return null;
        const url = send(panel, "URL", *objc.foundation.URL, .{});
        return try allocator.dupeZ(u8, std.mem.span(url.fileSystemRepresentation()));
    }
    const Manager = objc.objc.ExternClass("NSFileManager", Id, objc.foundation.ObjectInterface, &.{});
    const manager = send(Manager.class(), "defaultManager", *Id, .{});
    const home = send(manager, "homeDirectoryForCurrentUser", *objc.foundation.URL, .{});
    var picker: Picker = .{
        .io = io,
        .pad = pad,
        .path = current orelse std.mem.span(home.fileSystemRepresentation()),
        .previous = (Gamepad.Layout{}).map(pad.physical().held).buttons,
    };
    defer picker.listing.deinit();
    _ = try dialog.runWithAction(null, picker.listing.allocator(), "Choose Library Folder", .{ .width = 590, .height = 440 }, @embedFile("folder_picker.html"), "use-folder", &picker, Picker.navigate, Picker.poll) orelse return null;
    if (!picker.readable) return null;
    return try allocator.dupeZ(u8, picker.path);
}

const Picker = struct {
    io: std.Io,
    pad: *const Gamepad,
    path: []const u8,
    names: []const []const u8 = &.{},
    listing: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    readable: bool = false,
    previous: input.Buttons,

    fn navigate(self: *Picker, request: []const u8, web: *Id) !void {
        var next = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer next.deinit();
        const a = next.allocator();
        const parent = std.mem.eql(u8, request, "parent");
        const path = if (parent)
            try a.dupe(u8, std.fs.path.dirname(self.path) orelse self.path)
        else if (std.mem.eql(u8, request, "load"))
            try a.dupe(u8, self.path)
        else blk: {
            const i = try std.fmt.parseInt(usize, request, 10);
            if (i >= self.names.len) return error.InvalidFolderIndex;
            break :blk try std.fs.path.join(a, &.{ self.path, self.names[i] });
        };
        const children = directories(a, self.io, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const names = children orelse &.{};
        var selected: usize = 0;
        if (parent) {
            const child = std.fs.path.basename(self.path);
            for (names, 0..) |name, i| {
                if (std.mem.eql(u8, name, child)) {
                    selected = i;
                    break;
                }
            }
        }
        var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer out.deinit();
        try out.writer.writeAll("showFolder(");
        try std.json.Stringify.value(.{ .path = path, .names = names, .selected = selected, .readable = children != null, .parent = std.fs.path.dirname(path) != null }, .{}, &out.writer);
        try out.writer.writeAll(")\x00");
        send(web, "evaluateJavaScript:completionHandler:", void, .{ string(@ptrCast(out.written().ptr)), @as(?*Id, null) });
        self.listing.deinit();
        self.listing = next;
        self.path = path;
        self.names = names;
        self.readable = children != null;
    }

    fn poll(self: *Picker, _: u32, focused: bool, web: *Id) !void {
        const buttons = (Gamepad.Layout{}).map(self.pad.physical().held).buttons;
        const pressed = buttons & ~self.previous;
        self.previous = buttons;
        if (!focused or pressed == 0) return;
        inline for (.{ .b, .start, .left, .a, .right, .up, .down }) |button| {
            if (pressed & @as(input.Button, button).mask() != 0) {
                send(web, "evaluateJavaScript:completionHandler:", void, .{ string("folderButton('" ++ @tagName(button) ++ "')"), @as(?*Id, null) });
                return;
            }
        }
    }
};

fn directories(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    const dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |entry| {
        const kind = if (entry.kind == .sym_link or entry.kind == .unknown)
            (dir.statFile(io, entry.name, .{}) catch continue).kind
        else
            entry.kind;
        if (kind == .directory and std.unicode.utf8ValidateSlice(entry.name))
            try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, folderOrder);
    return names.items;
}

fn folderOrder(_: void, a: []const u8, b: []const u8) bool {
    if ((a[0] == '.') != (b[0] == '.')) return b[0] == '.';
    return std.ascii.lessThanIgnoreCase(a, b);
}
