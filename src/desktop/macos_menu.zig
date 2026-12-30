//! AppKit owns menu tracking, key equivalents and the file chooser on the main thread.
const std = @import("std");
const objc = @import("objc");
const ns = objc.foundation;
const Id = objc.objc.Id;
const Class = objc.objc.Class;
const Settings = @import("scoped_settings.zig");
const Prefs = @import("preferences.zig");
const InterfaceSize = @import("interface_size.zig");
const Selector = *opaque {};
const send = objc.objc.msgSend;
const string = ns.String.stringWithUTF8String;

pub const Action = enum(isize) {
    audio_settings,
    retry_audio,
    preview_volume,
    scan_card,
    battle_chip_gate,
    progress_chip_gate,
    beast_link_gate,
    toggle_tilt_pad,
    toggle_gyro_motion,
    test_rumble,
    preview_sunlight,
    commit_sliders,
    toggle_mute,
    toggle_channel,
    toggle_meters,
    open_rom,
    open_replay,
    new_player,
    export_backup,
    restore_backup,
    stop_game,
    restart_game,
    resume_last,
    toggle_auto_resume,
    link_session,
    netplay,
    library,
    settings,
    configure_input,
    dock_icon,
    interface_size,
    graphics_preset,
    toggle_input,
    toggle_fps,
    pause_unfocused,
    always_on_top,
    quick_menu,
    player_guide,
    default_rom_app,
    open_recent,
    apply_patch,
    save_screenshot,
    save_processed_screenshot,
    save_diagnostic,
    toggle_movie,
    close_window,
    achievements,
    speedrun_timer,
    speedrun_split,
    speedrun_reset,
    speedrun_undo,
    speedrun_skip,
    speedrun_pause,
    speedrun_retry,
    cheats,
    toggle_pause,
    toggle_fast_forward,
    toggle_half_speed,
    advance_frame,
    quit,
    manage_states,
    import_mgba,
    save_state,
    load_state,
    delete_state,
};

extern "objc" fn sel_registerName(name: [*:0]const u8) Selector;
extern "objc" fn objc_allocateClassPair(super: *Class, name: [*:0]const u8, extra: usize) ?*Class;
extern "objc" fn objc_registerClassPair(cls: *Class) void;
extern "objc" fn object_getClass(cls: *Class) *Class;
extern "objc" fn class_addMethod(cls: *Class, sel: Selector, imp: *const anyopaque, types: [*:0]const u8) bool;
extern "objc" fn imp_implementationWithBlock(block: *const anyopaque) *const anyopaque;

fn class(comptime name: []const u8) *Class {
    return objc.objc.ExternClass(name, Id, ns.ObjectInterface, &.{}).class();
}

const slots = @import("../state/state_file.zig").slots;
const SlotItems = struct { save: *Id, load: *Id, delete: ?*Id = null };
preset_items: [Settings.presets.len]*Id,
input_item: *Id,
fps_item: *Id,
focus_item: *Id,
top_item: *Id,
quick_item: *Id,
interface_size_items: [InterfaceSize.percentages.len]*Id,
icon_items: [4]*Id,
scan_item: *Id,
gate_item: *Id,
progress_gate_item: *Id,
beast_gate_item: *Id,
achievements_item: *Id,
cheats_item: *Id,
stop_item: *Id,
restart_item: *Id,
pause_item: *Id,
fast_forward_item: *Id,
half_speed_item: *Id,
advance_frame_item: *Id,
patch_item: *Id,
screenshot_item: *Id,
processed_screenshot_item: *Id,
diagnostic_item: *Id,
movie_item: *Id,
import_mgba_item: *Id,
manage_states_item: *Id,
state_items: [slots]SlotItems,
volume: PercentControl,
tilt_item: *Id,
gyro_item: *Id,
rumble_item: *Id,
sunlight: PercentControl,
mute_item: *Id,
meters_item: *Id,
channel_items: [6]*Id,
recent_items: [10]*Id,
recent_menu_item: *Id,
resume_item: *Id,
auto_resume_item: *Id,

