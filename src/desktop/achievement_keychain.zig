//! OS vault entries for desktop accounts and pending achievement awards.
const std = @import("std");
const Job = @This();
const a = std.heap.page_allocator;
pub const Service = enum {
    retro_achievements,
    speedrun,

    fn identifier(self: Service) [:0]const u8 {
        return switch (self) {
            .retro_achievements => "com.github.braheezy.zaza.RetroAchievements",
            .speedrun => "com.github.braheezy.zaza.SpeedrunCom",
        };
    }

    fn label(self: Service) [:0]const u8 {
        return switch (self) {
            .retro_achievements => "Zaza RetroAchievements",
            .speedrun => "Zaza Speedrun.com",
        };
    }
};

pub const Operation = enum { read, save, remove };
pub const Backend = *const fn (*Job) anyerror!void;
pub const system = switch (@import("builtin").os.tag) {
    .macos => Mac.perform,
    .linux => Linux.perform,
    else => @compileError("Unsupported desktop platform"),
};

service: Service = .retro_achievements,
entry: [:0]const u8 = "RetroAchievements",
op: Operation,
io: std.Io,
data: ?[:0]u8 = null,
done: std.atomic.Value(bool) = .init(false),
future: std.Io.Future(anyerror!void) = undefined,

pub const Login = struct { username: [:0]const u8, token: [:0]const u8 };

pub fn start(io: std.Io, backend: Backend, op: Operation, login: ?Login) !*Job {
    if ((op == .save) != (login != null)) return error.InvalidLogin;
    const self = try a.create(Job);
    self.* = .{ .op = op, .io = io };
    errdefer self.deinit();
    if (login) |value| {
        if (value.username.len == 0 or value.token.len == 0 or std.mem.indexOfScalar(u8, value.username, '\n') != null)
            return error.InvalidLogin;
        self.data = try std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ value.username, value.token }, 0);
    }
    self.future = try io.concurrent(run, .{ self, backend });
    return self;
}

fn run(self: *Job, backend: Backend) anyerror!void {
    defer self.done.store(true, .release);
    try backend(self);
}

pub fn wait(self: *Job) !void {
    try self.future.await(self.io);
}

pub fn deinit(self: *Job) void {
    if (self.data) |data| {
        std.crypto.secureZero(u8, data);
        a.free(data);
    }
    a.destroy(self);
}

