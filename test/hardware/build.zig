const std = @import("std");
pub fn build(b: *std.Build) void {
    const sdk = @import("ziggba").GbaBuild.create(b);
    const archive = b.option(bool, "archive", "Include past probes and SDK examples") orelse false;
    const sweep = sdk.addExecutable(.{
        .name = "sweep",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("sweep.zig"),
    });
    sweep.step.root_module.addAssemblyFile(b.path("sweep.s"));
    const savebus = sdk.addExecutable(.{
        .name = "savebus",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("savebus.zig"),
    });
    savebus.step.root_module.addAssemblyFile(b.path("savebus.s"));
    const edge = sdk.addExecutable(.{
        .name = "fifoedge",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("fifoedge.zig"),
    });
    edge.step.root_module.addAssemblyFile(b.path("fifo.s"));
    edge.step.root_module.addAssemblyFile(b.path("fifoedge.s"));
    const irq = sdk.addExecutable(.{
        .name = "irqdma",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("irqdma.zig"),
    });
    irq.step.root_module.addAssemblyFile(b.path("irqdma.s"));
    for ([_][]const u8{ "prefetchmix", "prefetchblock", "intrwaitrace", "ppubus" }) |name| {
        const probe = sdk.addExecutable(.{
            .name = name,
            .build_options = .{ .text_charsets = .{ .latin = true } },
            .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
        });
        probe.step.root_module.addAssemblyFile(b.path(b.fmt("{s}.s", .{name})));
    }
    const wake_fifo = sdk.addExecutable(.{
        .name = "wakefifo",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("wakefifo.zig"),
    });
    wake_fifo.step.root_module.addAssemblyFile(b.path("fifo.s"));
    wake_fifo.step.root_module.addAssemblyFile(b.path("wakefifo.s"));
    const halt_phase = sdk.addExecutable(.{
        .name = "haltphase",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("haltphase.zig"),
    });
    halt_phase.step.root_module.addAssemblyFile(b.path("fifo.s"));
    halt_phase.step.root_module.addAssemblyFile(b.path("wakefifo.s"));
    const fifo_state = sdk.addExecutable(.{
        .name = "fifostate",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("fifostate.zig"),
    });
    fifo_state.step.root_module.addAssemblyFile(b.path("fifo.s"));
    fifo_state.step.root_module.addAssemblyFile(b.path("fifostate.s"));
    _ = sdk.addExecutable(.{
        .name = "fiforoute",
        .build_options = .{ .text_charsets = .{ .latin = true } },
        .root_source_file = b.path("fiforoute.zig"),
    });
    if (!archive) return;

    for ([_][]const u8{ "stopWake", "tileDemo" }) |name| {
        _ = sdk.addExecutable(.{ .name = name, .build_options = .{ .text_charsets = .{ .latin = true } }, .root_source_file = sdk.ziggbaPath(b.fmt("examples/{s}/{s}.zig", .{ name, name })) });
    }
    for ([_][]const u8{ "dma", "trace", "branch", "keys", "tiles", "fifo" }) |name| {
        const rom = sdk.addExecutable(.{ .name = name, .build_options = .{ .text_charsets = .{ .latin = true } }, .root_source_file = b.path(b.fmt("{s}.zig", .{name})) });
        if (std.mem.eql(u8, name, "trace") or std.mem.eql(u8, name, "branch") or std.mem.eql(u8, name, "fifo")) rom.step.root_module.addAssemblyFile(b.path(b.fmt("{s}.s", .{name})));
    }
}
