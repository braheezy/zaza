const std = @import("std");
const ini = @import("ini");
const Config = @This();

pub const Action = enum { showFps, quit, recordSession, fastForward, rewind };
const Section = enum { other, settings, shortcuts };
/// Physical key names accepted in zaza.ini.
pub const Key = enum {
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,

    zero,
    one,
    two,
    three,
    four,
    five,
    six,
    seven,
    eight,
    nine,

    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    f13,
    f14,
    f15,
    f16,
    f17,
    f18,
    f19,
    f20,
    f21,
    f22,
    f23,
    f24,
    f25,

    kp_divide,
    kp_multiply,
    kp_subtract,
    kp_add,
    kp_0,
    kp_1,
    kp_2,
    kp_3,
    kp_4,
    kp_5,
    kp_6,
    kp_7,
    kp_8,
    kp_9,
    kp_decimal,
    kp_comma,
    kp_equal,
    kp_enter,

    enter,
    escape,
    tab,
    left_shift,
    right_shift,
    left_control,
    right_control,
    left_alt,
    right_alt,
    left_super,
    right_super,
    menu,
    num_lock,
    caps_lock,
    print,
    scroll_lock,
    pause,
    delete,
    home,
    end,
    page_up,
    page_down,
    insert,
    left,
    right,
    up,
    down,
    backspace,
    space,
    minus,
    equal,
    left_bracket,
    right_bracket,
    backslash,
    semicolon,
    apostrophe,
    comma,
    period,
    slash,
    grave,

    iso_backslash,
    international1,
    international2,
    international3,
    international4,
    international5,
    lang1,
    lang2,

    unknown,
};

pub const Modifiers = struct { ctrl: bool = false, shift: bool = false, alt: bool = false, meta: bool = false };

const Shortcut = struct {
    key: Key,
    mods: Modifiers = .{},

    fn parse(text: []const u8) !?Shortcut {
        if (text.len == 0) return null;
        var parts = std.mem.splitScalar(u8, text, '+');
        var mods: Modifiers = .{};
        while (parts.next()) |part| {
            const token = std.mem.trim(u8, part, " \t");
            if (parts.peek() == null) {
                if (std.ascii.eqlIgnoreCase(token, "Esc")) return .{ .key = .escape, .mods = mods };
                if (token.len == 1 and std.ascii.isDigit(token[0])) return .{ .key = @enumFromInt(@intFromEnum(Key.zero) + @as(usize, token[0] - '0')), .mods = mods };
                inline for (std.meta.fields(Key)) |field| {
                    if (std.ascii.eqlIgnoreCase(token, field.name)) return .{ .key = @enumFromInt(field.value), .mods = mods };
                }
                return error.InvalidShortcut;
            }
            const flag = if (std.ascii.eqlIgnoreCase(token, "Ctrl"))
                &mods.ctrl
            else if (std.ascii.eqlIgnoreCase(token, "Shift"))
                &mods.shift
            else if (std.ascii.eqlIgnoreCase(token, "Alt"))
                &mods.alt
            else if (std.ascii.eqlIgnoreCase(token, "Meta") or std.ascii.eqlIgnoreCase(token, "Cmd"))
                &mods.meta
            else
                return error.InvalidShortcut;
            if (flag.*) return error.InvalidShortcut;
            flag.* = true;
        }
        return error.InvalidShortcut;
    }
};

show_fps: bool = false,
rewind_seconds: u8 = 10,
shortcuts: std.EnumArray(Action, ?Shortcut) = .init(.{
    .rewind = .{ .key = .backspace },
    .fastForward = .{ .key = .tab },
    .showFps = .{ .key = .f3 },
    .recordSession = .{ .key = .grave },
    .quit = .{ .key = .escape },
}),

pub fn action(self: *const Config, key: Key, held: Modifiers) ?Action {
    inline for (std.meta.tags(Action)) |tag| {
        if (self.shortcuts.get(tag)) |binding| {
            if (binding.key == key and std.meta.eql(binding.mods, held)) return tag;
        }
    }
    return null;
}

pub fn load(io: std.Io, allocator: std.mem.Allocator, user_text: []const u8) !Config {
    var config: Config = .{};
    var user_reader = std.Io.Reader.fixed(user_text);
    try config.apply(allocator, &user_reader);
    const file = std.Io.Dir.cwd().openFile(io, "zaza.ini", .{}) catch |err| switch (err) {
        error.FileNotFound => return config.validated(),
        else => return err,
    };
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try config.apply(allocator, &reader.interface);
    return config.validated();
}

fn parse(allocator: std.mem.Allocator, reader: *std.Io.Reader) !Config {
    var config: Config = .{};
    try config.apply(allocator, reader);
    return config.validated();
}

fn apply(config: *Config, allocator: std.mem.Allocator, reader: *std.Io.Reader) !void {
    var parser = ini.parse(allocator, reader, ";#");
    defer parser.deinit();
    var section: Section = .other;
    while (try parser.next()) |record| switch (record) {
        .section => |name| section = if (std.mem.eql(u8, name, "ports.qt")) .settings else if (std.mem.eql(u8, name, "shortcutKey")) .shortcuts else .other,
        .property => |kv| switch (section) {
            .settings => if (std.mem.eql(u8, kv.key, "showFps")) {
                config.show_fps = if (std.mem.eql(u8, kv.value, "1")) true else if (std.mem.eql(u8, kv.value, "0")) false else return error.InvalidShowFps;
            } else if (std.mem.eql(u8, kv.key, "rewindSeconds")) {
                config.rewind_seconds = try std.fmt.parseInt(u8, kv.value, 10);
                if (config.rewind_seconds > 60) return error.InvalidRewindDuration;
            },
            .shortcuts => if (std.meta.stringToEnum(Action, kv.key)) |tag| {
                config.shortcuts.set(tag, try Shortcut.parse(kv.value));
            },
            .other => {},
        },
        .enumeration => {},
    };
}

