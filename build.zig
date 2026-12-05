const std = @import("std");
const Build = std.Build;
const Module = Build.Module;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const bios = b.dependency("emibios", .{}).path("gba_bios.bin");

    const lib = b.addModule("libzaza", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    const block_jit = b.option(bool, "block-jit", "Use linked native blocks in BIOS and cartridge memory") orelse false;
    addNativeBackend(b, lib, target, block_jit);
    lib.addAnonymousImport("emibios", .{ .root_source_file = bios });

    addWeb(b, optimize, bios);

    // Load dependencies
    const parser = b.lazyDependency("ini", .{ .target = target, .optimize = optimize }) orelse return;

    // Ensure dependencies are attributed
    const notices = installNotices(b, parser);

    const imports = &[_]Module.Import{
        .{ .name = "libzaza", .module = lib },
        .{ .name = "ini", .module = parser.module("ini") },
    };
    // For lsp feedback
    const check = b.step("check", "Compile the frontends without installing them");
    // Headless usage
    const cli_step = b.step("cli", "Install the headless CLI");
    cli_step.dependOn(notices);
    const cli = installFrontend(b, cli_step, "zaza-cli", frontendModule(b, target, optimize, "src/main.zig", imports), check);
    runStep(b, "run-cli", "Run the headless CLI", b.addRunArtifact(cli));

    const branch_module = frontendModule(b, target, optimize, "test/bench_branches.zig", &.{.{ .name = "libzaza", .module = lib }});
    const branches = b.addExecutable(.{ .name = "zaza-bench-branches", .root_module = branch_module });
    runStep(b, "bench-branches", "Benchmark checkpoint branches on a cartridge", b.addRunArtifact(branches));

    const navigation = frontendModule(b, target, optimize, "src/pallet_town_example.zig", &.{.{ .name = "libzaza", .module = lib }});
    const example = b.addExecutable(.{ .name = "pallet-town", .root_module = navigation });
    runStep(b, "example-pallet-town", "Navigate to the Pallet Town sign using the framebuffer", b.addRunArtifact(example));

    // Tests
    const desktop_supported = target.result.os.tag == .macos and b.dep_prefix.len == 0;
    addTests(b, target, optimize, bios, parser.module("ini"), block_jit);
    addCpuTests(b, optimize);

    // Desktop app
    const desktop = b.step("desktop", "Install the macOS desktop player");
    if (desktop_supported) {
        desktop.dependOn(notices);
        addDesktop(b, target, optimize, imports, check, desktop, parser);
    } else if (target.result.os.tag != .macos) {
        desktop.dependOn(&b.addFail("Desktop playback currently requires macOS.").step);
    }
}

fn addWeb(b: *Build, optimize: std.builtin.OptimizeMode, bios: Build.LazyPath) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const lib = frontendModule(b, target, optimize, "src/lib.zig", &.{});
    lib.addAnonymousImport("emibios", .{ .root_source_file = bios });
    const imports: []const Module.Import = &.{.{ .name = "libzaza", .module = lib }};
    const module = frontendModule(b, target, optimize, "src/web/wasm.zig", imports);
    const wasm = b.addExecutable(.{ .name = "zaza", .root_module = module });
    wasm.entry = .disabled;
    wasm.export_memory = true;
    wasm.rdynamic = true;
    module.strip = true;
    wasm.stack_size = 1024 * 1024;
    const web = b.step("web", "Install the static-site WebAssembly package");
    const package = b.addWriteFiles();
    _ = package.addCopyFile(wasm.getEmittedBin(), "zaza.wasm");
    _ = package.addCopyFile(b.path("src/web/zaza.mjs"), "zaza.mjs");
    inline for (.{ "LICENSE", "NOTICE" }) |name| {
        _ = package.addCopyFile(b.path("vendor/emibios/" ++ name), "emibios/" ++ name);
    }
    const files = package.getDirectory();
    b.addNamedLazyPath("web", files);
    const player = b.addWriteFiles();
    _ = player.addCopyDirectory(files, "", .{});
    _ = player.addCopyFile(b.path("src/web/index.html"), "index.html");
    const player_files = player.getDirectory();
    b.addNamedLazyPath("web_player", player_files);
    web.dependOn(&b.addInstallDirectory(.{
        .source_dir = player_files,
        .install_dir = .prefix,
        .install_subdir = "web",
    }).step);
}

fn installNotices(b: *Build, parser: *Build.Dependency) *Build.Step {
    const notices = b.step("notices", "Install dependency license notices");
    notices.dependOn(&b.addInstallFile(b.path("vendor/emibios/LICENSE"), "share/licenses/emibios/LICENSE").step);
    notices.dependOn(&b.addInstallFile(b.path("vendor/emibios/NOTICE"), "share/licenses/emibios/NOTICE").step);
    const licence = b.addInstallFile(parser.path("LICENCE"), "share/licenses/ini/LICENCE");
    notices.dependOn(&licence.step);
    return notices;
}

fn frontendModule(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, path: []const u8, imports: []const Module.Import) *Module {
    return b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize, .imports = imports });
}

fn installFrontend(b: *Build, step: *Build.Step, name: []const u8, module: *Module, check: *Build.Step) *Build.Step.Compile {
    const exe = b.addExecutable(.{ .name = name, .root_module = module });
    check.dependOn(&exe.step);
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    b.getInstallStep().dependOn(step);
    return exe;
}

