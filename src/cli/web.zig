//! Package the stock player without a runtime dependency on Zig or a network.
const std = @import("std");
const gba = @import("libzaza");
const Zip = @import("../desktop/zip_writer.zig");
const Io = std.Io;
const eql = std.mem.eql;

pub const usage = "zaza-cli web <game.gba> [--output <path>] [--title <text>] [--zip] [--serve]\n";
const help = usage ++
    "Create a static player in a new directory named after the ROM.\n" ++
    "  --output <path>  Choose a new directory or ZIP path\n" ++
    "  --title <text>   Set the page title (default: ROM filename without extension)\n" ++
    "  --zip            Write a ZIP instead of a directory\n" ++
    "  --serve          Preview locally until Ctrl+C\n";

const Asset = struct {
    name: []const u8,
    bytes: []const u8,
    mime: []const u8 = "text/plain; charset=utf-8",
};

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len == 1 and eql(u8, args[0], "--help")) return std.debug.print("{s}", .{help});
    generate(init, args) catch |err| {
        if (err == error.InvalidArguments) std.debug.print("{s}", .{help});
        if (err == error.PathAlreadyExists) std.debug.print("Output already exists. Choose a new path with --output.\n", .{});
        return err;
    };
}

fn generate(init: std.process.Init, args: []const [:0]const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    var output: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var zip = false;
    var serve = false;
    if (args.len == 0 or !std.ascii.eqlIgnoreCase(std.fs.path.extension(args[0]), ".gba")) return error.InvalidArguments;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eql(u8, flag, "--zip") and !zip) {
            zip = true;
        } else if (eql(u8, flag, "--serve") and !serve) {
            serve = true;
        } else {
            const option = if (eql(u8, flag, "--title")) &title else if (eql(u8, flag, "--output")) &output else return error.InvalidArguments;
            i += 1;
            if (option.* != null or i == args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.InvalidArguments;
            option.* = args[i];
        }
    }

    const stem = std.fs.path.stem(args[0]);
    const base = std.mem.trimEnd(u8, output orelse stem, "/");
    if (base.len == 0 or eql(u8, base, ".") or eql(u8, base, "..")) return error.InvalidArguments;
    const path = if (zip and !std.ascii.eqlIgnoreCase(std.fs.path.extension(base), ".zip"))
        try std.fmt.allocPrint(a, "{s}.zip", .{base})
    else
        base;
    const rom = try Io.Dir.cwd().readFileAlloc(io, args[0], a, .limited(gba.max_rom_size));
    try gba.validateRom(rom);
    var text = title orelse stem;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidTitle;
    inline for (.{ .{ "&", "&amp;" }, .{ "<", "&lt;" }, .{ ">", "&gt;" } }) |pair|
        text = try std.mem.replaceOwned(u8, a, text, pair[0], pair[1]);
    const page = try std.mem.replaceOwned(u8, a, @embedFile("index.html"), "Game Boy Advance Player", text);
    const files = [_]Asset{
        .{ .name = "index.html", .bytes = page, .mime = "text/html; charset=utf-8" },
        .{ .name = "game.gba", .bytes = rom, .mime = "application/octet-stream" },
        .{ .name = "zaza.wasm", .bytes = @embedFile("zaza.wasm"), .mime = "application/wasm" },
        .{ .name = "zaza.mjs", .bytes = @embedFile("zaza.mjs"), .mime = "text/javascript" },
        .{ .name = "LICENSE", .bytes = @embedFile("LICENSE") },
        .{ .name = "NOTICE", .bytes = @embedFile("NOTICE") },
        .{ .name = "THIRD_PARTY_NOTICES", .bytes = @embedFile("THIRD_PARTY_NOTICES") },
    };
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    if (zip) {
        var file = try cwd.createFileAtomic(io, path, .{ .replace = false });
        defer file.deinit(io);
        var archive: Zip = .{ .a = a, .io = io, .file = file.file };
        for (files) |asset| try archive.add(asset.name, .{ .bytes = asset.bytes });
        try archive.finish();
        try file.link(io);
    } else {
        try cwd.createDir(io, path, .default_dir);
        errdefer cwd.deleteTree(io, path) catch {};
        const dir = try cwd.openDir(io, path, .{});
        defer dir.close(io);
        for (files) |asset| try dir.writeFile(io, .{ .sub_path = asset.name, .data = asset.bytes, .flags = .{ .exclusive = true } });
    }
    std.debug.print("Created {s}\n", .{path});
    if (serve) try preview(io, &files);
}

fn preview(io: Io, files: []const Asset) !void {
    var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 8000);
    var listener = address.listen(io, .{ .reuse_address = true }) catch |err| switch (err) {
        error.AddressInUse => blk: {
            address.setPort(0);
            break :blk try address.listen(io, .{});
        },
        else => return err,
    };
    defer listener.deinit(io);
    std.debug.print("Preview at http://127.0.0.1:{d}/ (Ctrl+C to stop)\n", .{listener.socket.address.getPort()});
    var clients: Io.Group = .init;
    defer clients.cancel(io);
    while (true) clients.async(io, respond, .{ io, try listener.accept(io), files });
}

// Only serve the exact bytes we packaged. Never resolve a request as a local path.
fn respond(io: Io, stream: Io.net.Stream, files: []const Asset) void {
    defer stream.close(io);
    var in: [8192]u8 = undefined;
    var out: [4096]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    if (request.head.method != .GET and request.head.method != .HEAD)
        return request.respond("", .{ .status = .method_not_allowed, .keep_alive = false }) catch {};
    const path = std.mem.sliceTo(request.head.target, '?');
    if (path.len > 0 and path[0] == '/') {
        const name = if (path.len == 1) "index.html" else path[1..];
        for (files) |asset| {
            if (!eql(u8, asset.name, name)) continue;
            return request.respond(asset.bytes, .{ .keep_alive = false, .extra_headers = &.{
                .{ .name = "content-type", .value = asset.mime },
                .{ .name = "cache-control", .value = "no-store" },
            } }) catch {};
        }
    }
    request.respond("", .{ .status = .not_found, .keep_alive = false }) catch {};
}
