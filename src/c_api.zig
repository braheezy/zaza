//! C ABI v1. See include/zaza.h for buffer lifetimes and return conventions.
const std = @import("std");
const gba = @import("libzaza");
const Session = @import("native_session.zig");
const allocator = std.heap.page_allocator;

const Handle = struct {
    session: Session = .{},
    rgba: [gba.video.height][gba.video.width][4]u8 = undefined,
    samples: ?[]const i16 = null,
};

export fn zaza_api_version() u32 {
    return 1;
}

export fn zaza_create() ?*Handle {
    const handle = allocator.create(Handle) catch return null;
    handle.session.rom = null;
    handle.samples = null;
    return handle;
}

export fn zaza_destroy(handle: ?*Handle) void {
    const h = handle orelse return;
    h.session.unload();
    allocator.destroy(h);
    gba.releaseThreadCache();
}

export fn zaza_load_rom(handle: ?*Handle, data: ?[*]const u8, len: usize) c_int {
    const h = handle orelse return -1;
    if (len > gba.max_rom_size) return -1;
    h.session.load((data orelse return -1)[0..len]) catch return -1;
    h.samples = null;
    return 0;
}

fn loaded(handle: ?*Handle) ?*Handle {
    const h = handle orelse return null;
    return if (h.session.rom != null) h else null;
}

export fn zaza_reset(handle: ?*Handle) c_int {
    const h = loaded(handle) orelse return -1;
    h.session.reset();
    h.samples = null;
    return 0;
}

export fn zaza_run_frame(handle: ?*Handle, buttons: u16) c_int {
    const h = loaded(handle) orelse return -1;
    const mask = std.math.cast(gba.input.Buttons, buttons) orelse return -1;
    h.samples = null;
    const samples = h.session.run(mask) catch return -1;
    h.session.emu.snapshotFrame(&h.session.frame) catch return -1;
    for (&h.session.frame, &h.rgba) |*src, *dst| {
        for (src, dst) |p, *out| out.* = .{ p.red, p.green, p.blue, 255 };
    }
    h.samples = samples;
    return 0;
}

export fn zaza_framebuffer(handle: ?*const Handle) ?[*]const u8 {
    const h = handle orelse return null;
    return if (h.samples != null) @ptrCast(&h.rgba) else null;
}

export fn zaza_audio(handle: ?*const Handle, frames: ?*usize) ?[*]const i16 {
    const count = frames orelse return null;
    count.* = 0;
    const h = handle orelse return null;
    const pcm = h.samples orelse return null;
    count.* = pcm.len / 2;
    return pcm.ptr;
}

export fn zaza_save_data(handle: ?*Handle, size: ?*usize) ?[*]u8 {
    const len = size orelse return null;
    len.* = 0;
    const h = loaded(handle) orelse return null;
    const bytes = h.session.battery();
    len.* = bytes.len;
    return if (bytes.len == 0) null else bytes.ptr;
}

export fn zaza_state_capacity() usize {
    return gba.StateCodec.max_size;
}

export fn zaza_save_state(handle: ?*Handle, out: ?[*]u8, capacity: usize) usize {
    const h = loaded(handle) orelse return 0;
    const ptr = out orelse return 0;
    return h.session.saveState(ptr[0..@min(capacity, gba.StateCodec.max_size)]) catch 0;
}

export fn zaza_load_state(handle: ?*Handle, data: ?[*]const u8, len: usize) c_int {
    const h = loaded(handle) orelse return -1;
    if (len > gba.StateCodec.max_size) return -1;
    h.session.loadState((data orelse return -1)[0..len]) catch return -1;
    h.samples = null;
    return 0;
}
