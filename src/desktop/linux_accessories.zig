const std = @import("std");
const gba = @import("libzaza");
const Gate = gba.BattleChipGate;
const Web = @import("windows/web_dialog.zig");
const page = @import("../library/library_page.zig");

const Draft = struct { chip: ?Gate.Selection, level: u8, tilt: gba.Tilt.Axes };

fn slider(w: *std.Io.Writer, id: []const u8, label: []const u8, value: i8, min: i8) !void {
    try w.print(
        \\<label>{s}<input id="{s}" type=range min="{d}" max=100 value="{d}" oninput="this.nextElementSibling.value=this.value"><output>{d}</output></label>
    , .{ label, id, min, value, value });
}

pub fn edit(rom: []const u8, current: ?Gate.Selection, sunlight: ?u8, tilt: ?gba.Tilt.Axes, gyro: bool, device: *@import("linux_controller.zig")) !?Draft {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var html: std.Io.Writer.Allocating = .init(a);
    const w = &html.writer;
    try w.writeAll(
        \\<!doctype html><meta charset=utf-8><style>
        \\body{font:14px system-ui;margin:20px;background:var(--background);color:var(--text)}
        \\label{display:grid;grid-template-columns:90px 1fr 40px;margin:12px 0}
        \\output,footer{text-align:right}select{display:block;width:100%;margin:8px 0 24px}
        \\button{padding:5px 14px}h2{font-size:16px}
        \\</style>
    );
    if (sunlight) |level| try slider(w, "level", "Sunlight", @intCast(level), 0);
    if (tilt) |axes| {
        if (device.tilt_available) {
            try w.print("<p><input type=checkbox id=motion {s}> Controller motion <button id=calibrate onclick=\"this.dataset.reset=1;this.textContent='Center on resume';document.getElementById('motion').checked=true\">Recenter</button></p>", .{if (device.use_tilt) @as([]const u8, "checked") else ""});
        }
        try w.writeAll("<p>With motion off, the right stick overrides these tilt values.</p>");
        try slider(w, "x", "Tilt X", axes.x, -100);
        try slider(w, "y", "Tilt Y", axes.y, -100);
        try w.writeAll("<button onclick=\"for(const id of ['x','y']){const s=document.getElementById(id);s.value=0;s.oninput()}\">Center</button>");
    }
    if (gyro) {
        if (device.gyro_available) try w.print("<p><input type=checkbox id=gyro {s}> Use controller gyroscope</p>", .{if (device.use_gyro) @as([]const u8, "checked") else ""});
        try w.writeAll("<p>Press [ and ] to rotate or use the right stick with the gyroscope off.</p>");
    }
    try w.writeAll("<h2>Chip Gate</h2><select id=chip aria-label='Chip Gate'><option>Disconnected</option>");
    var options: std.ArrayList(?Gate.Selection) = .empty;
    try options.append(a, null);
    for ([_]Gate.Kind{ .original, .progress, .beastForRom(rom) }, [_][]const u8{ "Battle Chip Gate", "Progress Chip Gate", "Beast Link Gate" }) |kind, title| {
        try w.print("<optgroup label=\"{s}\">", .{title});
        var names = std.mem.splitScalar(u8, @import("chip_names.zig").list(kind), '\n');
        var id: u16 = 0;
        while (true) : (id += 1) {
            const name = if (id == 0) "Empty slot" else names.next() orelse break;
            if (name.len == 0) continue;
            const selection: Gate.Selection = .{ .kind = kind, .id = id };
            try options.append(a, selection);
            try w.writeAll(if (current != null and std.meta.eql(current.?, selection)) "<option selected>" else "<option>");
            try page.escaped(w, name);
            try w.print(" (#{d})</option>", .{id});
        }
        try w.writeAll("</optgroup>");
    }
    try w.writeAll(
        \\</select><footer><button onclick="document.title='cancel'">Cancel</button>
        \\<button onclick="apply()">Apply</button></footer>
        \\<script>
        \\function apply(){
        \\ const value=id=>Number(document.getElementById(id)?.value||0);
        \\ document.title='apply:'+JSON.stringify({motion:!!document.getElementById('motion')?.checked,gyro:!!document.getElementById('gyro')?.checked,reset:!!document.getElementById('calibrate')?.dataset.reset,chip:document.getElementById('chip').selectedIndex,level:value('level'),x:value('x'),y:value('y')});
        \\}
        \\</script>
    );
    try w.writeByte(0);
    const reply = try Web.run(a, "Cartridge Accessories", .{ .width = 480, .height = if (tilt != null) 540 else 355 }, @ptrCast(html.written().ptr), "apply:") orelse return null;
    const d = try std.json.parseFromSliceLeaky(struct { motion: bool, gyro: bool, reset: bool, chip: usize, level: u8, x: i8, y: i8 }, a, reply, .{});
    if (d.chip >= options.items.len or d.level > 100 or @abs(d.x) > 100 or @abs(d.y) > 100) return error.InvalidAccessory;
    if (tilt != null and device.tilt_available) {
        if (device.use_tilt != d.motion or d.reset) device.calibration = .{};
        device.use_tilt = d.motion;
    }
    if (gyro and device.gyro_available) device.use_gyro = d.gyro;
    return .{ .chip = options.items[d.chip], .level = d.level, .tilt = .{ .x = d.x, .y = d.y } };
}
