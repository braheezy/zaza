//! Native-resolution comparisons for exploration batches and execution histories.
const std = @import("std");
const video = @import("libzaza").video;
const png = @import("../media/png.zig");
const drawLabel = @import("../desktop/fps.zig").drawLabelAt;
const Sheet = @This();

const gap = 8;
const Header = [12][video.width / 2]video.Rgb;
const header_height = 2 * @typeInfo(Header).array.len;
const pitch_x = video.width + gap;
const pitch_y = video.height + header_height + gap;
const background: video.Rgb = .{ .red = 15, .green = 21, .blue = 30 };
const bar: video.Rgb = .{ .red = 35, .green = 46, .blue = 62 };
const white: video.Rgb = .{ .red = 241, .green = 246, .blue = 252 };
const accent: video.Rgb = .{ .red = 102, .green = 226, .blue = 211 };

const Panel = struct {
    header: Header,
    frame: video.Frame,

    fn label(self: *Panel, id: ?usize, elapsed: u64, changed: usize) void {
        for (&self.header) |*line| @memset(line, bar);
        if (id == 0) {
            drawLabel(&self.header, "START", 4, 2, bar, accent);
            return;
        }
        var buffer: [32]u8 = undefined;
        const title = if (id) |number| std.fmt.bufPrint(&buffer, "ID {d}", .{number}) catch unreachable else "FRAME";
        drawLabel(&self.header, title, 4, 2, bar, accent);
        const stats = std.fmt.bufPrint(&buffer, "{d}F  {d}Px", .{ elapsed, changed }) catch unreachable;
        drawLabel(&self.header, stats, video.width / 2 - 4 - stats.len * 4, 2, bar, white);
    }
};

width: u32,
height: u32,
columns: usize,
panels: []const Panel,

pub fn row(self: Sheet, y: usize, out: []video.Rgb) void {
    @memset(out, background);
    if (y < gap) return;
    const local = (y - gap) % pitch_y;
    if (local >= header_height + video.height) return;
    const first = (y - gap) / pitch_y * self.columns;
    for (self.panels[first..@min(self.panels.len, first + self.columns)], 0..) |*panel, col| {
        const dest = out[gap + col * pitch_x ..][0..video.width];
        if (local < header_height) {
            for (dest, 0..) |*pixel, x| pixel.* = panel.header[local / 2][x / 2];
        } else {
            @memcpy(dest, &panel.frame[local - header_height]);
        }
    }
}

pub fn write(init: std.process.Init, path: []const u8, diff: bool, active: anytype, results: anytype) !void {
    if (results.len == 0) return error.NoCandidates;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".png")) return error.ExpectedPng;
    const panels = try init.gpa.alloc(Panel, results.len + 1);
    defer init.gpa.free(panels);
    try active.machine.snapshotFrame(&panels[0].frame);
    panels[0].label(0, 0, 0);
    for (results, panels[1..], 1..) |candidate, *panel, id| {
        try candidate.machine.snapshotFrame(&panel.frame);
        const changed = compare(&panels[0].frame, &panel.frame, diff);
        panel.label(id, candidate.frame - active.frame, changed);
    }
    try save(init, path, panels);
}

pub fn writeHistory(init: std.process.Init, path: []const u8, diff: bool, samples: []const @import("keyframes.zig").Sample) !void {
    if (samples.len == 0) return error.NoKeyframes;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".png")) return error.ExpectedPng;
    const panels = try init.gpa.alloc(Panel, samples.len);
    defer init.gpa.free(panels);
    for (samples, panels, 0..) |sample, *panel, i| {
        panel.frame = sample.pixels.*;
        if (i == 0) {
            panel.label(0, 0, 0);
        } else {
            const changed = compare(samples[i - 1].pixels, &panel.frame, diff);
            panel.label(null, sample.elapsed, changed);
        }
    }
    try save(init, path, panels);
}

fn compare(reference: *const video.Frame, frame: *video.Frame, diff: bool) usize {
    var changed: usize = 0;
    for (reference, frame) |*before, *after| {
        for (before, after) |a, *b| {
            if (std.meta.eql(a, b.*)) {
                if (diff) b.* = .{ .red = b.red / 3, .green = b.green / 3, .blue = b.blue / 3 };
            } else {
                changed += 1;
                if (diff) b.* = .{ .red = 128 + b.red / 2, .green = 64 + b.green / 2, .blue = b.blue / 2 };
            }
        }
    }
    return changed;
}

fn save(init: std.process.Init, path: []const u8, panels: []const Panel) !void {
    var columns: usize = 1;
    while (columns * columns < panels.len) columns += 1;
    const rows = std.math.divCeil(usize, panels.len, columns) catch unreachable;
    const sheet: Sheet = .{
        .width = @intCast(gap + columns * pitch_x),
        .height = @intCast(gap + rows * pitch_y),
        .columns = columns,
        .panels = panels,
    };
    var file = try std.Io.Dir.cwd().createFileAtomic(init.io, path, .{ .replace = false });
    defer file.deinit(init.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(init.io, &buffer);
    try png.writeRows(&writer.interface, init.gpa, sheet);
    try writer.interface.flush();
    try file.link(init.io);
}
