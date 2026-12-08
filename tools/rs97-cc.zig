//! Drop-in cross-compiler wrapper (`rs97-cc` / `rs97-c++`) for building C and C++17/20
//! projects natively on Windows, Linux, and macOS targeting RS-97 Plus (RetroFW 2.3+).
//!
//! Invokes `zig cc` / `zig c++` + `zig ld.lld` with exact silicon-verified JZ4760B flags:
//!   - MIPS32r1 (`-mcpu=mips32`, O32, hard-float FP32, legacy NaN, no MIPS16, no MIPS32r2)
//!   - Dynamic uClibc-ng 1.0.39 (`/lib/ld-uClibc.so.0`, `--hash-style=sysv`, `--image-base=0x00400000`)
//!   - RetroFW 2.3+ Windows-safe sysroot (SDL2 2.30.11, SDL2_image/mixer/ttf/gfx, FreeType, libstdc++)
//!   - Automatic `sdk/c` include path for `libgc200.h`, `libjzaux.h`, `rs97_mxu.h`
//!   - Optional `--rs97-static` switches to zero-sysroot static `mipsel-linux-musleabihf`!
//!
//! Environment overrides:
//!   RS97_ZIG      - path to `zig` executable (default: "zig" on PATH)
//!   RS97_SYSROOT  - path to extracted RetroFW 2.3+ sysroot directory
//!   RS97_SDK_C    - path to `rs97-zig-sdk/sdk/c` headers
//!   RS97_CXX=1    - force C++ mode (also auto-detected if argv[0] contains "++" or "cxx")
const std = @import("std");

fn isSourceFile(arg: []const u8) bool {
    const exts = [_][]const u8{ ".c", ".cc", ".cpp", ".cxx", ".C", ".S", ".s" };
    for (exts) |e| {
        if (std.mem.endsWith(u8, arg, e)) return true;
    }
    return false;
}

fn isObjectOrArchive(arg: []const u8) bool {
    return std.mem.endsWith(u8, arg, ".o") or
        std.mem.endsWith(u8, arg, ".a") or
        std.mem.endsWith(u8, arg, ".so");
}

fn runAndCheck(alloc: std.mem.Allocator, argv: []const []const u8) !void {
    var child = std.process.Child.init(argv, alloc);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    const term = try child.spawnAndWait();
    switch (term) {
        .Exited => |code| if (code != 0) std.process.exit(code),
        else => std.process.exit(1),
    }
}

