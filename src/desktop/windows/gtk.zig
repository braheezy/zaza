//! GTK4 / WebKitGTK 6 C ABI. Load the desktop libraries only on the UI thread
//! when a window is requested. GTK types and callbacks live until process exit.
const std = @import("std");
pub const Object = *anyopaque;
const O = Object;
const Str = [*:0]const u8;
const Callback = *const anyopaque;
pub const FileList = extern struct { file: O, next: ?*const FileList };
const Api = struct {
    gtk_drop_target_new: *const fn (usize, c_uint) callconv(.c) O,
    gtk_widget_add_controller: *const fn (O, O) callconv(.c) void,
    gtk_event_controller_set_propagation_phase: *const fn (O, c_int) callconv(.c) void,
    gdk_file_list_get_type: *const fn () callconv(.c) usize,
    gdk_file_list_get_files: *const fn (O) callconv(.c) ?*const FileList,
    g_value_get_boxed: *const fn (O) callconv(.c) ?O,
    g_spawn_async: *const fn (?Str, [*:null]const ?Str, ?[*:null]const ?Str, c_int, ?Callback, ?O, ?*c_int, ?*O) callconv(.c) c_int,
    gtk_window_set_startup_id: *const fn (O, Str) callconv(.c) void,
    gdk_display_get_default: *const fn () callconv(.c) ?O,
    gdk_display_get_app_launch_context: *const fn (O) callconv(.c) O,
    g_app_info_create_from_commandline: *const fn (Str, Str, c_int, ?*O) callconv(.c) ?O,
    g_app_launch_context_get_startup_notify_id: *const fn (O, O, ?O) callconv(.c) ?Str,
    gtk_init_check: *const fn () callconv(.c) c_int,
    gtk_window_is_active: *const fn (O) callconv(.c) c_int,
    g_timeout_add: *const fn (c_uint, Callback, O) callconv(.c) c_uint,
    g_source_remove: *const fn (c_uint) callconv(.c) c_int,
    gtk_window_new: *const fn () callconv(.c) O,
    gtk_window_set_title: *const fn (O, Str) callconv(.c) void,
    gtk_window_set_default_size: *const fn (O, c_int, c_int) callconv(.c) void,
    gtk_window_set_child: *const fn (O, O) callconv(.c) void,
    gtk_window_present: *const fn (O) callconv(.c) void,
    gtk_window_destroy: *const fn (O) callconv(.c) void,
    gtk_window_set_icon_name: *const fn (O, Str) callconv(.c) void,
    gtk_window_set_modal: *const fn (O, c_int) callconv(.c) void,
    gtk_window_set_transient_for: *const fn (O, O) callconv(.c) void,
    gtk_file_chooser_native_new: *const fn (Str, ?O, c_int, Str, Str) callconv(.c) O,
    gtk_native_dialog_show: *const fn (O) callconv(.c) void,
    gtk_file_chooser_set_current_name: *const fn (O, Str) callconv(.c) void,
    gtk_file_filter_add_pattern: *const fn (O, Str) callconv(.c) void,
    gtk_file_filter_new: *const fn () callconv(.c) O,
    gtk_file_filter_set_name: *const fn (O, Str) callconv(.c) void,
    gtk_file_filter_add_suffix: *const fn (O, Str) callconv(.c) void,
    gtk_file_chooser_add_filter: *const fn (O, O) callconv(.c) void,
    gtk_file_chooser_get_file: *const fn (O) callconv(.c) ?O,
    g_file_get_path: *const fn (O) callconv(.c) ?Str,
    g_main_context_iteration: *const fn (?O, c_int) callconv(.c) c_int,
    g_signal_connect_data: *const fn (O, Str, Callback, O, ?Callback, c_int) callconv(.c) c_ulong,
    g_signal_handler_disconnect: *const fn (O, c_ulong) callconv(.c) void,
    g_object_unref: *const fn (O) callconv(.c) void,
    g_free: *const fn (?*const anyopaque) callconv(.c) void,
    gdk_texture_new_from_bytes: *const fn (O, ?*O) callconv(.c) ?O,
    gdk_texture_get_width: *const fn (O) callconv(.c) c_int,
    gdk_texture_get_height: *const fn (O) callconv(.c) c_int,
    gdk_texture_download: *const fn (O, [*]u8, usize) callconv(.c) void,
    g_bytes_new: *const fn ([*]const u8, usize) callconv(.c) O,
    g_bytes_unref: *const fn (O) callconv(.c) void,
    g_memory_input_stream_new_from_bytes: *const fn (O) callconv(.c) O,
    webkit_web_view_new: *const fn () callconv(.c) O,
    webkit_web_view_get_user_content_manager: *const fn (O) callconv(.c) O,
    webkit_web_view_get_context: *const fn (O) callconv(.c) O,
    webkit_web_context_register_uri_scheme: *const fn (O, Str, Callback, ?O, ?Callback) callconv(.c) void,
    webkit_uri_scheme_request_get_uri: *const fn (O) callconv(.c) Str,
    webkit_uri_scheme_request_get_web_view: *const fn (O) callconv(.c) ?O,
    webkit_uri_scheme_request_finish: *const fn (O, O, i64, Str) callconv(.c) void,
    webkit_web_view_load_html: *const fn (O, Str, ?Str) callconv(.c) void,
    webkit_web_view_evaluate_javascript: *const fn (O, Str, isize, ?Str, ?Str, ?O, ?Callback, ?O) callconv(.c) void,
    webkit_user_content_manager_register_script_message_handler: *const fn (O, Str, ?Str) callconv(.c) c_int,
    webkit_user_content_manager_add_script: *const fn (O, O) callconv(.c) void,
    webkit_user_script_new_for_world: *const fn (Str, c_int, c_int, Str, ?O, ?O) callconv(.c) O,
    webkit_user_script_unref: *const fn (O) callconv(.c) void,
    jsc_value_to_string: *const fn (O) callconv(.c) Str,
};