pub fn install(context: anytype, comptime perform: fn (@TypeOf(context), Action, usize) void, window: *objc.app_kit.Window, viewer: bool) !@This() {
    // Register one target for the application's lifetime. Each item's tag selects its action.
    const Target = struct {
        fn invoke(block: *ns.BlockLiteral(@TypeOf(context)), _: *Class, item: *Id) callconv(.c) void {
            const command: Action = @enumFromInt(send(item, "tag", isize, .{}));
            if (command == .preview_volume or command == .preview_sunlight) {
                const value = send(item, "doubleValue", f64, .{});
                perform(block.context, command, @intFromFloat(@round(std.math.clamp(value, 0, 100))));
                return;
            }
            const number = send(item, "representedObject", ?*Id, .{});
            const slot = if (number) |n| send(n, "unsignedIntegerValue", usize, .{}) else 0;
            perform(block.context, command, slot);
        }

        fn sliderMenuClosed(block: *ns.BlockLiteral(@TypeOf(context)), _: *Class, _: *Id) callconv(.c) void {
            perform(block.context, .commit_sliders, 0);
        }
    };
    const target = objc_allocateClassPair(ns.ObjectInterface.InternalInfo.class(), "ZazaMenuCommands", 0) orelse
        return error.MenuTargetUnavailable;
    const action = sel_registerName("performZazaCommand:");
    var block = ns.stackBlockLiteral(Target.invoke, context, null, null);
    const imp = imp_implementationWithBlock(block.asBlock());
    if (!class_addMethod(object_getClass(target), action, imp, "v@:@")) return error.MenuActionUnavailable;
    objc_registerClassPair(target);

    // The Window menu delegate rebuilds its entries in menuNeedsUpdate:.
    const audio_delegate = objc_allocateClassPair(ns.ObjectInterface.InternalInfo.class(), "ZazaAudioMenuDelegate", 0) orelse
        return error.MenuTargetUnavailable;
    var close_block = ns.stackBlockLiteral(Target.sliderMenuClosed, context, null, null);
    if (!class_addMethod(object_getClass(audio_delegate), sel_registerName("menuDidClose:"), imp_implementationWithBlock(close_block.asBlock()), "v@:@")) return error.MenuActionUnavailable;
    objc_registerClassPair(audio_delegate);

    const bar = send(class("NSMenu"), "new", *Id, .{});
    defer bar.release();
    const application_menu = addSubmenu(bar, "Zaza");
    _ = send(application_menu, "addItemWithTitle:action:keyEquivalent:", *Id, .{ string("About Zaza"), sel_registerName("orderFrontStandardAboutPanel:"), string("") });
    separator(application_menu);
    _ = addCommand(application_menu, target, action, .settings, "Settings…", ",");
    const bundle = send(class("NSBundle"), "mainBundle", *Id, .{});
    if (send(bundle, "objectForInfoDictionaryKey:", ?*Id, .{string("CFBundleDocumentTypes")}) != null) {
        _ = addCommand(application_menu, target, action, .default_rom_app, "Set as Default for GBA ROMs…", "");
    }
    const icons = addSubmenu(application_menu, "Dock Icon");
    var icon_items: [4]*Id = undefined;
    for (&icon_items, [_][:0]const u8{ "Cobalt", "Onyx", "Platinum", "Sunset" }, 0..) |*item, title, i| {
        item.* = addCommand(icons, target, action, .dock_icon, title, "");
        send(item.*, "setRepresentedObject:", void, .{send(class("NSNumber"), "numberWithUnsignedInteger:", *Id, .{i})});
    }
    separator(application_menu);
    _ = addCommand(application_menu, target, action, .quit, "Quit Zaza", "q");
    const file_menu = addSubmenu(bar, "File");
    const library = addCommand(file_menu, target, action, .library, "Game Library…", "l");
    const command_shift = objc.app_kit.EventModifierFlagCommand | objc.app_kit.EventModifierFlagShift;
    send(library, "setKeyEquivalentModifierMask:", void, .{command_shift});
    _ = addCommand(file_menu, target, action, .new_player, "New Player Window", "n");
    _ = addCommand(file_menu, target, action, .open_rom, "Open ROM…", "o");
    _ = addCommand(file_menu, target, action, .open_replay, "Open Replay…", "");
    send(file_menu, "setAutoenablesItems:", void, .{false});
    const recent = addSubmenu(file_menu, "Open Recent");
    const recent_menu_item = send(file_menu, "itemAtIndex:", *Id, .{send(file_menu, "indexOfItemWithSubmenu:", isize, .{recent})});
    send(recent, "setAutoenablesItems:", void, .{false});
    var recent_items: [10]*Id = undefined;
    for (&recent_items, 0..) |*item, i| {
        item.* = addCommand(recent, target, action, .open_recent, "", "");
        const index = send(class("NSNumber"), "numberWithUnsignedInteger:", *Id, .{i});
        send(item.*, "setRepresentedObject:", void, .{index});
    }
    separator(file_menu);
    const resume_item = addCommand(file_menu, target, action, .resume_last, "Resume Last Session", "");
    const auto_resume_item = addCommand(file_menu, target, action, .toggle_auto_resume, "Resume on Launch", "");
    send(auto_resume_item, "setState:", void, .{@as(isize, @intFromBool(resumeOnLaunch()))});
    separator(file_menu);
    _ = addCommand(file_menu, target, action, .netplay, "Netplay…", "");
    _ = addCommand(file_menu, target, action, .link_session, "New Local Multiplayer Session…", "");
    const backup_menu = addSubmenu(file_menu, "Backup");
    _ = addCommand(backup_menu, target, action, .export_backup, "Export Backup…", "");
    _ = addCommand(backup_menu, target, action, .restore_backup, "Restore Backup…", "");
    const patch_item = addCommand(file_menu, target, action, .apply_patch, "Apply ROM Patch…", "");
    separator(file_menu);
    _ = addCommand(file_menu, target, action, .close_window, "Close Window", "w");
    // Leave targets unset so AppKit routes shortcuts to the focused editor,
    // including the secure field in the RetroAchievements modal.
    const edit = addSubmenu(bar, "Edit");
    inline for (.{
        .{ "Cut", "cut:", "x" },
        .{ "Copy", "copy:", "c" },
        .{ "Paste", "paste:", "v" },
        .{ "Select All", "selectAll:", "a" },
    }) |command| {
        _ = send(edit, "addItemWithTitle:action:keyEquivalent:", *Id, .{
            string(command[0]), sel_registerName(command[1]), string(command[2]),
        });
    }
    const emulation = addSubmenu(bar, "Emulation");
    send(emulation, "setAutoenablesItems:", void, .{false});
    const pause_item = addCommand(emulation, target, action, .toggle_pause, "Pause", "p");
    const restart_item = addCommand(emulation, target, action, .restart_game, "Restart Game", "r");
    const stop_item = addCommand(emulation, target, action, .stop_game, "Stop Game", ".");
    separator(emulation);
    var fast_forward_item = addCommand(emulation, target, action, .toggle_fast_forward, "Cycle Fast Forward", "f");
    var half_speed_item = addCommand(emulation, target, action, .toggle_half_speed, "Half Speed", "j");
    const advance_frame_item = addCommand(
        emulation,
        target,
        action,
        .advance_frame,
        "Advance One Frame",
        "]",
    );
    separator(emulation);
    const focus_item = addCommand(emulation, target, action, .pause_unfocused, "Pause When Unfocused", "");
    const quick_item = addCommand(emulation, target, action, .quick_menu, "Quick Menu…", "");
    const accessories = addSubmenu(emulation, "Accessories");
    const sunlight = PercentControl.add(accessories, target, action, "Sunlight", .preview_sunlight);
    send(accessories, "setDelegate:", void, .{audio_delegate});
    const rumble_item = addCommand(accessories, target, action, .test_rumble, "Test Rumble", "");
    send(rumble_item, "setEnabled:", void, .{false});
    const achievements_item = addCommand(emulation, target, action, .achievements, "RetroAchievements…", "");
    const cheats_item = addCommand(emulation, target, action, .cheats, "Cheats…", "");
    send(accessories, "setAutoenablesItems:", void, .{false});
    const scan_item = addCommand(accessories, target, action, .scan_card, "Scan e-Reader Card…", "");
    const gate_item = addCommand(accessories, target, action, .battle_chip_gate, "BattleChip Gate…", "");
    const progress_gate_item = addCommand(accessories, target, action, .progress_chip_gate, "Progress Chip Gate…", "");
    const beast_gate_item = addCommand(accessories, target, action, .beast_link_gate, "Beast Link Gate…", "");
    const states = addSubmenu(bar, "States");
    const manage_states_item = addCommand(states, target, action, .manage_states, "Manage Save States…", "");
    send(states, "setAutoenablesItems:", void, .{false});
    var items: [slots]SlotItems = undefined;
    items[0] = .{
        .save = addCommand(states, target, action, .save_state, "Quick Save", "s"),
        .load = addCommand(states, target, action, .load_state, "Quick Load", "l"),
    };
    inline for (1..slots) |i| {
        const submenu = addSubmenu(states, std.fmt.comptimePrint("Slot {d}", .{i}));
        send(submenu, "setAutoenablesItems:", void, .{false});
        items[i] = .{
            .save = addCommand(submenu, target, action, .save_state, "Save Here", ""),
            .load = addCommand(submenu, target, action, .load_state, "Load", ""),
            .delete = addCommand(submenu, target, action, .delete_state, "Delete…", ""),
        };
        const number = send(class("NSNumber"), "numberWithUnsignedInteger:", *Id, .{@as(usize, i)});
        for ([_]*Id{ items[i].save, items[i].load, items[i].delete.? }) |item|
            send(item, "setRepresentedObject:", void, .{number});
    }
    const display_menu = addSubmenu(bar, "View");
    const full_screen = send(display_menu, "addItemWithTitle:action:keyEquivalent:", *Id, .{
        string("Enter Full Screen"), sel_registerName("toggleFullScreen:"), string("f"),
    });
    send(full_screen, "setTarget:", void, .{window});
    send(full_screen, "setKeyEquivalentModifierMask:", void, .{objc.app_kit.EventModifierFlagControl | objc.app_kit.EventModifierFlagCommand});
    const top_item = addCommand(display_menu, target, action, .always_on_top, "Always on Top", "");
    separator(display_menu);
    const sizes = addSubmenu(display_menu, "Interface Size");
    var interface_size_items: [InterfaceSize.percentages.len]*Id = undefined;
    inline for (InterfaceSize.percentages, 0..) |percent, i| {
        const title = std.fmt.comptimePrint("{d}%", .{percent});
        const item = addCommand(sizes, target, action, .interface_size, title, "");
        const number = send(class("NSNumber"), "numberWithUnsignedInteger:", *Id, .{@as(usize, percent)});
        send(item, "setRepresentedObject:", void, .{number});
        interface_size_items[i] = item;
    }
    var preset_labels: [Settings.presets.len][:0]const u8 = undefined;
    for (Settings.presets, &preset_labels) |preset, *label| label.* = preset.label;
    const preset_items = addChoices(display_menu, target, action, .graphics_preset, "Graphics Preset", preset_labels);
    const fps_item = addCommand(display_menu, target, action, .toggle_fps, "Show FPS", "");
    const meters_item = addCommand(display_menu, target, action, .toggle_meters, "Show Channel Meters", "");

    const audio = addSubmenu(bar, "Audio");
    send(audio, "setAutoenablesItems:", void, .{false});
    send(audio, "setDelegate:", void, .{audio_delegate});
    const volume = PercentControl.add(audio, target, action, "Volume", .preview_volume);
    var mute_item = addCommand(audio, target, action, .toggle_mute, "Mute Audio", "");
    const channels = addSubmenu(audio, "Mute Channels");
    send(channels, "setAutoenablesItems:", void, .{false});
    var channel_items: [6]*Id = undefined;
    for (&channel_items, [_][:0]const u8{ "Square 1", "Square 2", "Wave", "Noise", "Direct Sound A", "Direct Sound B" }, 0..) |*item, label, i| {
        item.* = addCommand(channels, target, action, .toggle_channel, label, "");
        send(item.*, "setRepresentedObject:", void, .{send(class("NSNumber"), "numberWithUnsignedInteger:", *Id, .{i})});
    }
    separator(audio);
    _ = addCommand(audio, target, action, .audio_settings, "Output Device…", "");
    _ = addCommand(audio, target, action, .retry_audio, "Retry Audio Output", "");

    const capture = addSubmenu(bar, "Capture");
    send(capture, "setAutoenablesItems:", void, .{false});
    const screenshot_item = addCommand(
        capture,
        target,
        action,
        .save_screenshot,
        "Save Screenshot…",
        "",
    );
    const processed_screenshot_item = addCommand(capture, target, action, .save_processed_screenshot, "Save Processed Screenshot…", "");
    separator(capture);
    const input_item = addCommand(capture, target, action, .toggle_input, "Record Input", "");
    const movie_item = addCommand(capture, target, action, .toggle_movie, "Record Video…", "");
    const speedrun = addSubmenu(bar, "Speedrun");
    send(speedrun, "setAutoenablesItems:", void, .{false});
    _ = addCommand(speedrun, target, action, .speedrun_timer, "Show Timer…", "");
    _ = addCommand(speedrun, target, action, .speedrun_split, "Start / Split", "");
    _ = addCommand(speedrun, target, action, .speedrun_reset, "Reset Timer", "");
    _ = addCommand(speedrun, target, action, .speedrun_retry, "Reset and Retry", "");
    _ = addCommand(speedrun, target, action, .speedrun_undo, "Undo Split", "");
    _ = addCommand(speedrun, target, action, .speedrun_skip, "Skip Split", "");
    _ = addCommand(speedrun, target, action, .speedrun_pause, "Pause / Resume Timer", "");
    try @import("player_windows.zig").install(addSubmenu(bar, "Window"), target);
    const help = addSubmenu(bar, "Help");
    send(help, "setAutoenablesItems:", void, .{false});
    _ = addCommand(help, target, action, .configure_input, "Configure Input…", "");
    _ = addCommand(help, target, action, .player_guide, "Player Guide Online…", "");
    separator(help);
    const diagnostic_item = addCommand(help, target, action, .save_diagnostic, "Save Last 30 Seconds for Bug Report…", "");
    if (viewer) {
        // Keep the normal menu objects alive for audio and display synchronization.
        const count = send(bar, "numberOfItems", usize, .{});
        for (1..count) |i|
            if (i != count - 2) send(send(bar, "itemAtIndex:", *Id, .{i}), "setHidden:", void, .{true});
        const app_items = send(application_menu, "numberOfItems", usize, .{});
        for (0..app_items - 1) |i|
            send(send(application_menu, "itemAtIndex:", *Id, .{i}), "setHidden:", void, .{true});
        const replay_menu = addSubmenu(bar, "Replay");
        _ = addCommand(replay_menu, target, action, .toggle_pause, "Pause / Resume Replay", "p");
        half_speed_item = addCommand(replay_menu, target, action, .toggle_half_speed, "Half Speed", "j");
        fast_forward_item = addCommand(replay_menu, target, action, .toggle_fast_forward, "Cycle Fast Forward", "f");
        separator(replay_menu);
        mute_item = addCommand(replay_menu, target, action, .toggle_mute, "Mute Audio", "");
        separator(replay_menu);
        _ = addCommand(replay_menu, target, action, .quit, "Close Replay", "w");
        _ = addCommand(replay_menu, target, action, .quit, "Quit Zaza", "q");
    }
    send(objc.app_kit.Application.sharedApplication(), "setMainMenu:", void, .{bar});
    const menu: @This() = .{
        .preset_items = preset_items,
        .fps_item = fps_item,
        .focus_item = focus_item,
        .top_item = top_item,
        .quick_item = quick_item,
        .input_item = input_item,
        .interface_size_items = interface_size_items,
        .icon_items = icon_items,
        .recent_items = recent_items,
        .recent_menu_item = recent_menu_item,
        .resume_item = resume_item,
        .auto_resume_item = auto_resume_item,
        .scan_item = scan_item,
        .gate_item = gate_item,
        .progress_gate_item = progress_gate_item,
        .beast_gate_item = beast_gate_item,
        .achievements_item = achievements_item,
        .cheats_item = cheats_item,
        .stop_item = stop_item,
        .restart_item = restart_item,
        .pause_item = pause_item,
        .fast_forward_item = fast_forward_item,
        .half_speed_item = half_speed_item,
        .advance_frame_item = advance_frame_item,
        .patch_item = patch_item,
        .movie_item = movie_item,
        .diagnostic_item = diagnostic_item,
        .processed_screenshot_item = processed_screenshot_item,
        .screenshot_item = screenshot_item,
        .import_mgba_item = addCommand(states, target, action, .import_mgba, "Import mGBA State…", ""),
        .manage_states_item = manage_states_item,
        .state_items = items,
        .volume = volume,
        .rumble_item = rumble_item,
        .gyro_item = addCommand(accessories, target, action, .toggle_gyro_motion, "Use Controller Gyroscope", ""),
        .tilt_item = addCommand(accessories, target, action, .toggle_tilt_pad, "Tilt Pad", ""),
        .sunlight = sunlight,
        .mute_item = mute_item,
        .meters_item = meters_item,
        .channel_items = channel_items,
    };
    const saved = Prefs.user.number(null, "dock_icon") orelse 3;
    menu.checkInterfaceSize();
    menu.applyIcon(if (saved < icon_items.len) @intCast(saved) else 0);
    menu.refreshRecent();
    return menu;
}