fn addDesktop(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, imports: []const Module.Import, check: *Build.Step, desktop: *Build.Step, parser: *Build.Dependency) void {
    const dep = b.lazyDependency("mach", .{
        .target = target,
        .optimize = optimize,
        .core = true,
        .sysaudio = true,
    }) orelse return;
    const mach = dep.module("mach");
    const app = frontendModule(b, target, optimize, "src/app.zig", imports);
    app.addImport("mach", mach);
    // Mach adds its Objective-C bridge after Zig fetches the lazy desktop dependencies.
    app.addImport("objc", mach.import_table.get("objc") orelse return);
    app.linkSystemLibrary("archive", .{});
    app.linkSystemLibrary("sqlite3", .{});
    app.linkFramework("UniformTypeIdentifiers", .{});
    app.linkFramework("AVFoundation", .{});
    app.linkFramework("CoreMedia", .{});
    app.linkFramework("WebKit", .{});
    const player = installFrontend(b, desktop, "zaza", app, check);
    const bundle = "Zaza.app/Contents/";
    desktop.dependOn(&b.addInstallArtifact(player, .{ .dest_dir = .{ .override = .{ .custom = bundle ++ "MacOS" } } }).step);
    inline for (.{ "Info.plist", "Resources/Zaza.icns" }, .{ "Info.plist", "Zaza.icns" }) |dest, source| {
        desktop.dependOn(&b.addInstallFile(b.path("src/desktop/branding/" ++ source), bundle ++ dest).step);
    }
    desktop.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("vendor/emibios"), .install_dir = .prefix, .install_subdir = bundle ++ "Resources/licenses/emibios", .include_extensions = &.{ "LICENSE", "NOTICE" } }).step);
    desktop.dependOn(&b.addInstallFile(parser.path("LICENCE"), bundle ++ "Resources/licenses/ini/LICENCE").step);
    runStep(b, "run", "Run the desktop player", b.addRunArtifact(player));
}

fn addTests(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, bios: Build.LazyPath, ini: *Module, block_jit: bool) void {
    const rom = b.addWriteFiles().add("direct-sound.gba", &@import("test/direct_sound_rom.zig").rom);
    const install = b.addInstallFile(rom, "roms/direct-sound.gba");
    b.step("audio-test-rom", "Install the silent Direct Sound test cartridge").dependOn(&install.step);

    const module = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize });
    addNativeBackend(b, module, target, block_jit);
    module.linkSystemLibrary("sqlite3", .{});
    if (target.result.os.tag == .macos) module.linkSystemLibrary("archive", .{});
    module.addImport("libzaza", module);
    module.addImport("ini", ini);
    module.addAnonymousImport("direct_sound_rom", .{ .root_source_file = rom });
    module.addAnonymousImport("emibios", .{ .root_source_file = bios });
    const checkpoint = b.option([]const u8, "checkpoint-rom", "Additional cartridge for the frame-360 checkpoint test");
    const options = b.addOptions();
    options.addOption(bool, "external_checkpoint", checkpoint != null);
    module.addOptions("test_options", options);
    if (checkpoint) |path| module.addAnonymousImport("checkpoint_rom", .{ .root_source_file = b.path(path) });
    const unit_tests = b.addTest(.{ .root_module = module, .filters = if (b.option([]const u8, "test-filter", "Run matching unit tests")) |filter| &.{filter} else &.{} });
    // Debug differential tests hold several complete machines and compare their buses.
    unit_tests.stack_size = 32 * 1024 * 1024;
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(unit_tests).step);
}

fn addCpuTests(b: *Build, optimize: std.builtin.OptimizeMode) void {
    // Configure the host runner and fetch its vectors only when cputest is requested.
    const description = "Run supported ARM7TDMI SingleStepTests vectors";
    if (!(b.option(bool, "cputest-internal", "Configure CPU vector tests") orelse false)) {
        const command = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "cputest", "-Dcputest-internal=true" });
        command.addArgs(&.{ b.fmt("-Doptimize={s}", .{@tagName(optimize)}), "--" });
        runStep(b, "cputest", description, command);
        return;
    }

    const vectors = b.lazyDependency("arm7tdmi_vectors", .{}) orelse return;
    const styling = b.lazyDependency("chameleon", .{ .target = b.graph.host, .optimize = optimize }) orelse return;
    const module = b.createModule(.{ .root_source_file = b.path("test/cputest.zig"), .target = b.graph.host, .optimize = optimize });
    module.addImport("cpu", b.createModule(.{ .root_source_file = b.path("src/core/cpu.zig") }));
    module.addImport("chameleon", styling.module("chameleon"));
    const exe = b.addExecutable(.{ .name = "cputest", .root_module = module });
    const run = b.addRunArtifact(exe);
    run.addDirectoryArg(vectors.path("v1"));
    runStep(b, "cputest", description, run);
}

fn runStep(b: *Build, name: []const u8, description: []const u8, run: *Build.Step.Run) void {
    if (b.args) |args| run.addArgs(args);
    b.step(name, description).dependOn(&run.step);
}

fn addNativeBackend(b: *Build, module: *Module, target: Build.ResolvedTarget, block_jit: bool) void {
    const options = b.addOptions();
    options.addOption(bool, "linked_blocks", block_jit);
    module.addOptions("jit_options", options);
    if (@import("src/core/jit/target.zig").supports(target.result)) {
        module.link_libc = true;
        module.addCSourceFile(.{ .file = b.path("src/core/jit/platform.c") });
    }
}
