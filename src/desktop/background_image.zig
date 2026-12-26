//! Decode a bounded local still into premultiplied BGRA for presentation over black.
const std = @import("std");
const Image = @This();
const Path = @import("background_path.zig");

width: u32,
height: u32,
pixels: []u8,

pub fn read(a: std.mem.Allocator, io: std.Io, path: *const Path) ![]u8 {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path.slice(), a, .limited(32 * 1024 * 1024));
    errdefer a.free(data);
    if (!std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n") and
        !std.mem.startsWith(u8, data, "\xff\xd8\xff")) return error.InvalidImage;
    return data;
}

fn allocate(a: std.mem.Allocator, width: usize, height: usize) !Image {
    if (width == 0 or height == 0 or width > 8192 or height > 8192 or
        width * height > 16 * 1024 * 1024) return error.InvalidImageSize;
    return .{ .width = @intCast(width), .height = @intCast(height), .pixels = try a.alloc(u8, width * height * 4) };
}

pub fn load(a: std.mem.Allocator, io: std.Io, path: *const Path) !Image {
    const data = try read(a, io, path);
    defer a.free(data);
    if (@import("builtin").os.tag == .macos) return decodeMac(a, data);
    const gtk = @import("windows/gtk.zig");
    try gtk.init();
    const bytes = gtk.api.g_bytes_new(data.ptr, data.len);
    defer gtk.api.g_bytes_unref(bytes);
    const texture = gtk.api.gdk_texture_new_from_bytes(bytes, null) orelse return error.InvalidImage;
    defer gtk.api.g_object_unref(texture);
    const image = try allocate(a, @intCast(gtk.api.gdk_texture_get_width(texture)), @intCast(gtk.api.gdk_texture_get_height(texture)));
    gtk.api.gdk_texture_download(texture, image.pixels.ptr, image.width * 4);
    return image;
}

const Ref = *anyopaque;
extern "CoreFoundation" fn CFDataCreate(?Ref, [*]const u8, isize) ?Ref;
extern "CoreFoundation" fn CFRelease(Ref) void;
extern "CoreGraphics" fn CGDataProviderCreateWithCFData(Ref) ?Ref;
extern "CoreGraphics" fn CGImageCreateWithPNGDataProvider(Ref, ?[*]const f64, bool, u32) ?Ref;
extern "CoreGraphics" fn CGImageCreateWithJPEGDataProvider(Ref, ?[*]const f64, bool, u32) ?Ref;
extern "CoreGraphics" fn CGImageGetWidth(Ref) usize;
extern "CoreGraphics" fn CGImageGetHeight(Ref) usize;
extern "CoreGraphics" fn CGColorSpaceCreateDeviceRGB() ?Ref;
extern "CoreGraphics" fn CGBitmapContextCreate([*]u8, usize, usize, usize, usize, Ref, u32) ?Ref;
extern "CoreGraphics" fn CGContextDrawImage(Ref, @import("objc").core_graphics.Rect, Ref) void;

fn decodeMac(a: std.mem.Allocator, data: []const u8) !Image {
    const bytes = CFDataCreate(null, data.ptr, @intCast(data.len)) orelse return error.OutOfMemory;
    defer CFRelease(bytes);
    const provider = CGDataProviderCreateWithCFData(bytes) orelse return error.InvalidImage;
    defer CFRelease(provider);
    const source = (if (data[0] == 0x89)
        CGImageCreateWithPNGDataProvider(provider, null, false, 0)
    else
        CGImageCreateWithJPEGDataProvider(provider, null, false, 0)) orelse return error.InvalidImage;
    defer CFRelease(source);
    const image = try allocate(a, CGImageGetWidth(source), CGImageGetHeight(source));
    errdefer a.free(image.pixels);
    @memset(image.pixels, 0);
    const space = CGColorSpaceCreateDeviceRGB() orelse return error.OutOfMemory;
    defer CFRelease(space);
    // kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst
    const context = CGBitmapContextCreate(image.pixels.ptr, image.width, image.height, 8, image.width * 4, space, 0x2002) orelse return error.InvalidImage;
    defer CFRelease(context);
    CGContextDrawImage(context, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(image.width), .height = @floatFromInt(image.height) } }, source);
    return image;
}