pub fn checkInterfaceSize(menu: @This()) void {
    const current = InterfaceSize.load();
    for (menu.interface_size_items, InterfaceSize.percentages) |item, percent| {
        send(item, "setState:", void, .{@as(isize, @intFromBool(current == percent))});
    }
}

pub fn checkDisplay(menu: @This(), settings: Settings) void {
    for (menu.preset_items, Settings.presets) |item, preset| send(item, "setState:", void, .{@as(isize, @intFromBool(preset.matches(settings)))});
}

pub fn selectIcon(menu: @This(), index: usize) !void {
    try Prefs.saveNumber(null, "dock_icon", @intCast(index));
    menu.applyIcon(index);
}

fn applyIcon(menu: @This(), index: usize) void {
    const assets = [_][]const u8{ @embedFile("branding/cobalt.svg"), @embedFile("branding/onyx.svg"), @embedFile("branding/platinum.svg"), @embedFile("branding/Zaza.icns") };
    const bytes = assets[index];
    const data = send(class("NSData"), "dataWithBytes:length:", *Id, .{ bytes.ptr, bytes.len });
    const image = send(send(class("NSImage"), "alloc", *Id, .{}), "initWithData:", ?*Id, .{data}) orelse return;
    defer image.release();
    send(objc.app_kit.Application.sharedApplication(), "setApplicationIconImage:", void, .{image});
    for (menu.icon_items, 0..) |item, i| send(item, "setState:", void, .{@as(isize, @intFromBool(i == index))});
}