pub fn main() !void {
    var gpa_impl: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa_impl.deinit();
    const alloc = gpa_impl.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const zig_bin = std.process.getEnvVarOwned(alloc, "RS97_ZIG") catch try alloc.dupe(u8, "zig");
    defer alloc.free(zig_bin);

    const env_cxx = std.process.getEnvVarOwned(alloc, "RS97_CXX") catch null;
    defer if (env_cxx) |v| alloc.free(v);

    var is_cxx = (env_cxx != null and !std.mem.eql(u8, env_cxx.?, "0"));
    if (std.mem.indexOf(u8, args[0], "++") != null or std.mem.indexOf(u8, args[0], "cxx") != null) {
        is_cxx = true;
    }

    var static_musl = false;
    var compile_only = false;
    var preprocess_only = false;
    var output_path: ?[]const u8 = null;
    var sources: std.ArrayList([]const u8) = .empty;
    defer sources.deinit(alloc);
    var compile_flags: std.ArrayList([]const u8) = .empty;
    defer compile_flags.deinit(alloc);
    var link_inputs: std.ArrayList([]const u8) = .empty;
    defer link_inputs.deinit(alloc);
    var link_flags: std.ArrayList([]const u8) = .empty;
    defer link_flags.deinit(alloc);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--rs97-static")) {
            static_musl = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--rs97-cxx")) {
            is_cxx = true;
            continue;
        }
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "-S")) {
            compile_only = true;
            try compile_flags.append(alloc, a);
            continue;
        }
        if (std.mem.eql(u8, a, "-E") or std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            preprocess_only = true;
            try compile_flags.append(alloc, a);
            continue;
        }
        if (std.mem.eql(u8, a, "-o") and i + 1 < args.len) {
            output_path = args[i + 1];
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-l") or std.mem.startsWith(u8, a, "-L")) {
            try link_flags.append(alloc, a);
            continue;
        }
        if (std.mem.startsWith(u8, a, "-Wl,")) {
            var it = std.mem.splitScalar(u8, a["-Wl,".len..], ',');
            while (it.next()) |tok| {
                try link_flags.append(alloc, tok);
            }
            continue;
        }
        if (isSourceFile(a)) {
            try sources.append(alloc, a);
            continue;
        }
        if (isObjectOrArchive(a)) {
            try link_inputs.append(alloc, a);
            continue;
        }
        try compile_flags.append(alloc, a);
    }

    // Mode A: Static musl (zero sysroot) -> pass straight through to `zig cc`/`zig c++`!
    if (static_musl) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(alloc);
        try argv.append(alloc, zig_bin);
        try argv.append(alloc, if (is_cxx) "c++" else "cc");
        try argv.append(alloc, "-target");
        try argv.append(alloc, "mipsel-linux-musleabihf");
        try argv.append(alloc, "-mcpu=mips32");
        if (!compile_only and !preprocess_only) try argv.append(alloc, "-static");
        for (args[1..]) |a| {
            if (std.mem.eql(u8, a, "--rs97-static") or std.mem.eql(u8, a, "--rs97-cxx")) continue;
            try argv.append(alloc, a);
        }
        try runAndCheck(alloc, argv.items);
        return;
    }

    // Mode B: Dynamic RetroFW 2.3+ uClibc-ng + SDL2 sysroot
    const sysroot = std.process.getEnvVarOwned(alloc, "RS97_SYSROOT") catch blk: {
        // Default: look for `.sysroot-retrofw-2.3` beside exe or CWD
        break :blk try alloc.dupe(u8, ".sysroot-retrofw-2.3");
    };
    defer alloc.free(sysroot);

    const sdk_c = std.process.getEnvVarOwned(alloc, "RS97_SDK_C") catch null;
    defer if (sdk_c) |v| alloc.free(v);

    const inc_cxx = try std.fs.path.join(alloc, &.{ sysroot, "usr", "include", "c++", "11.2.0" });
    defer alloc.free(inc_cxx);
    const inc_cxx_arch = try std.fs.path.join(alloc, &.{ sysroot, "usr", "include", "c++", "11.2.0", "mipsel-RetroFW-linux-uclibc" });
    defer alloc.free(inc_cxx_arch);
    const inc_cxx_back = try std.fs.path.join(alloc, &.{ sysroot, "usr", "include", "c++", "11.2.0", "backward" });
    defer alloc.free(inc_cxx_back);
    const inc_usr = try std.fs.path.join(alloc, &.{ sysroot, "usr", "include" });
    defer alloc.free(inc_usr);
    const inc_sdl2 = try std.fs.path.join(alloc, &.{ sysroot, "usr", "include", "SDL2" });
    defer alloc.free(inc_sdl2);

    if (compile_only or preprocess_only) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(alloc);
        try argv.appendSlice(alloc, &.{
            zig_bin,
            if (is_cxx) "c++" else "cc",
            "-target",
            "mipsel-linux-gnueabihf",
            "-mcpu=mips32",
            "-fPIC",
            "-nostdinc",
            "-nostdlib",
        });
        if (is_cxx) {
            try argv.appendSlice(alloc, &.{
                "-nostdinc++",
                "-isystem", inc_cxx,
                "-isystem", inc_cxx_arch,
                "-isystem", inc_cxx_back,
            });
        }
        try argv.appendSlice(alloc, &.{
            "-isystem", inc_usr,
            "-isystem", inc_sdl2,
        });
        if (sdk_c) |sc| {
            try argv.appendSlice(alloc, &.{ "-isystem", sc });
        }
        try argv.appendSlice(alloc, compile_flags.items);
        try argv.appendSlice(alloc, sources.items);
        if (output_path) |o| {
            try argv.appendSlice(alloc, &.{ "-o", o });
        }
        try runAndCheck(alloc, argv.items);
        return;
    }

    // Compile any source files to temporary .o files, then link with `zig ld.lld`
    var temp_objs: std.ArrayList([]u8) = .empty;
    defer {
        for (temp_objs.items) |p| {
            std.fs.cwd().deleteFile(p) catch {};
            alloc.free(p);
        }
        temp_objs.deinit(alloc);
    }

    for (sources.items, 0..) |src, idx| {
        const tmp_obj = try std.fmt.allocPrint(alloc, ".rs97_tmp_{d}.o", .{idx});
        try temp_objs.append(alloc, tmp_obj);

        var cargv: std.ArrayList([]const u8) = .empty;
        defer cargv.deinit(alloc);
        const is_c_src = std.mem.endsWith(u8, src, ".c");
        const src_cxx = !is_c_src and (is_cxx or std.mem.endsWith(u8, src, ".cpp") or std.mem.endsWith(u8, src, ".cc") or std.mem.endsWith(u8, src, ".cxx"));
        try cargv.appendSlice(alloc, &.{
            zig_bin,
            if (src_cxx) "c++" else "cc",
            "-target",
            "mipsel-linux-gnueabihf",
            "-mcpu=mips32",
            "-fPIC",
            "-nostdinc",
            "-nostdlib",
        });
        if (src_cxx) {
            try cargv.appendSlice(alloc, &.{
                "-nostdinc++",
                "-isystem", inc_cxx,
                "-isystem", inc_cxx_arch,
                "-isystem", inc_cxx_back,
            });
        }
        try cargv.appendSlice(alloc, &.{
            "-isystem", inc_usr,
            "-isystem", inc_sdl2,
        });
        if (sdk_c) |sc| {
            try cargv.appendSlice(alloc, &.{ "-isystem", sc });
        }
        for (compile_flags.items) |fl| {
            if (!src_cxx and (std.mem.startsWith(u8, fl, "-std=c++") or std.mem.startsWith(u8, fl, "-std=gnu++")))
                continue;
            try cargv.append(alloc, fl);
        }
        try cargv.appendSlice(alloc, &.{ "-c", src, "-o", tmp_obj });
        try runAndCheck(alloc, cargv.items);
    }

    // Link via `zig ld.lld` matching RetroFW 2.3+ uClibc-ng ABI
    const crt1 = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib", "crt1.o" });
    defer alloc.free(crt1);
    const crti = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib", "crti.o" });
    defer alloc.free(crti);
    const crtbegin = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib", "gcc", "crtbegin.o" });
    defer alloc.free(crtbegin);
    const crtend = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib", "gcc", "crtend.o" });
    defer alloc.free(crtend);
    const crtn = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib", "crtn.o" });
    defer alloc.free(crtn);
    const lib_dir = try std.fs.path.join(alloc, &.{ sysroot, "lib" });
    defer alloc.free(lib_dir);
    const ulib_dir = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib" });
    defer alloc.free(ulib_dir);
    const gcclib_dir = try std.fs.path.join(alloc, &.{ sysroot, "usr", "lib", "gcc" });
    defer alloc.free(gcclib_dir);
    const sysroot_flag = try std.fmt.allocPrint(alloc, "--sysroot={s}", .{sysroot});
    defer alloc.free(sysroot_flag);
    const l_lib = try std.fmt.allocPrint(alloc, "-L{s}", .{lib_dir});
    defer alloc.free(l_lib);
    const l_ulib = try std.fmt.allocPrint(alloc, "-L{s}", .{ulib_dir});
    defer alloc.free(l_ulib);
    const l_gcc = try std.fmt.allocPrint(alloc, "-L{s}", .{gcclib_dir});
    defer alloc.free(l_gcc);

    var largv: std.ArrayList([]const u8) = .empty;
    defer largv.deinit(alloc);
    try largv.appendSlice(alloc, &.{
        zig_bin,
        "ld.lld",
        sysroot_flag,
        "-m", "elf32ltsmip",
        "--hash-style=sysv",
        "--eh-frame-hdr",
        "--image-base=0x00400000",
        "-dynamic-linker", "/lib/ld-uClibc.so.0",
        "-o", output_path orelse "a.out",
        crt1, crti, crtbegin,
    });
    for (temp_objs.items) |o| try largv.append(alloc, o);
    for (link_inputs.items) |o| try largv.append(alloc, o);
    try largv.appendSlice(alloc, &.{ l_lib, l_ulib, l_gcc });
    try largv.appendSlice(alloc, link_flags.items);
    if (is_cxx) {
        try largv.appendSlice(alloc, &.{ "-lstdc++", "-lm" });
    }
    try largv.appendSlice(alloc, &.{
        "-lc", "-lgcc", "--as-needed", "-lgcc_s", "--no-as-needed",
        crtend, crtn,
    });

    try runAndCheck(alloc, largv.items);
}
