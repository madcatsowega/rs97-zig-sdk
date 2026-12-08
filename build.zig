//! RS-97 Plus (Ingenic JZ4760B / RetroFW 2.3+) Native Cross-Platform Zig SDK
//!
//! Supports Windows, Linux, and macOS hosts with ZERO WSL / MSYS2 / Buildroot:
//!   - Mode A: Pure static `mipsel-linux-musleabihf` (MIPS32r1 hard-float FP32, zero sysroot)
//!   - Mode B: Dynamic RetroFW 2.3+ `uClibc-ng 1.0.39` + `SDL2 2.30.11` + `libstdc++` (Windows-safe sysroot)
//!   - Mode C: Bare-metal 330 MHz AUX Core firmware (`mipsel-freestanding-eabi` @ `0xF4000000` TCSM1)
//!   - Pure-Zig `-comp gzip` SquashFS v4.0 `.opk` packager (`mkopk`)
//!   - Pure-Zig safe FTP+Telnet RS-97 Plus deployer (`deploy`)
//!   - Drop-in Windows/Linux C/C++ cross-compiler (`rs97-cc`)
const std = @import("std");

/// Resolved target for Mode A: Pure static Zig/C/C++ on RS-97 Plus (mipsel MIPS32r1 hard-float FP32).
pub fn targetStatic(b: *std.Build) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = .mipsel,
        .os_tag = .linux,
        .abi = .musleabihf,
        .cpu_model = .{ .explicit = &std.Target.mips.cpu.mips32 },
    });
}

/// Resolved target for Mode B object compilation (dynamic uClibc-ng + SDL2 via LLD).
pub fn targetDynamicObj(b: *std.Build) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = .mipsel,
        .os_tag = .linux,
        .abi = .gnueabihf,
        .cpu_model = .{ .explicit = &std.Target.mips.cpu.mips32 },
    });
}

/// Resolved target for Mode C: Bare-metal 330 MHz JZ4760B AUX Core (`0xF4000000` TCSM1).
pub fn targetAux(b: *std.Build) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = .mipsel,
        .os_tag = .freestanding,
        .abi = .eabi,
        .cpu_model = .{ .explicit = &std.Target.mips.cpu.mips32 },
        .cpu_features_add = std.Target.mips.featureSet(&.{.noabicalls}),
    });
}

pub const AuxFirmwareOptions = struct {
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    aux_fw_module: *std.Build.Module,
    linker_script: std.Build.LazyPath,
    elf2bin_exe: *std.Build.Step.Compile,
    /// Maximum TCSM1 bytes (including .bss); default 32 KB (JZ4760B physical limit).
    max_bytes: u32 = 32 * 1024,
    optimize: std.builtin.OptimizeMode = .ReleaseSmall,
};

/// Compile a bare-metal Zig AUX core firmware and extract a bounds-checked flat binary
/// ready for `@embedFile("aux_fw.bin")`!
pub fn addAuxFirmware(b: *std.Build, opts: AuxFirmwareOptions) std.Build.LazyPath {
    const aux_target = targetAux(b);
    const mod = b.createModule(.{
        .root_source_file = opts.root_source_file,
        .target = aux_target,
        .optimize = opts.optimize,
        .pic = false,
        .imports = &.{
            .{ .name = "rs97_aux_fw", .module = opts.aux_fw_module },
        },
    });
    const elf = b.addExecutable(.{
        .name = b.fmt("{s}.elf", .{opts.name}),
        .root_module = mod,
    });
    elf.entry = .{ .symbol_name = "_start" };
    elf.setLinkerScript(opts.linker_script);

    const run_e2b = b.addRunArtifact(opts.elf2bin_exe);
    run_e2b.addArtifactArg(elf);
    const out_bin = run_e2b.addOutputFileArg(b.fmt("{s}.bin", .{opts.name}));
    run_e2b.addArg(b.fmt("--max-bytes={d}", .{opts.max_bytes}));
    return out_bin;
}

pub const OpkOptions = struct {
    /// Output .opk filename (e.g. "gc200-demo.opk")
    opk_name: []const u8,
    /// Executable binary to place inside the .opk
    exe_file: std.Build.LazyPath,
    /// Filename of the executable inside the .opk (e.g. "gc200-demo.dge")
    exe_dest_name: []const u8,
    /// GMenuNX display name
    title: []const u8,
    comment: []const u8 = "Built with rs97-zig-sdk",
    categories: []const u8 = "games;",
    mkopk_exe: *std.Build.Step.Compile,
};