pub fn localClockOffset() i64 {
    const zone = send(class("NSTimeZone"), "localTimeZone", *Id, .{});
    return send(zone, "secondsFromGMT", isize, .{});
}

pub fn enableResume(menu: @This(), available: bool) void {
    send(menu.resume_item, "setEnabled:", void, .{available});
}

pub fn resumeOnLaunch() bool {
    return Prefs.user.resumeOnLaunch();
}

pub fn toggleAutoResume(menu: @This()) !void {
    const enabled = !resumeOnLaunch();
    try Prefs.saveNumber(null, "resume_on_launch", @intFromBool(enabled));
    send(menu.auto_resume_item, "setState:", void, .{@as(isize, @intFromBool(enabled))});
}

fn recentDefaults() *Id {
    return send(class("NSUserDefaults"), "standardUserDefaults", *Id, .{});
}

pub fn refreshShared(menu: @This(), has_session: bool) void {
    menu.checkInterfaceSize();
    menu.enableResume(has_session);
    send(menu.auto_resume_item, "setState:", void, .{@as(isize, @intFromBool(resumeOnLaunch()))});
    menu.refreshRecent();
}

fn refreshRecent(menu: @This()) void {
    const paths = send(recentDefaults(), "stringArrayForKey:", ?*Id, .{string("ZazaRecentROMPaths")});
    const count = if (paths) |array| send(array, "count", usize, .{}) else 0;
    send(menu.recent_menu_item, "setEnabled:", void, .{count > 0});
    for (menu.recent_items, 0..) |item, i| {
        send(item, "setHidden:", void, .{i >= count});
        if (i >= count) continue;
        const path = send(paths.?, "objectAtIndex:", *Id, .{i});
        send(item, "setTitle:", void, .{send(path, "stringByAbbreviatingWithTildeInPath", *Id, .{})});
        send(item, "setIdentifier:", void, .{path});
    }
}

pub fn recentPath(menu: @This(), index: usize) []const u8 {
    const path = send(menu.recent_items[index], "identifier", *Id, .{});
    return std.mem.span(send(path, "fileSystemRepresentation", [*:0]const u8, .{}));
}

pub fn rememberRom(menu: @This(), io: std.Io, root: []const u8, path: []const u8) void {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(io, path, buf[0 .. buf.len - 1]) catch return;
    buf[len] = 0;
    const file_manager = send(class("NSFileManager"), "defaultManager", *Id, .{});
    const absolute = send(file_manager, "stringWithFileSystemRepresentation:length:", ?*Id, .{ buf[0..len :0].ptr, len }) orelse return;
    // Serialize the read-modify-write across players sharing the recent ROM list.
    const dir = std.Io.Dir.cwd().createDirPathOpen(io, root, .{}) catch return;
    defer dir.close(io);
    const lock = dir.createFile(io, "Recent ROMs.lock", .{
        .truncate = false,
        .lock = .exclusive,
    }) catch return;
    defer lock.close(io);
    const defaults = recentDefaults();
    _ = send(defaults, "synchronize", bool, .{});
    const key = string("ZazaRecentROMPaths");
    const paths = send(class("NSMutableArray"), "array", *Id, .{});
    if (send(defaults, "stringArrayForKey:", ?*Id, .{key})) |saved|
        send(paths, "addObjectsFromArray:", void, .{saved});
    send(paths, "removeObject:", void, .{absolute});
    send(paths, "insertObject:atIndex:", void, .{ absolute, @as(usize, 0) });
    while (send(paths, "count", usize, .{}) > menu.recent_items.len)
        send(paths, "removeLastObject", void, .{});
    send(defaults, "setObject:forKey:", void, .{ paths, key });
    _ = send(defaults, "synchronize", bool, .{});
    menu.refreshRecent();
}

pub fn checkMeters(menu: @This(), enabled: bool) void {
    send(menu.meters_item, "setState:", void, .{@as(isize, @intFromBool(enabled))});
}

pub fn updateChannels(menu: @This(), muted: ?u6) void {
    send(menu.meters_item, "setEnabled:", void, .{muted != null});
    for (menu.channel_items, 0..) |item, i| {
        send(item, "setEnabled:", void, .{muted != null});
        const checked = (muted orelse 0) & (@as(u6, 1) << @intCast(i)) != 0;
        send(item, "setState:", void, .{@as(isize, @intFromBool(checked))});
    }
}

const PercentControl = struct {
    item: *Id,
    slider: *Id,
    label: *Id,

    fn frame(x: f64, y: f64, width: f64, height: f64) objc.core_graphics.Rect {
        return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = width, .height = height } };
    }

    fn add(menu: *Id, target: *Class, action: Selector, title: [:0]const u8, command: Action) PercentControl {
        const item = send(class("NSMenuItem"), "new", *Id, .{});
        defer item.release();
        const view = send(send(class("NSView"), "alloc", *Id, .{}), "initWithFrame:", *Id, .{frame(0, 0, 208, 52)});
        defer view.release();
        const label = send(class("NSTextField"), "labelWithString:", *Id, .{string(title)});
        send(label, "setFrame:", void, .{frame(16, 28, 176, 18)});
        send(view, "addSubview:", void, .{label});
        const slider = send(class("NSSlider"), "sliderWithValue:minValue:maxValue:target:action:", *Id, .{ @as(f64, 30), @as(f64, 0), @as(f64, 100), target, action });
        send(slider, "setFrame:", void, .{frame(14, 4, 180, 22)});
        send(slider, "setTag:", void, .{@intFromEnum(command)});
        send(slider, "setContinuous:", void, .{true});
        send(slider, "setAccessibilityLabel:", void, .{string(title)});
        send(view, "addSubview:", void, .{slider});
        send(item, "setView:", void, .{view});
        send(menu, "addItem:", void, .{item});
        return .{ .item = item, .slider = slider, .label = label };
    }
};

pub fn updateGyro(menu: *@This(), present: bool, available: bool, enabled: bool) void {
    send(menu.gyro_item, "setHidden:", void, .{!present});
    send(menu.gyro_item, "setEnabled:", void, .{available});
    send(menu.gyro_item, "setState:", void, .{@as(isize, @intFromBool(available and enabled))});
}

pub fn updateReader(menu: @This(), enabled: bool) void {
    send(menu.scan_item, "setEnabled:", void, .{enabled});
}

pub fn updateTilt(menu: @This(), available: bool, shown: bool) void {
    send(menu.tilt_item, "setHidden:", void, .{!available});
    send(menu.tilt_item, "setState:", void, .{@as(isize, @intFromBool(shown))});
}

pub fn updateSunlight(menu: @This(), value: ?u8) void {
    send(menu.sunlight.item, "setHidden:", void, .{value == null});
    const level = value orelse return;
    var buf: [24]u8 = undefined;
    const label = std.fmt.bufPrintZ(&buf, "Sunlight  {d}%", .{level}) catch unreachable;
    send(menu.sunlight.slider, "setIntegerValue:", void, .{@as(isize, level)});
    send(menu.sunlight.label, "setStringValue:", void, .{string(label)});
}