fn validated(config: Config) !Config {
    const tags = std.meta.tags(Action);
    for (tags, 0..) |tag, index| {
        const binding = config.shortcuts.get(tag) orelse continue;
        for (tags[index + 1 ..]) |other| {
            if (config.shortcuts.get(other)) |candidate| {
                if (std.meta.eql(binding, candidate)) return error.DuplicateShortcut;
            }
        }
    }
    return config;
}

test "mGBA-style project settings match exact shortcuts and allow unbinding" {
    var reader = std.Io.Reader.fixed("[ports.qt]\nshowFps=1\n[shortcutKey]\nshowFps=Ctrl+Shift+F4\nquit=\n");
    const config = try parse(std.testing.allocator, &reader);
    try std.testing.expect(config.show_fps);
    var mods: Modifiers = .{};
    try std.testing.expectEqual(null, config.action(.escape, mods));
    mods.ctrl = true;
    try std.testing.expectEqual(null, config.action(.f4, mods));
    mods.shift = true;
    try std.testing.expectEqual(Action.showFps, config.action(.f4, mods).?);
}

test {
    _ = @import("fps.zig");
}

test "recording shortcut defaults, remapping, unbinding and conflicts" {
    const defaults: Config = .{};
    try std.testing.expectEqual(Action.recordSession, defaults.action(.grave, .{}).?);
    try std.testing.expectEqual(null, defaults.action(.grave, .{ .shift = true }));
    var reader = std.Io.Reader.fixed("[shortcutKey]\nrecordSession=Ctrl+R\n");
    const custom = try parse(std.testing.allocator, &reader);
    try std.testing.expectEqual(null, custom.action(.grave, .{}));
    try std.testing.expectEqual(Action.recordSession, custom.action(.r, .{ .ctrl = true }).?);
    reader = .fixed("[shortcutKey]\nrecordSession=\n");
    const disabled = try parse(std.testing.allocator, &reader);
    try std.testing.expectEqual(null, disabled.action(.grave, .{}));
    reader = .fixed("[shortcutKey]\nrecordSession=F3\n");
    try std.testing.expectError(error.DuplicateShortcut, parse(std.testing.allocator, &reader));
}

pub const Speed = enum {
    normal,
    half,
    double,
    fast,

    pub fn effective(selected: Speed, fast_held: bool, paused: bool) Speed {
        if (paused) return .normal;
        return if (fast_held) .fast else selected;
    }

    pub fn cycleFastForward(selected: Speed) Speed {
        return switch (selected) {
            .normal, .half => .double,
            .double => .fast,
            .fast => .normal,
        };
    }

    pub fn label(speed: Speed) []const u8 {
        return switch (speed) {
            .normal => "1x",
            .half => "0.5x",
            .double => "2x",
            .fast => "4x",
        };
    }

    pub fn framesPerTick(speed: Speed) usize {
        return switch (speed) {
            .normal, .half => 1,
            .double => 2,
            .fast => 4,
        };
    }

    pub fn audioRate(speed: Speed) u32 {
        const rate = @import("libzaza").sample_rate;
        return switch (speed) {
            .normal => rate,
            .half => rate / 2,
            .double => rate * 2,
            .fast => 0,
        };
    }
};

test "desktop speed selection, hold override and paused stepping" {
    const config: Config = .{};
    try std.testing.expectEqual(Action.fastForward, config.action(.tab, .{}).?);
    for (std.enums.values(Speed)) |selected| {
        try std.testing.expectEqual(selected, selected.effective(false, false));
        try std.testing.expectEqual(.fast, selected.effective(true, false));
        try std.testing.expectEqual(.normal, selected.effective(true, true));
        try std.testing.expectEqual(.normal, selected.effective(false, true));
    }
    var selected: Speed = .normal;
    for ([_]Speed{ .double, .fast, .normal }, [_]usize{ 2, 4, 1 }, [_]u32{ 65536, 0, 32768 }) |next, frames, rate| {
        selected = selected.cycleFastForward();
        try std.testing.expectEqual(next, selected);
        try std.testing.expectEqual(frames, selected.framesPerTick());
        try std.testing.expectEqual(rate, selected.audioRate());
    }
    try std.testing.expectEqual(.double, Speed.half.cycleFastForward());
}

test "rewind buffer and shortcut can be configured or disabled" {
    var reader = std.Io.Reader.fixed("[ports.qt]\nrewindSeconds=0\n[shortcutKey]\nrewind=F8\n");
    const config = try parse(std.testing.allocator, &reader);
    try std.testing.expectEqual(@as(u8, 0), config.rewind_seconds);
    try std.testing.expectEqual(Action.rewind, config.action(.f8, .{}).?);
    try std.testing.expectEqual(null, config.action(.backspace, .{}));
    reader = .fixed("[ports.qt]\nrewindSeconds=61\n");
    try std.testing.expectError(error.InvalidRewindDuration, parse(std.testing.allocator, &reader));
}