/// Stage an executable + `default.retrofw.desktop` and pack a `-comp gzip` SquashFS v4.0 `.opk`.
pub fn addOpk(b: *std.Build, opts: OpkOptions) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(opts.exe_file, opts.exe_dest_name);
    const desktop = b.fmt(
        \\[Desktop Entry]
        \\Name={s}
        \\Comment={s}
        \\Exec={s}
        \\Terminal=false
        \\Type=Application
        \\Categories={s}
        \\
    , .{ opts.title, opts.comment, opts.exe_dest_name, opts.categories });
    _ = wf.add("default.retrofw.desktop", desktop);

    const run_mkopk = b.addRunArtifact(opts.mkopk_exe);
    run_mkopk.addDirectoryArg(wf.getDirectory());
    const out_opk = run_mkopk.addOutputFileArg(opts.opk_name);
    run_mkopk.addArg(b.fmt("--exec={s}", .{opts.exe_dest_name}));
    return out_opk;
}

pub const DynamicUclibcOptions = struct {
    name: []const u8,
    sysroot_path: []const u8,
    sdk_c_dir: std.Build.LazyPath,
    zig_root_source: ?std.Build.LazyPath = null,
    rs97_module: ?*std.Build.Module = null,
    c_sources: []const std.Build.LazyPath = &.{},
    cpp_sources: []const std.Build.LazyPath = &.{},
    libs: []const []const u8 = &.{"SDL2"},
    link_libstdcxx: bool = false,
    optimize: std.builtin.OptimizeMode = .ReleaseFast,
};