pub fn updateVolume(menu: @This(), value: ?u8) void {
    send(menu.volume.slider, "setEnabled:", void, .{value != null});
    var buf: [20]u8 = undefined;
    const label = if (value) |percent| blk: {
        send(menu.volume.slider, "setIntegerValue:", void, .{@as(isize, percent)});
        break :blk std.fmt.bufPrintZ(&buf, "Volume  {d}%", .{percent}) catch unreachable;
    } else "Volume";
    send(menu.volume.label, "setStringValue:", void, .{string(label)});
}

pub fn updateMute(menu: @This(), muted: ?bool) void {
    send(menu.mute_item, "setEnabled:", void, .{muted != null});
    send(menu.mute_item, "setState:", void, .{@as(isize, @intFromBool(muted orelse false))});
}

pub fn updateStates(menu: *const @This(), occupied: ?[slots]bool) void {
    send(menu.import_mgba_item, "setEnabled:", void, .{occupied != null});
    send(menu.manage_states_item, "setEnabled:", void, .{occupied != null});
    for (menu.state_items, 0..) |items, i| {
        const exists = if (occupied) |used| used[i] else false;
        send(items.save, "setEnabled:", void, .{occupied != null});
        send(items.load, "setEnabled:", void, .{exists});
        if (items.delete) |item| {
            send(item, "setEnabled:", void, .{exists});
            const slot_item = send(item, "parentItem", *Id, .{});
            var buf: [48]u8 = undefined;
            const title = std.fmt.bufPrintZ(&buf, "Slot {d} — {s}", .{ i, if (exists) "Saved" else "Empty" }) catch unreachable;
            send(slot_item, "setTitle:", void, .{string(title)});
        }
    }
}

pub fn confirmChange(comptime verb: [:0]const u8, slot: usize) bool {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    var buf: [64]u8 = undefined;
    const title = std.fmt.bufPrintZ(&buf, verb ++ " the state in Slot {d}?", .{slot}) catch unreachable;
    send(alert, "setMessageText:", void, .{string(title)});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string("Cancel")});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string(verb)});
    return send(alert, "runModal", isize, .{}) == 1001;
}

pub fn updateSpeed(menu: @This(), loaded: bool, speed: @import("desktop_config.zig").Speed) void {
    send(menu.half_speed_item, "setEnabled:", void, .{loaded});
    send(menu.half_speed_item, "setState:", void, .{@as(isize, @intFromBool(speed == .half))});
    send(menu.fast_forward_item, "setEnabled:", void, .{loaded});
    send(menu.fast_forward_item, "setState:", void, .{@as(isize, @intFromBool(speed == .double or speed == .fast))});
}

pub fn updateGameControls(menu: @This(), loaded: bool, paused: bool, speed: @import("desktop_config.zig").Speed) void {
    send(menu.beast_gate_item, "setEnabled:", void, .{loaded});
    send(menu.progress_gate_item, "setEnabled:", void, .{loaded});
    send(menu.gate_item, "setEnabled:", void, .{loaded});
    send(menu.achievements_item, "setEnabled:", void, .{loaded});
    send(menu.cheats_item, "setEnabled:", void, .{loaded});
    menu.updateSpeed(loaded, speed);
    send(menu.quick_item, "setEnabled:", void, .{loaded});
    send(menu.stop_item, "setEnabled:", void, .{loaded});
    send(menu.restart_item, "setEnabled:", void, .{loaded});
    send(menu.pause_item, "setEnabled:", void, .{loaded});
    send(menu.pause_item, "setTitle:", void, .{string(if (paused) "Resume" else "Pause")});
    send(menu.advance_frame_item, "setEnabled:", void, .{loaded and paused});
    send(menu.patch_item, "setEnabled:", void, .{loaded});
    send(menu.input_item, "setEnabled:", void, .{loaded});
    send(menu.movie_item, "setEnabled:", void, .{loaded});
    send(menu.diagnostic_item, "setEnabled:", void, .{loaded});
    send(menu.processed_screenshot_item, "setEnabled:", void, .{loaded});
    send(menu.screenshot_item, "setEnabled:", void, .{loaded});
}

pub fn openGuide() void {
    const url = send(class("NSURL"), "URLWithString:", *Id, .{string("https://braheezy.github.io/zaza/guide.html")});
    _ = send(send(class("NSWorkspace"), "sharedWorkspace", *Id, .{}), "openURL:", bool, .{url});
}

fn separator(menu: *Id) void {
    send(menu, "addItem:", void, .{send(class("NSMenuItem"), "separatorItem", *Id, .{})});
}

fn addSubmenu(bar: *Id, title: [:0]const u8) *Id {
    const item = send(class("NSMenuItem"), "new", *Id, .{});
    defer item.release();
    send(item, "setTitle:", void, .{string(title)});
    send(bar, "addItem:", void, .{item});
    const menu = send(send(class("NSMenu"), "alloc", *Id, .{}), "initWithTitle:", *Id, .{string(title)});
    defer menu.release();
    send(item, "setSubmenu:", void, .{menu});
    return menu;
}

fn addChoices(parent: *Id, target: *Class, selector: Selector, action: Action, title: [:0]const u8, labels: anytype) [labels.len]*Id {
    const menu = addSubmenu(parent, title);
    var items: [labels.len]*Id = undefined;
    for (&items, labels, 0..) |*item, label, i| {
        item.* = addCommand(menu, target, selector, action, label, "");
        send(item.*, "setRepresentedObject:", void, .{send(class("NSNumber"), "numberWithUnsignedInteger:", *Id, .{i})});
    }
    return items;
}

fn addCommand(menu: *Id, target: *Class, selector: Selector, action: Action, title: [:0]const u8, key: [:0]const u8) *Id {
    const item = send(menu, "addItemWithTitle:action:keyEquivalent:", *Id, .{
        string(title), selector, string(key),
    });
    send(item, "setTarget:", void, .{target});
    send(item, "setTag:", void, .{@intFromEnum(action)});
    return item;
}

pub const FileKind = enum { rom, patch };

/// The selected URL is autoreleased. Consume its filesystem path in the menu callback.
pub fn chooseFile(kind: enum { rom, patch, link_parent, link_child, link_third, link_fourth, mgba_state, backup, replay, replay_rom, replay_bios, bios, background, card, wav, lss, autosplitter }) ?[]const u8 {
    const panel = send(class("NSOpenPanel"), "openPanel", *Id, .{});
    send(panel, "setTitle:", void, .{string(switch (kind) {
        .wav => "Choose Achievement Sound",
        .lss => "Import LiveSplit Splits",
        .autosplitter => "Choose Autosplitter",
        .card => "Scan e-Reader Card",
        .background => "Choose Game Background",
        .rom => "Open ROM",
        .backup => "Restore Zaza Backup",
        .replay => "Open Replay",
        .replay_rom => "Locate Matching ROM",
        .bios => "Choose a 16 KiB GBA BIOS",
        .replay_bios => "Locate Matching BIOS",
        .patch => "Apply ROM Patch",
        .mgba_state => "Import mGBA State",
        .link_parent => "Choose Player 1 ROM",
        .link_child => "Choose Player 2 ROM",
        .link_third => "Choose Player 3 ROM",
        .link_fourth => "Choose Player 4 ROM",
    })});
    if (kind == .patch) {
        send(panel, "setPrompt:", void, .{string("Apply and Restart")});
        send(panel, "setMessage:", void, .{string("Choose an IPS, UPS, BPS, or xdelta patch for the current game. Applying it restarts the game with the patch active.")});
    }
    if (kind == .mgba_state or kind == .replay_bios or kind == .bios) {
        if (send(panel, "runModal", isize, .{}) != 1) return null;
        return std.mem.span(send(panel, "URL", *ns.URL, .{}).fileSystemRepresentation());
    }
    const file_type = send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string(if (kind == .autosplitter) "json" else if (kind == .lss) "lss" else if (kind == .wav) "wav" else if (kind == .card) "raw" else if (kind == .background) "png" else if (kind == .patch) "ips" else if (kind == .backup or kind == .replay) "zip" else "gba")});
    const types = send(class("NSMutableArray"), "arrayWithObject:", *Id, .{file_type});
    if (kind == .replay) send(types, "addObject:", void, .{send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string("bk2")})});
    if (kind == .card) send(types, "addObject:", void, .{send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string("bmp")})});
    if (kind == .background) for ([_][:0]const u8{ "jpg", "jpeg" }) |ext| send(types, "addObject:", void, .{send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string(ext)})});
    if (kind == .patch) for ([_][:0]const u8{ "ups", "bps", "xdelta" }) |ext| send(types, "addObject:", void, .{send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string(ext)})});
    send(panel, "setAllowedContentTypes:", void, .{types});
    if (send(panel, "runModal", isize, .{}) != 1) return null;
    const url = send(panel, "URL", *ns.URL, .{});
    return std.mem.span(url.fileSystemRepresentation());
}