pub var api: Api = undefined;
var ready = false;

pub fn activationToken() ?Str {
    const display = api.gdk_display_get_default() orelse return null;
    const context = api.gdk_display_get_app_launch_context(display);
    defer api.g_object_unref(context);
    const info = api.g_app_info_create_from_commandline("zaza", "Zaza", 0, null) orelse return null;
    defer api.g_object_unref(info);
    return api.g_app_launch_context_get_startup_notify_id(context, info, null);
}

pub fn init() !void {
    if (ready) return;
    var lib = std.DynLib.open("libwebkitgtk-6.0.so.4") catch return error.WebKitGTK6Unavailable;
    inline for (std.meta.fields(Api)) |field| {
        @field(api, field.name) = lib.lookup(field.type, field.name) orelse {
            std.log.err("WebKitGTK 6 is missing {s}", .{field.name});
            return error.IncompatibleWebKitGTK;
        };
    }
    if (api.gtk_init_check() == 0) return error.DisplayUnavailable;
    ready = true;
}

pub fn connect(object: O, signal: Str, callback: Callback, data: O) c_ulong {
    return api.g_signal_connect_data(object, signal, callback, data, null, 0);
}

fn response(_: O, code: c_int, answer: *c_int) callconv(.c) void {
    answer.* = code;
}

/// GLib reaps the independent child and closes inherited descriptors.
pub fn newPlayer(io: std.Io, a: std.mem.Allocator) !void {
    try launch(io, a, "--new-window");
}

pub fn openReplay(io: std.Io, a: std.mem.Allocator, parent: ?O) !void {
    const path = try choose(a, parent, "Open Replay", .replay) orelse return;
    defer a.free(path);
    if (!std.ascii.endsWithIgnoreCase(path, ".zip")) return error.ExpectedReplayZip;
    try launchPath(io, a, path);
}

/// A replay always opens separately. A game can replace the active cartridge.
pub fn launchDrop(io: std.Io, a: std.mem.Allocator, path: []const u8, viewer: bool) !bool {
    const kind = @import("linux_drop").kind(path) orelse return error.UnsupportedFile;
    if ((try std.Io.Dir.cwd().statFile(io, path, .{})).kind != .file) return error.ExpectedFile;
    if (kind == .rom and !viewer) return false;
    try launchPath(io, a, path);
    return true;
}

fn launchPath(io: std.Io, a: std.mem.Allocator, path: []const u8) !void {
    const arg = try a.dupeZ(u8, path);
    defer a.free(arg);
    try launch(io, a, arg.ptr);
}

fn launch(io: std.Io, a: std.mem.Allocator, arg: Str) !void {
    try init();
    const exe = try std.process.executablePathAlloc(io, a);
    defer a.free(exe);
    const argv = [_:null]?Str{ exe.ptr, arg };
    if (api.g_spawn_async(null, &argv, null, 0, null, null, null, null) == 0) return error.PlayerLaunchFailed;
}

pub fn folder(a: std.mem.Allocator, parent: ?O) !?[]const u8 {
    return choose(a, parent, "Choose your game folder", .folder);
}

