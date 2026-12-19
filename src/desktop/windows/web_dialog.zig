const backend = switch (@import("builtin").os.tag) {
    .linux => @import("linux_web.zig"),
    .macos => @import("macos_web.zig"),
    else => @compileError("Unsupported desktop platform"),
};
pub const Host = backend.Host;
pub const run = backend.run;
pub const newConfiguration = backend.newConfiguration;
pub const runWithAction = backend.runWithAction;
pub const placeBeside = backend.placeBeside;