pub fn chooseExistingCapture(kind: @import("../library/game_files.zig").Capture) ?[]const u8 {
    const panel = send(class("NSOpenPanel"), "openPanel", *Id, .{});
    const ext = string(if (kind == .screenshot) "png" else "mov");
    const content_type = send(class("UTType"), "typeWithFilenameExtension:", *Id, .{ext});
    const types = send(class("NSArray"), "arrayWithObject:", *Id, .{content_type});
    send(panel, "setAllowedContentTypes:", void, .{types});
    send(panel, "setPrompt:", void, .{string("Link to Game")});
    if (send(panel, "runModal", isize, .{}) != 1) return null;
    const url = send(panel, "URL", *objc.foundation.URL, .{});
    return std.mem.span(url.fileSystemRepresentation());
}

pub fn checkWindowOptions(menu: @This(), pause: bool, top: bool) void {
    send(menu.focus_item, "setState:", void, .{@as(isize, @intFromBool(pause))});
    send(menu.top_item, "setState:", void, .{@as(isize, @intFromBool(top))});
}

pub fn updateIndicators(menu: @This(), fps: bool, recording: bool) void {
    send(menu.fps_item, "setState:", void, .{@as(isize, @intFromBool(fps))});
    send(menu.input_item, "setTitle:", void, .{string(if (recording) "Stop Input Recording" else "Record Input")});
}

pub fn movieActive(menu: @This(), active: bool) void {
    send(menu.movie_item, "setTitle:", void, .{string(if (active) "Stop Video Recording" else "Record Video…")});
}

pub fn chooseCapturePath(kind: enum { native, processed, movie, backup, diagnostic, lss, run_draft }) ?[]const u8 {
    const panel = send(class("NSSavePanel"), "savePanel", *Id, .{});
    send(panel, "setTitle:", void, .{string(switch (kind) {
        .movie => "Record Video",
        .lss => "Export LiveSplit Splits",
        .run_draft => "Export Speedrun Draft",
        .diagnostic => "Save Gameplay Diagnostics",
        .backup => "Export Zaza Backup",
        .native => "Save Screenshot",
        .processed => "Save Processed Screenshot",
    })});
    send(panel, "setNameFieldStringValue:", void, .{string(switch (kind) {
        .movie => "Gameplay.mov",
        .lss => "Splits.lss",
        .run_draft => "Speedrun draft.json",
        .diagnostic => "Gameplay diagnostics.zip",
        .backup => "Zaza Backup.zip",
        .native => "Screenshot.png",
        .processed => "Processed Screenshot.png",
    })});
    send(panel, "setAllowsOtherFileTypes:", void, .{false});
    const content_type = send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string(if (kind == .run_draft) "json" else if (kind == .lss) "lss" else if (kind == .movie) "mov" else if (kind == .backup or kind == .diagnostic) "zip" else "png")});
    const types = send(class("NSArray"), "arrayWithObject:", *Id, .{content_type});
    send(panel, "setAllowedContentTypes:", void, .{types});
    if (send(panel, "runModal", isize, .{}) != 1) return null;
    const url = send(panel, "URL", *ns.URL, .{});
    return std.mem.span(url.fileSystemRepresentation());
}

pub const ReplayExport = struct { path: []const u8, display: bool };

pub fn chooseReplayExport(a: std.mem.Allocator, game: []const u8) !?ReplayExport {
    const panel = send(class("NSSavePanel"), "savePanel", *Id, .{});
    send(panel, "setTitle:", void, .{string("Export Replay")});
    const suggested = try std.fmt.allocPrintSentinel(a, "{s} Replay.zip", .{game}, 0);
    for (suggested) |*c| if (c.* == '/' or c.* == ':') {
        c.* = '-';
    };
    send(panel, "setNameFieldStringValue:", void, .{string(suggested)});
    const zip_type = send(class("UTType"), "typeWithFilenameExtension:", *Id, .{string("zip")});
    send(panel, "setAllowedContentTypes:", void, .{send(class("NSArray"), "arrayWithObject:", *Id, .{zip_type})});
    const checkbox = send(class("NSButton"), "checkboxWithTitle:target:action:", *Id, .{
        string("Include my display settings"), @as(?*Id, null), @as(?Selector, null),
    });
    send(checkbox, "sizeToFit", void, .{});
    send(panel, "setAccessoryView:", void, .{checkbox});
    if (send(panel, "runModal", isize, .{}) != 1) return null;
    const url = send(panel, "URL", *ns.URL, .{});
    return .{ .path = try a.dupe(u8, std.mem.span(url.fileSystemRepresentation())), .display = send(checkbox, "state", isize, .{}) == 1 };
}

pub fn chooseLinkSession() ?struct { count: usize, single_pak: bool, connection: @import("link_session.zig").Connection } {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string("How many players?")});
    send(alert, "setInformativeText:", void, .{string("Choose a connection, then select a ROM for each player. Single-Pak uses only Player 1’s cartridge.")});
    const picker = send(send(class("NSPopUpButton"), "alloc", *Id, .{}), "initWithFrame:pullsDown:", *Id, .{ PercentControl.frame(0, 0, 300, 28), false });
    defer picker.release();
    inline for (.{ "Link Cable · Multi-Pak", "Link Cable · Single-Pak", "Wireless Adapter · Experimental" }) |title|
        send(picker, "addItemWithTitle:", void, .{string(title)});
    send(alert, "setAccessoryView:", void, .{picker});
    inline for (.{ "2 Players", "3 Players", "4 Players", "Cancel" }) |title|
        _ = send(alert, "addButtonWithTitle:", *Id, .{string(title)});
    const count: usize = switch (send(alert, "runModal", isize, .{})) {
        1000 => 2,
        1001 => 3,
        1002 => 4,
        else => return null,
    };
    const mode = send(picker, "indexOfSelectedItem", isize, .{});
    return .{ .count = count, .single_pak = mode == 1, .connection = if (mode == 2) .wireless else .cable };
}

const Gate = @import("libzaza").BattleChipGate;