/// Compile Zig/C/C++ sources to MIPS32r1 PIC objects and link dynamically against
/// RetroFW 2.3+'s Windows-safe uClibc-ng 1.0.39 + SDL2 2.30.11 sysroot via `zig ld.lld`.
pub fn addDynamicUclibcExecutable(b: *std.Build, opts: DynamicUclibcOptions) std.Build.LazyPath {
    const dyn_target = targetDynamicObj(b);
    const sys = opts.sysroot_path;

    const inc_cxx = b.pathJoin(&.{ sys, "usr", "include", "c++", "11.2.0" });
    const inc_cxx_arch = b.pathJoin(&.{ sys, "usr", "include", "c++", "11.2.0", "mipsel-RetroFW-linux-uclibc" });
    const inc_cxx_back = b.pathJoin(&.{ sys, "usr", "include", "c++", "11.2.0", "backward" });
    const inc_usr = b.pathJoin(&.{ sys, "usr", "include" });
    const inc_sdl2 = b.pathJoin(&.{ sys, "usr", "include", "SDL2" });

    var objs: std.ArrayList(std.Build.LazyPath) = .empty;
    defer objs.deinit(b.allocator);

    // 1. Optional Zig root object (+ uClibc-ng compatibility shim for stdlib)
    if (opts.zig_root_source) |zsrc| {
        const zmod = b.createModule(.{
            .root_source_file = zsrc,
            .target = dyn_target,
            .optimize = opts.optimize,
            .pic = true,
            .strip = true,
        });
        if (opts.rs97_module) |rm| {
            zmod.addImport("rs97", rm);
        }
        const zobj = b.addObject(.{
            .name = b.fmt("{s}_zig", .{opts.name}),
            .root_module = zmod,
        });
        objs.append(b.allocator, zobj.getEmittedBin()) catch @panic("OOM");

        const compat_cc = b.addSystemCommand(&.{
            b.graph.zig_exe, "cc",
            "-target", "mipsel-linux-gnueabihf",
            "-mcpu=mips32",
            "-O2", "-fPIC",
            "-nostdinc", "-nostdlib",
            "-isystem", inc_usr,
            "-c",
        });
        compat_cc.addFileArg(opts.sdk_c_dir.path(b, "uclibc_compat.c"));
        compat_cc.addArg("-o");
        const compat_obj = compat_cc.addOutputFileArg(b.fmt("{s}_uclibc_compat.o", .{opts.name}));
        objs.append(b.allocator, compat_obj) catch @panic("OOM");
    }

    // 2. C sources compiled via `zig cc` against RetroFW uClibc headers
    for (opts.c_sources, 0..) |csrc, idx| {
        const cc = b.addSystemCommand(&.{
            b.graph.zig_exe, "cc",
            "-target", "mipsel-linux-gnueabihf",
            "-mcpu=mips32",
            "-O2", "-fPIC",
            "-nostdinc", "-nostdlib",
            "-isystem", inc_usr,
            "-isystem", inc_sdl2,
            "-I",
        });
        cc.addDirectoryArg(opts.sdk_c_dir);
        cc.addArg("-c");
        cc.addFileArg(csrc);
        cc.addArg("-o");
        const obj_out = cc.addOutputFileArg(b.fmt("{s}_c{d}.o", .{ opts.name, idx }));
        objs.append(b.allocator, obj_out) catch @panic("OOM");
    }

    // 3. C++ sources compiled via `zig c++` against RetroFW libstdc++ 11.2 + uClibc headers
    for (opts.cpp_sources, 0..) |cppsrc, idx| {
        const cxx = b.addSystemCommand(&.{
            b.graph.zig_exe, "c++",
            "-target", "mipsel-linux-gnueabihf",
            "-mcpu=mips32",
            "-O2", "-fPIC", "-std=c++17",
            "-nostdinc++", "-nostdinc", "-nostdlib",
            "-isystem", inc_cxx,
            "-isystem", inc_cxx_arch,
            "-isystem", inc_cxx_back,
            "-isystem", inc_usr,
            "-isystem", inc_sdl2,
            "-I",
        });
        cxx.addDirectoryArg(opts.sdk_c_dir);
        cxx.addArg("-c");
        cxx.addFileArg(cppsrc);
        cxx.addArg("-o");
        const obj_out = cxx.addOutputFileArg(b.fmt("{s}_cpp{d}.o", .{ opts.name, idx }));
        objs.append(b.allocator, obj_out) catch @panic("OOM");
    }

    // 4. Link via `zig ld.lld` matching RetroFW 2.3+ uClibc-ng ABI
    const lld = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "ld.lld",
        b.fmt("--sysroot={s}", .{sys}),
        "-m", "elf32ltsmip",
        "--hash-style=sysv",
        "--eh-frame-hdr",
        "--image-base=0x00400000",
        "-dynamic-linker", "/lib/ld-uClibc.so.0",
        "-o",
    });
    const out_bin = lld.addOutputFileArg(opts.name);
    lld.addArgs(&.{
        b.pathJoin(&.{ sys, "usr", "lib", "crt1.o" }),
        b.pathJoin(&.{ sys, "usr", "lib", "crti.o" }),
        b.pathJoin(&.{ sys, "usr", "lib", "gcc", "crtbegin.o" }),
    });
    for (objs.items) |obj| {
        lld.addFileArg(obj);
    }
    lld.addArgs(&.{
        b.fmt("-L{s}", .{b.pathJoin(&.{ sys, "lib" })}),
        b.fmt("-L{s}", .{b.pathJoin(&.{ sys, "usr", "lib" })}),
        b.fmt("-L{s}", .{b.pathJoin(&.{ sys, "usr", "lib", "gcc" })}),
    });
    for (opts.libs) |lib| {
        lld.addArg(b.fmt("-l{s}", .{lib}));
    }
    if (opts.link_libstdcxx) {
        lld.addArgs(&.{ "-lstdc++", "-lm" });
    }
    lld.addArgs(&.{
        "-lc", "-lgcc", "--as-needed", "-lgcc_s", "--no-as-needed",
        b.pathJoin(&.{ sys, "usr", "lib", "gcc", "crtend.o" }),
        b.pathJoin(&.{ sys, "usr", "lib", "crtn.o" }),
    });

    return out_bin;
}