pub fn copy(self: *Job, bytes: []const u8) !void {
    const limit: usize = if (self.service == .speedrun or std.mem.eql(u8, self.entry, "RetroAchievements")) 4096 else 256 * 1024;
    if (bytes.len > limit or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidLogin;
    self.data = try a.dupeZ(u8, bytes);
}

pub fn credentials(self: *Job) ?Login {
    const bytes = self.data orelse return null;
    const split = std.mem.indexOfScalar(u8, bytes, '\n') orelse return null;
    if (split == 0 or split + 1 == bytes.len) return null;
    bytes[split] = 0;
    return .{ .username = bytes[0..split :0], .token = bytes[split + 1 ..] };
}

const Mac = struct {
    const Ref = *const anyopaque;
    const Dict = *anyopaque;
    extern "CoreFoundation" fn CFStringCreateWithCString(?Ref, [*:0]const u8, u32) ?Ref;
    extern "CoreFoundation" fn CFDictionaryCreateMutable(?Ref, isize, ?Ref, ?Ref) ?Dict;
    extern "CoreFoundation" fn CFDictionarySetValue(Dict, Ref, Ref) void;
    extern "CoreFoundation" fn CFDataCreate(?Ref, [*]const u8, isize) ?Ref;
    extern "CoreFoundation" fn CFDataGetBytePtr(Ref) [*]const u8;
    extern "CoreFoundation" fn CFDataGetLength(Ref) isize;
    extern "CoreFoundation" fn CFRelease(Ref) void;
    extern "CoreFoundation" const kCFBooleanTrue: Ref;
    extern "Security" const kSecClass: Ref;
    extern "Security" const kSecClassGenericPassword: Ref;
    extern "Security" const kSecAttrService: Ref;
    extern "Security" const kSecAttrAccount: Ref;
    extern "Security" const kSecReturnData: Ref;
    extern "Security" const kSecValueData: Ref;
    extern "Security" fn SecItemCopyMatching(Ref, *?Ref) i32;
    extern "Security" fn SecItemAdd(Ref, ?*?Ref) i32;
    extern "Security" fn SecItemUpdate(Ref, Ref) i32;
    extern "Security" fn SecItemDelete(Ref) i32;

    fn perform(job: *Job) !void {
        const not_found = -25300;
        const name = CFStringCreateWithCString(null, job.service.identifier(), 0x08000100) orelse return error.OutOfMemory;
        defer CFRelease(name);
        const key = CFStringCreateWithCString(null, job.entry.ptr, 0x08000100) orelse return error.OutOfMemory;
        defer CFRelease(key);
        // Borrow the keys and values for the duration of each Security call.
        const query = CFDictionaryCreateMutable(null, 0, null, null) orelse return error.OutOfMemory;
        defer CFRelease(query);
        CFDictionarySetValue(query, kSecClass, kSecClassGenericPassword);
        CFDictionarySetValue(query, kSecAttrService, name);
        CFDictionarySetValue(query, kSecAttrAccount, key);
        switch (job.op) {
            .read => {
                CFDictionarySetValue(query, kSecReturnData, kCFBooleanTrue);
                var result: ?Ref = null;
                const status = SecItemCopyMatching(query, &result);
                if (status == not_found) return;
                if (status != 0 or result == null) return error.KeychainReadFailed;
                defer CFRelease(result.?);
                try job.copy(CFDataGetBytePtr(result.?)[0..@intCast(CFDataGetLength(result.?))]);
            },
            .save => {
                const bytes = job.data.?;
                const data = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
                defer CFRelease(data);
                const values = CFDictionaryCreateMutable(null, 0, null, null) orelse return error.OutOfMemory;
                defer CFRelease(values);
                CFDictionarySetValue(values, kSecValueData, data);
                const status = SecItemUpdate(query, values);
                if (status == 0) return;
                if (status != not_found) return error.KeychainWriteFailed;
                CFDictionarySetValue(query, kSecValueData, data);
                if (SecItemAdd(query, null) != 0) return error.KeychainWriteFailed;
            },
            .remove => {
                const status = SecItemDelete(query);
                if (status != 0 and status != not_found) return error.KeychainDeleteFailed;
            },
        }
    }
};

const Linux = struct {
    const Str = [*:0]const u8;
    const Ref = *anyopaque;
    const Api = struct {
        secret_schema_new: *const fn (Str, c_int, ...) callconv(.c) ?Ref,
        secret_schema_unref: *const fn (Ref) callconv(.c) void,
        secret_password_lookup_sync: *const fn (Ref, ?Ref, *?Ref, ...) callconv(.c) ?Str,
        secret_password_store_sync: *const fn (Ref, ?Str, Str, Str, ?Ref, *?Ref, ...) callconv(.c) c_int,
        secret_password_clear_sync: *const fn (Ref, ?Ref, *?Ref, ...) callconv(.c) c_int,
        secret_password_free: *const fn (Str) callconv(.c) void,
        g_error_free: *const fn (Ref) callconv(.c) void,
    };
    var lock: std.Io.Mutex = .init;
    var api: ?Api = null;

    fn load(io: std.Io) !Api {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (api) |loaded| return loaded;
        // Keep the library loaded for the lifetime of its GLib types.
        var lib = try std.DynLib.open("libsecret-1.so.0");
        errdefer lib.close();
        var loaded: Api = undefined;
        inline for (std.meta.fields(Api)) |field| {
            @field(loaded, field.name) = lib.lookup(field.type, field.name) orelse return error.IncompatibleLibsecret;
        }
        api = loaded;
        return loaded;
    }

    fn perform(job: *Job) !void {
        const lib = try load(job.io);
        const end: ?Str = null;
        const schema = lib.secret_schema_new(job.service.identifier(), 0, @as(Str, "account"), @as(c_int, 0), end) orelse return error.OutOfMemory;
        defer lib.secret_schema_unref(schema);
        var err: ?Ref = null;
        defer if (err) |failure| lib.g_error_free(failure);
        switch (job.op) {
            .read => {
                const value = lib.secret_password_lookup_sync(schema, null, &err, @as(Str, "account"), @as(Str, job.entry.ptr), end);
                if (err != null) return error.KeychainReadFailed;
                const password = value orelse return;
                defer lib.secret_password_free(password);
                try job.copy(std.mem.span(password));
            },
            .save => {
                if (lib.secret_password_store_sync(schema, null, job.service.label(), job.data.?, null, &err, @as(Str, "account"), @as(Str, job.entry.ptr), end) == 0)
                    return error.KeychainWriteFailed;
            },
            .remove => {
                _ = lib.secret_password_clear_sync(schema, null, &err, @as(Str, "account"), @as(Str, job.entry.ptr), end);
                if (err != null) return error.KeychainDeleteFailed;
            },
        }
    }
};