pub fn chooseBattleChip(kind: Gate.Kind, connected: ?Gate.Selection) ?Gate.Selection {
    const current: ?u16 = if (connected) |value| (if (value.kind == kind) value.id else null) else null;
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string(switch (kind) {
        .original => "BattleChip Gate",
        .progress => "Progress Chip Gate",
        .beast, .beast_international => "Beast Link Gate",
    })});
    send(alert, "setInformativeText:", void, .{string(if (current == null)
        (if (connected != null) "Connecting this Gate will replace the one currently plugged in." else "Connect the Gate with a chip inserted, or connect it empty.")
    else
        "Choose a chip to insert. Eject leaves the Gate connected and its slot empty.")});
    const picker = send(send(class("NSPopUpButton"), "alloc", *Id, .{}), "initWithFrame:pullsDown:", *Id, .{ PercentControl.frame(0, 0, 300, 28), false });
    defer picker.release();
    var names = std.mem.splitScalar(u8, @import("chip_names.zig").list(kind), '\n');
    var id: u16 = 0;
    while (names.next()) |name| {
        id += 1;
        if (name.len == 0) continue;
        var buffer: [96]u8 = undefined;
        const label = std.fmt.bufPrintZ(&buffer, "{s} (#{d})", .{ name, id }) catch unreachable;
        send(picker, "addItemWithTitle:", void, .{string(label)});
        send(send(picker, "lastItem", *Id, .{}), "setTag:", void, .{@as(isize, id)});
    }
    if (current) |value| _ = send(picker, "selectItemWithTag:", bool, .{@as(isize, value)});
    send(alert, "setAccessoryView:", void, .{picker});
    for ([_][:0]const u8{ "Insert", "Cancel", if (current == null) "Connect Empty" else "Eject", "Disconnect" }, 0..) |label, i| {
        if (i == 3 and current == null) break;
        _ = send(alert, "addButtonWithTitle:", *Id, .{string(label)});
    }
    return switch (send(alert, "runModal", isize, .{})) {
        1000 => .{ .kind = kind, .id = @intCast(send(send(picker, "selectedItem", *Id, .{}), "tag", isize, .{})) },
        1002 => .{ .kind = kind, .id = 0 },
        1003 => null,
        else => connected,
    };
}

pub fn replayPrompt(title: [:0]const u8, detail: [:0]const u8, action: [:0]const u8) bool {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string(title)});
    send(alert, "setInformativeText:", void, .{string(detail)});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string(action)});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string("Cancel")});
    return send(alert, "runModal", isize, .{}) == 1000;
}

pub fn moviePrompt(title: [:0]const u8, detail: [:0]const u8) enum { play, bios, cancel } {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string(title)});
    send(alert, "setInformativeText:", void, .{string(detail)});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string("Play Movie")});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string("Locate BIOS…")});
    _ = send(alert, "addButtonWithTitle:", *Id, .{string("Cancel")});
    return switch (send(alert, "runModal", isize, .{})) {
        1000 => .play,
        1001 => .bios,
        else => .cancel,
    };
}

pub fn recoveryAction(detail: [:0]const u8) ?Action {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string("Game stopped")});
    send(alert, "setInformativeText:", void, .{string(detail)});
    inline for (.{ "Load State…", "Open Library…", "Export Bug Report…", "Dismiss" }) |title|
        _ = send(alert, "addButtonWithTitle:", *Id, .{string(title)});
    return switch (send(alert, "runModal", isize, .{})) {
        1000 => .manage_states,
        1001 => .library,
        1002 => .save_diagnostic,
        else => null,
    };
}

pub fn backupAlert(title: [:0]const u8, detail: [:0]const u8, confirm: bool) bool {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string(title)});
    send(alert, "setInformativeText:", void, .{string(detail)});
    if (confirm) {
        _ = send(alert, "addButtonWithTitle:", *Id, .{string("Cancel")});
        _ = send(alert, "addButtonWithTitle:", *Id, .{string("Restore")});
    }
    return send(alert, "runModal", isize, .{}) == 1001;
}

pub fn showError(message: [:0]const u8, path: []const u8, err: anyerror) void {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string(message)});
    var buffer: [1024]u8 = undefined;
    const detail = std.fmt.bufPrintZ(&buffer, "{s}\n{s}", .{
        std.Io.Dir.path.basename(path),
        switch (err) {
            error.GpuInstanceUnavailable, error.GpuDeviceUnavailable, error.GpuBackendUnavailable, error.GpuAdapterUnavailable => "A working Metal graphics device is needed to open the player. Reconnect your display or graphics device and reopen Zaza.",
            error.NoGameplayYet => "Play or advance one frame to start a capture.",
            error.FinishRewinding => "Finish browsing rewind checkpoints and try again.",
            error.InvalidReplay, error.DamagedReplay => "Choose a complete ZIP created with Export Replay in Game Details.",
            error.UnsupportedReplayVersion => "This replay was made with a different replay format.",
            error.ReplayRomMismatch, error.Bk2RomMismatch => "Choose the exact game revision used to record this replay, including any patches.",
            error.UnsupportedBk2StartingState => "A BK2 movie that begins from a foreign savestate or SaveRAM is unsupported.",
            error.UnsupportedBk2PowerReset, error.UnsupportedBk2Subframe, error.UnsupportedBk2SensorCartridge => "This BK2 uses reset, subframe, or sensor inputs that Zaza cannot import yet.",
            error.IncompleteTranscript => "Finish recording before exporting the replay.",
            error.BackupPlayerBusy => "Open an empty player with File → New Player Window, then close the game window and restore from the empty player.",
            error.BackupOtherPlayers => "Close the other Zaza player windows and try again.",
            error.BackupRecordingActive => "Finish the current recording before exporting a backup.",
            error.BackupTooLarge => "Zaza backups support up to 32,000 files and a total ZIP size below 4 GiB.",
            error.DamagedBackup, error.InvalidBackupEntry, error.InvalidBackup => "Choose an intact ZIP created by Export Backup.",
            error.UnsupportedBackupVersion => "This backup uses a different format version.",
            error.InvalidBiosSize => "Choose a raw 16 KiB Game Boy Advance BIOS image.",
            error.InvalidSaveSize => "The battery save size does not match the selected save hardware. Check Game Details → Battery saves or the supplied save file.",
            error.SaveAlreadyOpen => "Another player is using this battery save. Close that game or open a different cartridge.",
            error.BatterySaveChanged => "The battery save changed since this session was saved. Open the ROM normally to use its current save.",
            error.DamagedSession, error.InvalidLastSession => "The session checkpoint could not be read. Open the ROM normally to continue.",
            error.DifferentCartridge => "Open the exact ROM revision used to create this state.",
            error.DifferentSaveHardware => "The cartridge save type differs from the one in this state.",
            error.UnsupportedMgbaVersion => "This mGBA state uses an unsupported format.",
            error.UnsupportedMgbaDevice, error.UnsupportedMgbaTimer => "The state contains hardware activity Zaza cannot restore yet.",
            error.MissingMgbaState => "This image does not contain an mGBA save state.",
            error.DifferentBios => "This state was paused inside a different BIOS. Load the matching BIOS first.",
            error.MovieHasNoFrames => "Resume or advance a frame while recording to capture gameplay.",
            error.MovieQueueFull => "The writer fell behind. The movie ends at the last queued frame.",
            error.MovieWriterStalled, error.MovieWriteFailed, error.MovieFinishFailed => "macOS could not finish writing the movie. Check available storage and try again.",
            error.DamagedBpsPatch => "The BPS checksum failed. Check the patch download.",
            error.InvalidUpsPatch => "The UPS patch is incomplete or malformed.",
            error.DamagedUpsPatch => "The UPS checksum failed. Check the patch download.",
            error.WrongBaseRom => "This patch requires a different base ROM or revision.",
            error.XdeltaChecksumMismatch, error.InvalidXdeltaSource => "Check the base ROM revision and patch download. The xdelta window did not match.",
            error.InvalidXdelta => "The xdelta patch is incomplete or malformed.",
            error.UnsupportedXdeltaCompression => "This xdelta patch uses secondary compression.",
            error.UnsupportedXdeltaCodeTable => "This xdelta patch uses a custom instruction table.",
            error.PatchTooLarge => "Choose a patch file of 64 MiB or smaller.",
            error.InvalidIpsHeader => "Choose a classic IPS file with a PATCH header.",
            error.IncompleteIpsPatch, error.InvalidIpsTrailer, error.EmptyIpsRun => "This IPS file is incomplete or damaged.",
            error.RomTooShort => "The resulting cartridge image is too short to play.",
            else => @errorName(err),
        },
    }) catch @errorName(err);
    send(alert, "setInformativeText:", void, .{string(detail)});
    _ = send(alert, "runModal", isize, .{});
}