pub fn build(b: *std.Build) void {
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Optimization mode for RS-97 targets (default: ReleaseFast)",
    ) orelse .ReleaseFast;
    const host = b.graph.host;
    const rs97_static = targetStatic(b);
    const rs97_dyn_obj = targetDynamicObj(b);
    const rs97_aux = targetAux(b);

    const sysroot_opt = b.option(
        []const u8,
        "sysroot",
        "Path to RetroFW 2.3+ Windows-safe sysroot (default: .sysroot-retrofw-2.3)",
    ) orelse ".sysroot-retrofw-2.3";

    // Check whether the optional RetroFW 2.3+ sysroot is present on disk
    const has_sysroot = blk: {
        const probe = b.pathJoin(&.{ sysroot_opt, "usr", "include", "SDL2", "SDL.h" });
        std.fs.cwd().access(probe, .{}) catch break :blk false;
        break :blk true;
    };

    // -----------------------------------------------------------------------
    // 1. Exported Zig SDK Modules
    // -----------------------------------------------------------------------
    const rs97_mod_static = b.addModule("rs97", .{
        .root_source_file = b.path("sdk/rs97.zig"),
        .target = rs97_static,
        .optimize = optimize,
    });
    rs97_mod_static.addIncludePath(b.path("sdk/c"));
    rs97_mod_static.addCSourceFiles(.{
        .root = b.path("sdk/c"),
        .files = &.{ "libgc200.c", "libjzaux.c" },
        .flags = &.{ "-O2", "-std=gnu99" },
    });
    rs97_mod_static.link_libc = true;

    const rs97_mod_dyn = b.createModule(.{
        .root_source_file = b.path("sdk/rs97.zig"),
        .target = rs97_dyn_obj,
        .optimize = optimize,
        .pic = true,
    });

    const aux_fw_mod = b.addModule("rs97_aux_fw", .{
        .root_source_file = b.path("sdk/aux_fw.zig"),
        .target = rs97_aux,
        .optimize = .ReleaseSmall,
        .pic = false,
    });

    // -----------------------------------------------------------------------
    // 2. Cross-Platform Host Tools (Native Windows / Linux / macOS)
    // -----------------------------------------------------------------------
    const tools_step = b.step("tools", "Build native host tools (elf2bin, mkopk, deploy, rs97-cc)");

    const elf2bin = b.addExecutable(.{
        .name = "elf2bin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/elf2bin.zig"),
            .target = host,
            .optimize = .ReleaseFast,
        }),
    });
    const mkopk = b.addExecutable(.{
        .name = "mkopk",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkopk.zig"),
            .target = host,
            .optimize = .ReleaseFast,
        }),
    });
    const deploy = b.addExecutable(.{
        .name = "deploy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/deploy.zig"),
            .target = host,
            .optimize = .ReleaseFast,
        }),
    });
    const rs97_cc = b.addExecutable(.{
        .name = "rs97-cc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/rs97-cc.zig"),
            .target = host,
            .optimize = .ReleaseFast,
        }),
    });

    inline for (.{ elf2bin, mkopk, deploy, rs97_cc }) |tool| {
        const inst = b.addInstallArtifact(tool, .{});
        tools_step.dependOn(&inst.step);
        b.getInstallStep().dependOn(&inst.step);
    }

    // -----------------------------------------------------------------------
    // 3. RS-97 Plus Examples & .opk Packages
    // -----------------------------------------------------------------------
    const examples_step = b.step("examples", "Build all RS-97 Plus example binaries and .opk packages");

    // Example 01: Pure static Zig (musl + Base MXU 1.0 + threads)
    const ex01 = b.addExecutable(.{
        .name = "01_hello_static",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/01_hello_static/main.zig"),
            .target = rs97_static,
            .optimize = optimize,
            .strip = true,
            .imports = &.{.{ .name = "rs97", .module = rs97_mod_static }},
        }),
    });
    const inst_ex01 = b.addInstallArtifact(ex01, .{ .dest_dir = .{ .override = .{ .custom = "rs97" } } });
    examples_step.dependOn(&inst_ex01.step);

    // Example 02: Main CPU + Bare-Metal 330 MHz Zig AUX Firmware (DMAGP1 + MXU + IdleGuard)
    const ex02_fw_bin = addAuxFirmware(b, .{
        .name = "ex02_aux_fw",
        .root_source_file = b.path("examples/02_aux_dualcore/aux_fw.zig"),
        .aux_fw_module = aux_fw_mod,
        .linker_script = b.path("sdk/ld/aux_tcsm1.ld"),
        .elf2bin_exe = elf2bin,
    });
    const ex02_mod = b.createModule(.{
        .root_source_file = b.path("examples/02_aux_dualcore/main.zig"),
        .target = rs97_static,
        .optimize = optimize,
        .strip = true,
        .imports = &.{.{ .name = "rs97", .module = rs97_mod_static }},
    });
    ex02_mod.addAnonymousImport("aux_fw.bin", .{ .root_source_file = ex02_fw_bin });
    const ex02 = b.addExecutable(.{
        .name = "02_aux_dualcore",
        .root_module = ex02_mod,
    });
    const inst_ex02 = b.addInstallArtifact(ex02, .{ .dest_dir = .{ .override = .{ .custom = "rs97" } } });
    examples_step.dependOn(&inst_ex02.step);

    // Example 03: Direct /dev/fb0 + Vivante GC200 9-tap blur demo + .opk
    const ex03 = b.addExecutable(.{
        .name = "03_gc200_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/03_gc200_demo/main.zig"),
            .target = rs97_static,
            .optimize = optimize,
            .strip = true,
            .imports = &.{.{ .name = "rs97", .module = rs97_mod_static }},
        }),
    });
    const inst_ex03 = b.addInstallArtifact(ex03, .{ .dest_dir = .{ .override = .{ .custom = "rs97" } } });
    const ex03_opk = addOpk(b, .{
        .opk_name = "gc200-demo.opk",
        .exe_file = ex03.getEmittedBin(),
        .exe_dest_name = "gc200-demo.dge",
        .title = "GC200 Zig Demo",
        .comment = "Direct fb0 + Vivante GC200 9-tap hardware blur",
        .mkopk_exe = mkopk,
    });
    const inst_ex03_opk = b.addInstallFile(ex03_opk, "opk/gc200-demo.opk");
    examples_step.dependOn(&inst_ex03.step);
    examples_step.dependOn(&inst_ex03_opk.step);

    // Examples 04 & 05: Dynamic RetroFW 2.3+ uClibc-ng + SDL2 (built automatically when sysroot exists)
    if (has_sysroot) {
        const ex04_bin = addDynamicUclibcExecutable(b, .{
            .name = "04_sdl2_zig",
            .sysroot_path = sysroot_opt,
            .sdk_c_dir = b.path("sdk/c"),
            .zig_root_source = b.path("examples/04_sdl2_zig/main.zig"),
            .rs97_module = rs97_mod_dyn,
            .libs = &.{"SDL2"},
            .optimize = optimize,
        });
        const inst_ex04 = b.addInstallFile(ex04_bin, "rs97/04_sdl2_zig");
        const ex04_opk = addOpk(b, .{
            .opk_name = "sdl2-zig-demo.opk",
            .exe_file = ex04_bin,
            .exe_dest_name = "sdl2-zig-demo.dge",
            .title = "SDL2 Zig Demo",
            .comment = "Zig + RetroFW 2.3+ SDL2 2.30.11 dynamic uClibc",
            .mkopk_exe = mkopk,
        });
        const inst_ex04_opk = b.addInstallFile(ex04_opk, "opk/sdl2-zig-demo.opk");
        examples_step.dependOn(&inst_ex04.step);
        examples_step.dependOn(&inst_ex04_opk.step);

        const ex05_bin = addDynamicUclibcExecutable(b, .{
            .name = "05_sdl2_cpp",
            .sysroot_path = sysroot_opt,
            .sdk_c_dir = b.path("sdk/c"),
            .c_sources = &.{b.path("sdk/c/libgc200.c")},
            .cpp_sources = &.{b.path("examples/05_sdl2_cpp/main.cpp")},
            .libs = &.{"SDL2"},
            .link_libstdcxx = true,
            .optimize = optimize,
        });
        const inst_ex05 = b.addInstallFile(ex05_bin, "rs97/05_sdl2_cpp");
        const ex05_opk = addOpk(b, .{
            .opk_name = "sdl2-cpp-demo.opk",
            .exe_file = ex05_bin,
            .exe_dest_name = "sdl2-cpp-demo.dge",
            .title = "SDL2 C++17 Demo",
            .comment = "C++17 + SDL2 + GC200 + MXU built via rs97-zig-sdk",
            .mkopk_exe = mkopk,
        });
        const inst_ex05_opk = b.addInstallFile(ex05_opk, "opk/sdl2-cpp-demo.opk");
        examples_step.dependOn(&inst_ex05.step);
        examples_step.dependOn(&inst_ex05_opk.step);
    }

    b.getInstallStep().dependOn(examples_step);

    // -----------------------------------------------------------------------
    // 4. Native Host Unit Tests (`zig build test` — runs on Windows/Linux/macOS)
    // -----------------------------------------------------------------------
    const test_step = b.step("test", "Run native host unit tests (MXU scalar parity, input, RGB565)");
    const sdk_host_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("sdk/rs97.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    const run_sdk_tests = b.addRunArtifact(sdk_host_tests);
    test_step.dependOn(&run_sdk_tests.step);
}