pub const FileKind = enum { rom, patch, replay, backup, bios, mgba, movie, screenshot, background, card, wav, lss, autosplitter, run_draft, copy, folder };

fn filter(dialog: O, label: Str, suffixes: []const Str) void {
    const item = api.gtk_file_filter_new();
    defer api.g_object_unref(item);
    api.gtk_file_filter_set_name(item, label);
    if (suffixes.len == 0) api.gtk_file_filter_add_pattern(item, "*");
    for (suffixes) |suffix| api.gtk_file_filter_add_suffix(item, suffix);
    api.gtk_file_chooser_add_filter(dialog, item);
}

pub fn choose(a: std.mem.Allocator, parent: ?O, title: Str, kind: FileKind) !?[]const u8 {
    return picker(a, parent, title, kind, null);
}

pub fn saveAs(a: std.mem.Allocator, parent: ?O, title: Str, kind: FileKind, name: []const u8) !?[]const u8 {
    const suggested = try a.dupeZ(u8, name);
    defer a.free(suggested);
    for (suggested) |*ch| if (ch.* == '/' or ch.* == ':') {
        ch.* = '-';
    };
    return picker(a, parent, title, kind, suggested.ptr);
}

fn picker(a: std.mem.Allocator, parent: ?O, title: Str, kind: FileKind, name: ?Str) !?[]const u8 {
    try init();
    const action: c_int = if (name != null) 1 else if (kind == .folder) 2 else 0;
    const accept: Str = if (name != null) "Save" else switch (kind) {
        .folder => "Select Folder",
        .patch => "Apply and Restart",
        .movie, .screenshot => "Link to Game",
        .mgba => "Import",
        else => "Open",
    };
    const dialog = api.gtk_file_chooser_native_new(title, parent, action, accept, "Cancel");
    defer api.g_object_unref(dialog);
    if (name) |value| api.gtk_file_chooser_set_current_name(dialog, value);
    switch (kind) {
        .rom => filter(dialog, "Game Boy Advance ROMs (*.gba)", &.{"gba"}),
        .patch => filter(dialog, "ROM patches (*.ips, *.ups, *.bps, *.xdelta)", &.{ "ips", "ups", "bps", "xdelta" }),
        .replay => if (name == null) filter(dialog, "Replays (*.zip, *.bk2)", &.{ "zip", "bk2" }) else filter(dialog, "Zaza replays (*.zip)", &.{"zip"}),
        .backup => filter(dialog, "Zaza backups (*.zip)", &.{"zip"}),
        .wav => filter(dialog, "WAV audio (*.wav)", &.{"wav"}),
        .lss => filter(dialog, "LiveSplit splits (*.lss)", &.{"lss"}),
        .autosplitter => filter(dialog, "Zaza autosplitter (*.json)", &.{"json"}),
        .run_draft => filter(dialog, "Speedrun draft (*.json)", &.{"json"}),
        .card => filter(dialog, "e-Reader strip (*.raw, *.bmp)", &.{ "raw", "bmp" }),
        .background => filter(dialog, "Images (*.png, *.jpg, *.jpeg)", &.{ "png", "jpg", "jpeg" }),
        .screenshot => filter(dialog, "Screenshots (*.png)", &.{"png"}),
        .movie => filter(dialog, "Movies (*.mov)", &.{"mov"}),
        .bios => filter(dialog, "GBA BIOS (*.bin, *.bios, *.rom)", &.{ "bin", "bios", "rom" }),
        .mgba => filter(dialog, "mGBA states (*.ss0–*.ss9, *.png, *.state)", &.{ "ss0", "ss1", "ss2", "ss3", "ss4", "ss5", "ss6", "ss7", "ss8", "ss9", "png", "state" }),
        .folder, .copy => {},
    }
    if (kind == .bios or kind == .mgba) filter(dialog, "All files", &.{});
    var answer: c_int = 0;
    _ = connect(dialog, "response", @ptrCast(&response), &answer);
    api.gtk_native_dialog_show(dialog);
    while (answer == 0) _ = api.g_main_context_iteration(null, 1);
    if (answer != -3) return null; // GTK_RESPONSE_ACCEPT
    const file = api.gtk_file_chooser_get_file(dialog) orelse return null;
    defer api.g_object_unref(file);
    const path = api.g_file_get_path(file) orelse return error.LocalFolderRequired;
    defer api.g_free(path);
    return try a.dupe(u8, std.mem.span(path));
}