// Finder supplies one public.file-url pasteboard item per dragged file.
fn droppedRom(sender: *Id) ?[]const u8 {
    const source_mask = send(sender, "draggingSourceOperationMask", usize, .{});
    if (source_mask & 1 == 0) return null; // NSDragOperationCopy
    const board = send(sender, "draggingPasteboard", *Id, .{});
    const items = send(board, "pasteboardItems", ?*Id, .{}) orelse return null;
    if (send(items, "count", usize, .{}) != 1) return null;
    const item = send(items, "firstObject", *Id, .{});
    const raw = send(item, "stringForType:", ?*Id, .{string("public.file-url")}) orelse return null;
    const url = send(class("NSURL"), "URLWithString:", ?*Id, .{raw}) orelse return null;
    if (!send(url, "isFileURL", bool, .{}) or send(url, "hasDirectoryPath", bool, .{})) return null;
    const path = std.mem.span(send(url, "fileSystemRepresentation", ?[*:0]const u8, .{}) orelse return null);
    return if (std.ascii.endsWithIgnoreCase(path, ".gba") or @import("replay_source.zig").isReplayPath(path)) path else null;
}

fn draggingEntered(_: *Id, _: Selector, sender: *Id) callconv(.c) usize {
    return @intFromBool(droppedRom(sender) != null);
}

pub fn installRomDrop(window: *objc.app_kit.Window, context: anytype, comptime open: fn (@TypeOf(context), []const u8) bool) !void {
    const Handler = struct {
        fn perform(block: *ns.BlockLiteral(@TypeOf(context)), _: *Id, sender: *Id) callconv(.c) bool {
            return open(block.context, droppedRom(sender) orelse return false);
        }
    };
    const view = send(window, "contentView", *Id, .{});
    const view_class = objc.mach.View.InternalInfo.class();
    var block = ns.stackBlockLiteral(Handler.perform, context, null, null);
    if (!class_addMethod(view_class, sel_registerName("draggingEntered:"), &draggingEntered, "Q@:@") or
        !class_addMethod(view_class, sel_registerName("performDragOperation:"), imp_implementationWithBlock(block.asBlock()), "B@:@"))
        return error.RomDropUnavailable;
    const types = send(class("NSArray"), "arrayWithObject:", *Id, .{string("public.file-url")});
    send(view, "registerForDraggedTypes:", void, .{types});
}

pub fn installFinderHandler(context: anytype, comptime open: fn (@TypeOf(context), []const u8) bool) !void {
    const Handler = struct {
        fn invoke(block: *ns.BlockLiteral(@TypeOf(context)), _: *Id, _: *Id, file: *Id) callconv(.c) bool {
            const path = send(file, "fileSystemRepresentation", ?[*:0]const u8, .{}) orelse return false;
            return open(block.context, std.mem.span(path));
        }
    };
    var block = ns.stackBlockLiteral(Handler.invoke, context, null, null);
    const delegate = objc.mach.AppDelegate.InternalInfo.class();
    if (!class_addMethod(delegate, sel_registerName("application:openFile:"), imp_implementationWithBlock(block.asBlock()), "B@:@@"))
        return error.FinderHandlerUnavailable;
}

var default_completion = ns.globalBlockLiteral(defaultAppCompleted, {});

pub fn requestDefaultRomApp() void {
    const workspace = send(class("NSWorkspace"), "sharedWorkspace", *Id, .{});
    const bundle = send(class("NSBundle"), "mainBundle", *Id, .{});
    const url = send(bundle, "bundleURL", *Id, .{});
    const rom_type = send(class("UTType"), "typeWithFilenameExtension:", ?*Id, .{string("gba")}) orelse {
        showError("Couldn’t set the default app", "GBA ROMs", error.UnknownFileType);
        return;
    };
    send(workspace, "setDefaultApplicationAtURL:toOpenContentType:completionHandler:", void, .{
        url, rom_type, default_completion.asBlock(),
    });
}

fn defaultAppCompleted(_: *ns.BlockLiteral(void), failure: ?*Id) callconv(.c) void {
    const err = failure orelse return;
    _ = send(err, "retain", *Id, .{});
    objc.system.dispatch_async_f(&objc.system._dispatch_main_q, err, showAssociationError);
}

fn showAssociationError(context: ?*anyopaque) callconv(.c) void {
    const err: *Id = @ptrCast(@alignCast(context.?));
    defer err.release();
    const alert = send(class("NSAlert"), "alertWithError:", *Id, .{err});
    _ = send(alert, "runModal", isize, .{});
}

pub fn achievementLogin() !?@import("windows/achievements.zig").Credentials {
    const alert = send(class("NSAlert"), "new", *Id, .{});
    defer alert.release();
    send(alert, "setMessageText:", void, .{string("RetroAchievements")});
    send(alert, "setInformativeText:", void, .{string("Zaza saves a login token in Keychain for automatic sign-in. RetroAchievements receives the ROM hash, activity and unlocks.")});
    const view = send(send(class("NSView"), "alloc", *Id, .{}), "initWithFrame:", *Id, .{PercentControl.frame(0, 0, 300, 64)});
    defer view.release();
    const user = send(send(class("NSTextField"), "alloc", *Id, .{}), "initWithFrame:", *Id, .{PercentControl.frame(0, 34, 300, 26)});
    defer user.release();
    const password = send(send(class("NSSecureTextField"), "alloc", *Id, .{}), "initWithFrame:", *Id, .{PercentControl.frame(0, 0, 300, 26)});
    defer password.release();
    send(user, "setPlaceholderString:", void, .{string("Username")});
    send(password, "setPlaceholderString:", void, .{string("Password")});
    send(view, "addSubview:", void, .{user});
    send(view, "addSubview:", void, .{password});
    send(user, "setNextKeyView:", void, .{password});
    send(alert, "setAccessoryView:", void, .{view});
    inline for (.{ "Sign In", "Cancel" }) |title| _ = send(alert, "addButtonWithTitle:", *Id, .{string(title)});
    send(send(alert, "window", *Id, .{}), "setInitialFirstResponder:", void, .{user});
    if (send(alert, "runModal", isize, .{}) != 1000) return null;
    return try @import("windows/achievements.zig").Credentials.init(
        std.mem.span(send(send(user, "stringValue", *Id, .{}), "UTF8String", [*:0]const u8, .{})),
        std.mem.span(send(send(password, "stringValue", *Id, .{}), "UTF8String", [*:0]const u8, .{})),
    );
}
