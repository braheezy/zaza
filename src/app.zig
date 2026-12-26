const std = @import("std");
const cartridge = @import("cartridge/cartridge.zig");
pub const std_options = @import("cli/logging.zig").options;

pub fn main(init: std.process.Init) !void {
    defer @import("libzaza").releaseThreadCache();
    var args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    var options: cartridge.Options = .{};
    var volume: ?u8 = null;
    var replay: ?[]const u8 = null;
    var audio_stats = false;
    var new_window = false;
    var threaded_video = false;
    while (args.len != 0) {
        if (try options.take(&args)) continue;
        if (@import("builtin").os.tag == .linux and std.mem.eql(u8, args[0], "--replay") and args.len >= 2) {
            replay = args[1];
            args = args[2..];
        } else if (@import("builtin").os.tag == .linux and std.mem.eql(u8, args[0], "--audio-stats")) {
            audio_stats = true;
            args = args[1..];
        } else if (std.mem.eql(u8, args[0], "--threaded-video")) {
            threaded_video = true;
            args = args[1..];
        } else if (std.mem.eql(u8, args[0], "--new-window")) {
            new_window = true;
            args = args[1..];
        } else if (std.mem.eql(u8, args[0], "--mute")) {
            volume = 0;
            args = args[1..];
        } else if (std.mem.eql(u8, args[0], "--volume") and args.len >= 2) {
            volume = try std.fmt.parseInt(u8, args[1], 10);
            if (volume.? > 100) return error.InvalidVolume;
            args = args[2..];
        } else break;
    }
    const worker = if (threaded_video) try @import("libzaza").VideoWorker.start(init.io, init.gpa) else null;
    defer if (worker) |w| w.stop();
    if (@import("builtin").os.tag == .linux) {
        if (worker) |w| w.bind();
        defer if (worker) |w| w.unbind();
        const linux = @import("desktop/linux.zig");
        if (args.len == 1 and std.mem.eql(u8, args[0], "--resume-last") and replay == null and std.meta.eql(options, cartridge.Options{}))
            return linux.play(init, options, null, volume, audio_stats, null, .resume_last);
        if (args.len == 2 and std.mem.eql(u8, args[0], "--export-backup")) return linux.backup(init, args[1], false);
        if (args.len == 3 and std.mem.eql(u8, args[0], "--restore-backup") and std.mem.eql(u8, args[2], "--replace")) return linux.backup(init, args[1], true);
        if (args.len == 1 and std.mem.eql(u8, args[0], "--settings")) return linux.settingsWindow(init);
        const bundle = args.len == 1 and std.ascii.endsWithIgnoreCase(args[0], ".zip");
        if ((bundle and options.save.path != null) or (replay != null and (args.len != 1 or options.save.path != null)) or args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-")) or (args.len == 0 and options.save.path != null)) {
            std.debug.print("Usage: zaza [--new-window] [--threaded-video] [--bios file] [--boot] [--save file] [--save-type type] [--rtc on|off] [--rtc-start seconds] [--mute | --volume 0..100] [--audio-stats] [game.gba | replay.zip]\n       zaza --replay replay.zip game.gba\n       zaza --resume-last\n       zaza --settings\n       zaza --export-backup backup.zip\n       zaza --restore-backup backup.zip --replace\n", .{});
            if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) return;
            if (args.len == 0) std.debug.print("--save requires a game path. Each library game uses its own save.\n", .{});
            return error.InvalidArguments;
        }
        if (bundle and replay == null) return linux.openReplay(init, options, args[0], volume, audio_stats);
        return linux.play(init, options, if (args.len == 0) null else args[0], volume, audio_stats, replay, if (new_window) .library else .automatic);
    }
    if (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))) {
        std.debug.print("Usage: zaza [--new-window] [--threaded-video] [--bios file] [--boot] [--save file] [--save-type type] [--rtc on|off] [--rtc-start seconds] [--mute | --volume 0..100] [game.gba | replay.zip]\n", .{});
        if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) return;
        return error.InvalidArguments;
    }
    try @import("desktop/desktop.zig").play(init, options, if (args.len == 1) args[0] else null, volume, new_window, worker);
}
