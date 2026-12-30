const std = @import("std");
const Build = std.Build;
const Module = Build.Module;
const notice_files = .{ "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES" };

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

    const web_player = addWeb(b, optimize, bios);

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
    const retro_module = frontendModule(b, target, optimize, "src/libretro.zig", &.{.{ .name = "libzaza", .module = lib }});
    // Stripping at compile time also omits Zig's stack symbolizer from the core.
    retro_module.strip = b.option(bool, "libretro-strip", "Strip libretro debug info and stack traces (default in ReleaseFast and ReleaseSmall)") orelse
        (optimize == .ReleaseFast or optimize == .ReleaseSmall);
    // The interpreter runs synchronously. Avoid ELF TLS on pre-Q Android.
    if (target.result.abi.isAndroid() and !@import("src/core/jit/target.zig").supports(target.result)) {
        retro_module.single_threaded = true;
        // Zig's page allocator calls getauxval. Android resolves it only when
        // the core declares libc.so as a dependency. This link-only stub
        // supplies the symbol without requiring an NDK or shipping a libc.
        const android_libc = b.createModule(.{ .target = target, .optimize = optimize });
        android_libc.addAssemblyFile(b.addWriteFiles().add("android-libc.s",
            \\.text
            \\.global getauxval
            \\.type getauxval, %function
            \\getauxval:
            \\.long 0
        ));
        const stub = b.addLibrary(.{ .name = "c", .linkage = .dynamic, .root_module = android_libc });
        // Pass the file directly so the build cache never enters DT_RUNPATH.
        retro_module.addObjectFile(stub.getEmittedBin());
    }
    const retro = b.addLibrary(.{ .name = "zaza_libretro", .linkage = .dynamic, .root_module = retro_module, .use_llvm = emulatorLlvm(retro_module) });
    const retro_step = b.step("libretro", "Install the Zaza libretro core");
    retro_step.dependOn(notices);
    retro_step.dependOn(&b.addInstallArtifact(retro, .{}).step);
    const core_info = b.path("assets/libzaza_libretro.info");
    retro_step.dependOn(&b.addInstallFile(core_info, "lib/libzaza_libretro.info").step);
    const c_lib = b.step("c-lib", "Install the Zaza C header and native libraries");
    c_lib.dependOn(notices);
    c_lib.dependOn(&b.addInstallFile(b.path("include/zaza.h"), "include/zaza.h").step);
    inline for (.{ .static, .dynamic }) |linkage| {
        const module = frontendModule(b, target, optimize, "src/c_api.zig", &.{
            .{ .name = "libzaza", .module = lib },
        });
        // Static SDK consumers may link into PIE executables or shared libraries.
        module.pic = true;
        const native = b.addLibrary(.{
            .name = "zaza",
            .linkage = linkage,
            .root_module = module,
            .use_llvm = emulatorLlvm(module),
        });
        if (linkage == .static) {
            native.bundle_compiler_rt = true;
            native.bundle_ubsan_rt = optimize == .Debug or optimize == .ReleaseSafe;
        }
        if (linkage == .static and target.result.os.tag == .macos and
            @import("builtin").os.tag == .macos)
        {
            // The pinned Zig archiver misaligns 64-bit Mach-O members. Repack
            // with Apple's archiver so the system linker accepts every object.
            const pack = b.addSystemCommand(&.{
                "sh",        "-ec",
                \\case "$1" in /*) archive=$1 ;; *) archive=$PWD/$1 ;; esac
                \\cd "$(dirname "$2")"
                \\ar -x "$archive"
                \\chmod u+r ./*.o
                \\libtool -static -o libzaza.a ./*.o
                ,
                "pack-zaza",
            });
            pack.addFileArg(native.getEmittedBin());
            const archive = pack.addOutputFileArg("libzaza.a");
            c_lib.dependOn(&b.addInstallFile(archive, "lib/libzaza.a").step);
        } else {
            c_lib.dependOn(&b.addInstallArtifact(native, .{}).step);
        }
    }

    // Headless usage
    const cli_step = b.step("cli", "Install the headless CLI");
    cli_step.dependOn(notices);
    const build_info = b.addOptions();
    var git_status: u8 = undefined;
    const revision = b.option([]const u8, "build-revision", "Override the Git revision in build metadata") orelse
        b.runAllowFail(&.{ "git", "describe", "--always", "--dirty" }, &git_status, .ignore) catch "unknown";
    build_info.addOption([]const u8, "revision", std.mem.trimEnd(u8, revision, "\r\n"));
    // Connect requires a numeric client version, including for development builds.
    const tag = b.option([]const u8, "release-version", "Release tag for the desktop client") orelse
        b.runAllowFail(&.{ "git", "describe", "--tags", "--abbrev=0", "--match", "v[0-9]*" }, &git_status, .ignore) catch @import("build.zig.zon").version;
    const version = std.SemanticVersion.parse(std.mem.trim(u8, tag, "v\r\n")) catch @panic("Invalid release version");
    build_info.addOption([]const u8, "version", b.fmt("{d}.{d}.{d}", .{ version.major, version.minor, version.patch }));
    build_info.addOption(bool, "block_jit", block_jit);
    const cli = installFrontend(b, cli_step, "zaza-cli", frontendModule(b, target, optimize, "src/main.zig", imports), check);
    cli.root_module.addOptions("build_info", build_info);
    inline for (notice_files ++ .{ "index.html", "zaza.mjs", "zaza.wasm" }) |file| {
        cli.root_module.addAnonymousImport(file, .{ .root_source_file = web_player.path(b, file) });
    }
    if (target.result.os.tag == .linux) cli.root_module.link_libc = false;
    runStep(b, "run-cli", "Run the headless CLI", b.addRunArtifact(cli));

    const video_module = frontendModule(b, target, optimize, "test/bench_video.zig", &.{.{ .name = "libzaza", .module = lib }});
    const video_bench = emulatorExecutable(b, "zaza-bench-video", video_module);
    runStep(b, "bench-video", "Verify and time single-threaded and threaded software video", b.addRunArtifact(video_bench));

    const branch_module = frontendModule(b, target, optimize, "test/bench_branches.zig", &.{.{ .name = "libzaza", .module = lib }});
    const branches = emulatorExecutable(b, "zaza-bench-branches", branch_module);
    runStep(b, "bench-branches", "Benchmark checkpoint branches on a cartridge", b.addRunArtifact(branches));

    const regression = b.addSystemCommand(&.{"python3"});
    regression.addFileArg(b.path("test/branch_regression.py"));
    regression.addArtifactArg(branches);
    runStep(b, "bench-regression", "Compare headless branch performance and output digests", regression);

    const audio_buffer = frontendModule(b, target, optimize, "src/desktop/playback_buffer.zig", &.{.{ .name = "libzaza", .module = lib }});
    const audio_bench = frontendModule(b, target, optimize, "test/bench_audio.zig", &.{
        .{ .name = "playback_buffer", .module = audio_buffer },
        .{ .name = "libzaza", .module = lib },
    });
    const audio = emulatorExecutable(b, "zaza-bench-audio", audio_bench);
    runStep(b, "bench-audio", "Measure desktop audio buffering and resampling without an output device", b.addRunArtifact(audio));

    const screenshot = frontendModule(b, target, optimize, "src/media/screenshot.zig", &.{.{ .name = "libzaza", .module = lib }});
    const navigation = frontendModule(b, target, optimize, "examples/pallet_town.zig", &.{
        .{ .name = "libzaza", .module = lib },
        .{ .name = "screenshot", .module = screenshot },
    });
    const example = emulatorExecutable(b, "pallet-town", navigation);
    runStep(b, "example-pallet-town", "Navigate to the Pallet Town sign using the framebuffer", b.addRunArtifact(example));

    // Tests
    const desktop_supported = (target.result.os.tag == .macos or target.result.os.tag == .linux) and
        (target.result.cpu.arch == .aarch64 or target.result.cpu.arch == .x86_64) and b.dep_prefix.len == 0;
    const archive = archiveReader(b, target, optimize) orelse return;
    // The upstream CLI's build script only accepts desktop targets. Resolve its
    // sources on the host and compile the archive library for Zaza's target.
    const rar = b.lazyDependency("rarz", .{}) orelse return;
    const bindings = rarBindings(b, rar, target, optimize);
    cli.root_module.addImport("z7z", archive);
    cli.root_module.addImport("rarz", bindings);
    cli_step.dependOn(&b.addInstallFile(rar.path("LICENSE"), "share/licenses/rarz/LICENSE").step);
    addTests(b, target, optimize, bios, parser.module("ini"), archive, bindings, block_jit, build_info);
    addCpuTests(b, optimize);

    // Desktop app
    const desktop = b.step("desktop", "Install the desktop player");
    if (desktop_supported) {
        desktop.dependOn(notices);
        addDesktop(b, target, optimize, imports, check, desktop, parser, archive, bindings, rar.path("LICENSE"), build_info);
    } else if (b.dep_prefix.len == 0) {
        desktop.dependOn(&b.addFail("Desktop playback requires ARM64 or x86-64 macOS or Linux.").step);
    }
}

fn addWeb(b: *Build, optimize: std.builtin.OptimizeMode, bios: Build.LazyPath) Build.LazyPath {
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
    inline for (notice_files) |file| {
        _ = package.addCopyFile(b.path(file), file);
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
    return player_files;
}

fn installNotices(b: *Build, parser: *Build.Dependency) *Build.Step {
    const notices = b.step("notices", "Install project and dependency license notices");
    inline for (notice_files) |file| {
        notices.dependOn(&b.addInstallFile(b.path(file), "share/licenses/" ++ file).step);
    }
    const licence = b.addInstallFile(parser.path("LICENCE"), "share/licenses/ini/LICENCE");
    notices.dependOn(&licence.step);
    return notices;
}

fn frontendModule(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, path: []const u8, imports: []const Module.Import) *Module {
    return b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize, .imports = imports });
}

// The pinned Zig x86 backend miscompiles indexed display effects and ARM
// bit-buffer flags in Debug. Keep the emulator and its differential tests on
// the same backend until both paths pass with a newer toolchain.
fn emulatorLlvm(module: *Module) ?bool {
    const target = module.resolved_target.?.result;
    if (module.optimize == .Debug and target.os.tag == .linux and target.cpu.arch == .x86_64) return true;
    return null;
}

fn emulatorExecutable(b: *Build, name: []const u8, module: *Module) *Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = module, .use_llvm = emulatorLlvm(module) });
}

fn installFrontend(b: *Build, step: *Build.Step, name: []const u8, module: *Module, check: *Build.Step) *Build.Step.Compile {
    const exe = emulatorExecutable(b, name, module);
    check.dependOn(&exe.step);
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    b.getInstallStep().dependOn(step);
    return exe;
}

// Upstream's module root exports the C ABI. Expose the decoder and apply the
// header bounds checks in the build cache, leaving fetched sources untouched.
fn archiveReader(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?*Module {
    const dep = b.lazyDependency("z7z", .{ .target = target, .optimize = optimize }) orelse return null;
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(dep.path("src"), "", .{ .exclude_extensions = &.{ "reader.zig", "metadata.zig" } });
    inline for (.{ "reader.zig", "metadata.zig" }) |name| {
        const patch = b.addSystemCommand(&.{ "patch", "-s", "-o" });
        const patched = patch.addOutputFileArg(name);
        patch.addFileArg(dep.path("src/" ++ name));
        patch.addFileArg(b.path("patches/z7z/" ++ name ++ ".patch"));
        _ = files.addCopyFile(patched, name);
    }
    const root = files.addCopyFile(b.path("patches/z7z/reader_module.zig"), "reader_module.zig");
    const bz = dep.module("z7z").import_table.get("bzip2z").?;
    // The reader uses the Zig decoder, which accepts our allocator.
    if (target.result.os.tag == .linux) bz.link_libc = null;
    return b.createModule(.{ .root_source_file = root, .target = target, .optimize = optimize, .imports = &.{.{ .name = "bzip2z", .module = bz }} });
}

fn rarBindings(b: *Build, dep: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Module {
    const core = b.createModule(.{ .root_source_file = dep.path("src/lib/root.zig"), .target = target, .optimize = optimize });
    if (target.result.os.tag != .linux) core.link_libc = true;
    if (target.result.cpu.arch == .aarch64 and std.Target.aarch64.featureSetHas(target.result.cpu.features, .crc)) {
        core.addCSourceFile(.{ .file = dep.path("src/lib/crc32_arm.c"), .flags = &.{ "-march=armv8-a+crc", "-O3" } });
    }
    const bindings = b.addTranslateC(.{ .root_source_file = dep.path("include/rarz.h"), .target = target, .optimize = optimize }).createModule();
    if (target.result.os.tag == .linux) bindings.link_libc = null;
    bindings.linkLibrary(b.addLibrary(.{ .name = "rarz", .linkage = .static, .root_module = core }));
    return bindings;
}

fn patchMach(b: *Build, dep: *Build.Dependency, mach: *Module, comptime paths: []const []const u8) void {
    var exclude: [paths.len][]const u8 = undefined;
    inline for (paths, 0..) |path, i| exclude[i] = std.fs.path.basename(path);
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(dep.path("src"), "", .{ .exclude_extensions = &exclude });
    inline for (paths) |path| {
        const name = std.fs.path.basename(path);
        const patch = b.addSystemCommand(&.{ "patch", "-s", "-o" });
        const patched = patch.addOutputFileArg(name);
        patch.addFileArg(dep.path("src/" ++ path));
        patch.addFileArg(b.path(b.fmt("patches/mach/{s}.patch", .{name})));
        _ = files.addCopyFile(patched, path);
    }
    mach.root_source_file = files.getDirectory().path(b, "main.zig");
}

fn addLinuxInput(b: *Build, module: *Module, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const header = b.addWriteFiles().add("linux_input.h", "#include <linux/input.h>\n");
    module.addImport("linux_input", b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize }).createModule());
}

fn addAchievements(b: *Build, module: *Module, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?Build.LazyPath {
    const dep = b.lazyDependency("rcheevos", .{}) orelse return null;
    const api = b.addWriteFiles().add("rcheevos.h", "#include <rc_client.h>\n#include <rc_api_runtime.h>\n");
    const translate = b.addTranslateC(.{ .root_source_file = api, .target = target, .optimize = optimize });
    translate.addIncludePath(dep.path("include"));
    const bindings = translate.createModule();
    const client = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    client.addIncludePath(dep.path("include"));
    // GBA uses the whole ROM MD5. No disc readers, external clients or editor.
    // Use Clang's offsetof and unsigned shifts in the upstream parser.
    const files = b.addWriteFiles();
    const patched: []const []const u8 = &.{ "rc_internal.h", "runtime_progress.c" };
    _ = files.addCopyDirectory(dep.path("src"), "", .{ .exclude_extensions = patched });
    inline for (patched) |name| {
        const patch = b.addSystemCommand(&.{ "patch", "-s", "-o" });
        const output = patch.addOutputFileArg(name);
        patch.addFileArg(dep.path("src/rcheevos/" ++ name));
        patch.addFileArg(b.path("patches/rcheevos/" ++ name ++ ".patch"));
        _ = files.addCopyFile(output, "rcheevos/" ++ name);
    }
    client.addCSourceFiles(.{ .root = files.getDirectory(), .files = &.{
        "rc_client.c",          "rc_compat.c",           "rc_util.c",               "rc_version.c",       "rhash/md5.c",
        "rapi/rc_api_common.c", "rapi/rc_api_runtime.c", "rapi/rc_api_user.c",      "rapi/rc_api_info.c", "rcheevos/alloc.c",
        "rcheevos/condition.c", "rcheevos/condset.c",    "rcheevos/consoleinfo.c",  "rcheevos/format.c",  "rcheevos/lboard.c",
        "rcheevos/memref.c",    "rcheevos/operand.c",    "rcheevos/richpresence.c", "rcheevos/runtime.c", "rcheevos/runtime_progress.c",
        "rcheevos/trigger.c",   "rcheevos/value.c",
    } });
    bindings.linkLibrary(b.addLibrary(.{ .name = "rcheevos", .linkage = .static, .root_module = client }));
    module.addImport("rcheevos", bindings);
    return dep.path("LICENSE");
}

fn speedrunBindings(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?*Module {
    const name: []const u8 = switch (target.result.os.tag) {
        .macos => switch (target.result.cpu.arch) {
            .aarch64 => "livesplit_macos_arm64",
            .x86_64 => "livesplit_macos_x64",
            else => @panic("Unsupported speedrun timer architecture"),
        },
        .linux => switch (target.result.cpu.arch) {
            .aarch64 => "livesplit_linux_arm64",
            .x86_64 => "livesplit_linux_x64",
            else => @panic("Unsupported speedrun timer architecture"),
        },
        else => unreachable,
    };
    const dep = b.lazyDependency(name, .{}) orelse return null;
    const module = b.addTranslateC(.{ .root_source_file = dep.path("bindings/livesplit_core.h"), .target = target, .optimize = optimize }).createModule();
    module.addObjectFile(dep.path("liblivesplit_core.a"));
    module.link_libc = true;
    if (target.result.os.tag == .macos) {
        inline for (.{ "Carbon", "CoreFoundation", "CoreGraphics", "AppKit" }) |framework| module.linkFramework(framework, .{});
        module.linkSystemLibrary("iconv", .{});
        module.linkSystemLibrary("objc", .{});
    } else {
        inline for (.{ "gcc_s", "util", "rt", "pthread", "m", "dl" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    return module;
}

fn addDesktop(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, imports: []const Module.Import, check: *Build.Step, desktop: *Build.Step, parser: *Build.Dependency, archive: *Module, rar: *Module, rar_license: Build.LazyPath, build_info: *Build.Step.Options) void {
    const dep = b.lazyDependency("mach", .{
        .target = target,
        .optimize = optimize,
        .core = true,
        .sysaudio = true,
    }) orelse return;
    const mach = dep.module("mach");
    const app = frontendModule(b, target, optimize, "src/app.zig", imports);
    const rc_license = addAchievements(b, app, target, optimize) orelse return;
    const timer = speedrunBindings(b, target, optimize) orelse return;
    app.addImport("livesplit", timer);
    const speedrun_test = frontendModule(b, target, optimize, "src/desktop/speedrun_timer.zig", imports);
    speedrun_test.addImport("livesplit", timer);
    const timer_tests = b.addTest(.{ .root_module = speedrun_test, .use_llvm = emulatorLlvm(speedrun_test) });
    b.step("test-speedrun", "Test desktop split history through the LiveSplit C API").dependOn(&b.addRunArtifact(timer_tests).step);
    const fixture = b.step("speedrun-fixture", "Install the autosplitter demo ROM, splits and JSON file");
    const fixture_files = b.addWriteFiles();
    const fixture_rom = fixture_files.add("autosplitter-demo.gba", &@import("src/desktop/speedrun/fixture.zig").rom);
    fixture.dependOn(&b.addInstallFile(fixture_rom, "roms/autosplitter-demo.gba").step);
    fixture.dependOn(&b.addInstallFile(b.path("src/desktop/speedrun/fixture.json"), "roms/autosplitter-demo.json").step);
    fixture.dependOn(&b.addInstallFile(b.path("src/desktop/speedrun/fixture.lss"), "roms/autosplitter-demo.lss").step);
    const licenses = b.path("src/desktop/speedrun/LICENSES.txt");
    const locations: []const []const u8 = if (target.result.os.tag == .macos) &.{ "share/licenses/speedrun/", "Zaza.app/Contents/Resources/licenses/speedrun/" } else &.{"share/licenses/speedrun/"};
    for (locations) |location| {
        desktop.dependOn(&b.addInstallFile(licenses, b.fmt("{s}LICENSES.txt", .{location})).step);
    }
    desktop.dependOn(&b.addInstallFile(rc_license, "share/licenses/rcheevos/LICENSE").step);
    app.addOptions("build_info", build_info);
    app.addImport("z7z", archive);
    app.addImport("rarz", rar);
    app.addImport("mach", mach);
    desktop.dependOn(&b.addInstallFile(rar_license, "share/licenses/rarz/LICENSE").step);
    if (target.result.os.tag == .linux) {
        addLinuxInput(b, app, target, optimize);
        // The native display callbacks and the player share a single drop queue.
        const drop = b.createModule(.{ .root_source_file = b.path("src/desktop/linux_drop.zig"), .target = target, .optimize = optimize });
        mach.addImport("linux_drop", drop);
        app.addImport("linux_drop", drop);
        const activation = b.createModule(.{ .root_source_file = b.path("src/desktop/linux_activation.zig"), .target = target, .optimize = optimize });
        mach.addImport("linux_activation", activation);
        app.addImport("linux_activation", activation);
        // XPending reads new input from the X server even when the local queue is empty.
        // Release the last Vulkan swap chain before destroying the surface.
        // Stop the PulseAudio thread before disconnecting its context.
        patchMach(b, dep, mach, &.{ "core/linux/X11.zig", "core/linux/Wayland.zig", "sysgpu/vulkan.zig", "sysaudio/pulseaudio.zig" });
        desktop.dependOn(&b.addInstallFile(b.path("src/desktop/branding/zaza-replay.xml"), "share/mime/packages/zaza-replay.xml").step);
        desktop.dependOn(&b.addInstallFile(b.path("src/desktop/branding/zaza.desktop"), "share/applications/zaza.desktop").step);
        desktop.dependOn(&b.addInstallFile(b.path("src/desktop/branding/sunset.svg"), "share/icons/hicolor/scalable/apps/zaza.svg").step);
        const player = installFrontend(b, desktop, "zaza", app, check);
        runStep(b, "run", "Run the desktop player", b.addRunArtifact(player));
        return;
    }
    patchMach(b, dep, mach, &.{ "Core.zig", "sysgpu/metal.zig" });
    // Mach adds its Objective-C bridge after Zig fetches the lazy desktop dependencies.
    app.addImport("objc", mach.import_table.get("objc") orelse return);
    app.linkFramework("Security", .{});
    app.linkFramework("UniformTypeIdentifiers", .{});
    app.linkFramework("AVFoundation", .{});
    app.linkFramework("CoreMedia", .{});
    app.linkFramework("WebKit", .{});
    app.linkFramework("CoreHaptics", .{});
    app.linkFramework("GameController", .{});
    app.linkFramework("IOKit", .{});
    // Mach selects a stub GPU for Zig test binaries. Use its production Metal backend.
    const gpu_check = b.addExecutable(.{ .name = "desktop-gpu-check", .root_module = b.createModule(.{
        .root_source_file = b.path("test/desktop_gpu.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mach", .module = mach },
            .{ .name = "objc", .module = mach.import_table.get("objc").? },
        },
    }) });
    b.step("test-desktop-gpu", "Verify desktop GPU loss handling offscreen").dependOn(&b.addRunArtifact(gpu_check).step);
    const player = installFrontend(b, desktop, "zaza", app, check);
    const bundle = "Zaza.app/Contents/";
    desktop.dependOn(&b.addInstallArtifact(player, .{ .dest_dir = .{ .override = .{ .custom = bundle ++ "MacOS" } } }).step);
    inline for (.{ "Info.plist", "Resources/Zaza.icns" }, .{ "Info.plist", "Zaza.icns" }) |dest, source| {
        desktop.dependOn(&b.addInstallFile(b.path("src/desktop/branding/" ++ source), bundle ++ dest).step);
    }
    inline for (notice_files) |file| {
        desktop.dependOn(&b.addInstallFile(b.path(file), bundle ++ "Resources/licenses/" ++ file).step);
    }
    desktop.dependOn(&b.addInstallFile(rc_license, bundle ++ "Resources/licenses/rcheevos/LICENSE").step);
    desktop.dependOn(&b.addInstallFile(parser.path("LICENCE"), bundle ++ "Resources/licenses/ini/LICENCE").step);
    desktop.dependOn(&b.addInstallFile(rar_license, bundle ++ "Resources/licenses/rarz/LICENSE").step);
    runStep(b, "run", "Run the desktop player", b.addRunArtifact(player));
}

fn addTests(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, bios: Build.LazyPath, ini: *Module, archive: *Module, rar: *Module, block_jit: bool, build_info: *Build.Step.Options) void {
    const rom = b.addWriteFiles().add("direct-sound.gba", &@import("test/direct_sound_rom.zig").rom);
    const install = b.addInstallFile(rom, "roms/direct-sound.gba");
    b.step("audio-test-rom", "Install the silent Direct Sound test cartridge").dependOn(&install.step);

    const module = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize });
    addNativeBackend(b, module, target, block_jit);
    if (target.result.os.tag == .linux) addLinuxInput(b, module, target, optimize);
    module.addImport("rarz", rar);
    module.addImport("z7z", archive);
    _ = addAchievements(b, module, target, optimize);
    module.addImport("libzaza", module);
    module.addImport("ini", ini);
    module.addAnonymousImport("direct_sound_rom", .{ .root_source_file = rom });
    module.addAnonymousImport("emibios", .{ .root_source_file = bios });
    const checkpoint = b.option([]const u8, "checkpoint-rom", "Additional cartridge for the frame-360 checkpoint test");
    const options = b.addOptions();
    options.addOption(bool, "external_checkpoint", checkpoint != null);
    options.addOption(?[]const u8, "wireless_rom", b.option([]const u8, "wireless-rom", "Ice Climber (USA, Europe) ROM for the wireless multiplayer test"));
    module.addOptions("test_options", options);
    module.addOptions("build_info", build_info);
    if (checkpoint) |path| module.addAnonymousImport("checkpoint_rom", .{ .root_source_file = b.path(path) });
    const unit_tests = b.addTest(.{
        .root_module = module,
        .use_llvm = emulatorLlvm(module),
        .filters = if (b.option([]const u8, "test-filter", "Run matching unit tests")) |filter| &.{filter} else &.{},
    });
    // The IRQ replay test keeps multiple machines live in a ~35 MiB debug frame.
    unit_tests.stack_size = 48 * 1024 * 1024;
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
    module.addImport("test_api", b.createModule(.{ .root_source_file = b.path("src/tests.zig") }));
    module.addImport("chameleon", styling.module("chameleon"));
    const exe = emulatorExecutable(b, "cputest", module);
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
    if (target.result.os.tag == .macos and @import("src/core/jit/target.zig").supports(target.result)) {
        module.link_libc = true;
    }
}
