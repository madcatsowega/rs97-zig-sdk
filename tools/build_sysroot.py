#!/usr/bin/env python3
"""
Build a slim, symlink-free, Windows-NTFS-case-safe RetroFW 2.3+ sysroot tarball
for rs97-zig-sdk (mipsel MIPS32r1 O32 hard-float FP32 uClibc-ng 1.0.39 + SDL2 2.30.11).

Eliminates:
  - All POSIX symlinks (replaced by SONAME files + 1-line LLD INPUT() linker scripts)
  - Windows NTFS case-insensitive filename collisions (e.g. linux/netfilter/xt_*.h)
  - Unused host/debug bloat (.la files, bloated static archives)
"""
import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

DEFAULT_SDK = Path("/home/sean/retrofw-dev/sdk-2.3")

# Core shared libraries (by glob/prefix in sysroot/lib and sysroot/usr/lib)
KEEP_LIB_PATTERNS = [
    # uClibc-ng & GCC runtime
    "ld-uClibc", "libuClibc", "libc.so", "libgcc_s", "libatomic", "libstdc++",
    # SDL2 + SDL1.2 ecosystem
    "libSDL2", "libSDL-", "libSDL_", "libSDL.",
    # Graphics, fonts, compression, audio, media
    "libfreetype", "libpng", "libz.", "libbz2", "libjpeg", "libwebp", "libtiff",
    "libiconv", "libcharset", "libexpat", "libfontconfig",
    "libogg", "libvorbis", "libmad", "libmpg123", "libFLAC", "libmodplug", "libmikmod",
    "libasound", "libao", "libtremor",
    "libzip", "libarchive", "liblzma", "libncurses", "libtinfo",
]

KEEP_STATIC_FILES = {
    "crt1.o", "crti.o", "crtn.o", "Scrt1.o", "rcrt1.o",
    "uclibc_nonshared.a", "libpthread_nonshared.a",
    "libm.a", "libdl.a", "librt.a", "libpthread.a", "libcrypt.a", "libutil.a",
    "libSDL2main.a", "libSDLmain.a",
}


def get_soname(elf_path: Path) -> str | None:
    try:
        out = subprocess.check_output(
            ["readelf", "-d", str(elf_path)], stderr=subprocess.DEVNULL, text=True
        )
        for line in out.splitlines():
            if "(SONAME)" in line and "[" in line and "]" in line:
                return line.split("[", 1)[1].split("]", 1)[0]
    except Exception:
        pass
    return None


def copy_headers_case_safe(src_dir: Path, dst_dir: Path, skipped: list[str]) -> int:
    count = 0
    for root, dirs, files in os.walk(src_dir, followlinks=True):
        dirs.sort()
        files.sort()
        rel_root = Path(root).relative_to(src_dir)
        out_root = dst_dir / rel_root
        out_root.mkdir(parents=True, exist_ok=True)
        seen_lower: dict[str, str] = {}
        for fname in files:
            low = fname.lower()
            if low in seen_lower:
                # Skip Windows NTFS case-collision (Linux netfilter xt_MARK.h vs xt_mark.h)
                skipped.append(f"{rel_root / fname} (collides with {seen_lower[low]})")
                continue
            seen_lower[low] = fname
            src_f = Path(root) / fname
            if src_f.is_file():
                shutil.copy2(src_f, out_root / fname)
                count += 1
    return count


def should_keep_lib(name: str) -> bool:
    if name.endswith(".la") or name.endswith(".py"):
        return False
    if name in KEEP_STATIC_FILES:
        return True
    if ".so" in name:
        return any(name.startswith(p) for p in KEEP_LIB_PATTERNS)
    return False


def populate_lib_dir(src_dir: Path, dst_dir: Path) -> tuple[int, int]:
    """Copy real .so files under their SONAME (or basename) and convert symlinks to INPUT() scripts."""
    dst_dir.mkdir(parents=True, exist_ok=True)
    real_files = 0
    script_aliases = 0

    # Pass 1: copy all real kept files (resolving real ELF shared libraries)
    real_targets: dict[Path, str] = {}  # resolved src path -> placed filename in dst_dir
    entries = sorted(src_dir.iterdir(), key=lambda p: p.name)

    for entry in entries:
        if entry.is_dir() or entry.is_symlink():
            continue
        if not should_keep_lib(entry.name):
            continue
        # Special case: existing GNU ld script like usr/lib/libc.so or lib/libgcc_s.so
        data = entry.read_bytes()
        if b"GROUP" in data[:256] or b"INPUT" in data[:256] or b"OUTPUT_FORMAT" in data[:256]:
            (dst_dir / entry.name).write_bytes(data)
            script_aliases += 1
            continue

        soname = get_soname(entry) if ".so" in entry.name else None
        placed_name = soname if soname else entry.name
        dst_file = dst_dir / placed_name
        if not dst_file.exists():
            shutil.copy2(entry, dst_file)
            real_files += 1
        real_targets[entry.resolve()] = placed_name
        # If the real filename differs from SONAME (e.g. libSDL2-2.0.so.0.3000.11 vs libSDL2-2.0.so.0),
        # keep a 1-line script only if needed? No, SONAME is what DT_NEEDED uses, and symlinks point here.

    # Pass 2: convert symlinks into 1-line LLD INPUT() linker scripts (zero symlinks on Windows!)
    for entry in entries:
        if not entry.is_symlink():
            continue
        if not should_keep_lib(entry.name):
            continue
        target_resolved = entry.resolve()
        if target_resolved not in real_targets:
            continue
        placed_name = real_targets[target_resolved]
        dst_alias = dst_dir / entry.name
        if dst_alias.exists():
            continue  # Already placed as the real SONAME file!
        dst_alias.write_text(f"INPUT({placed_name})\n", encoding="utf-8")
        script_aliases += 1

    return real_files, script_aliases


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--sdk", type=Path, default=DEFAULT_SDK)
    ap.add_argument("--out-dir", type=Path, required=True)
    ap.add_argument("--tarball", type=Path, default=None)
    args = ap.parse_args()

    sysroot_src = args.sdk / "mipsel-RetroFW-linux-uclibc" / "sysroot"
    cxx_inc_src = args.sdk / "mipsel-RetroFW-linux-uclibc" / "include" / "c++" / "11.2.0"
    gcclib_src = args.sdk / "lib" / "gcc" / "mipsel-RetroFW-linux-uclibc" / "11.2.0"

    out = args.out_dir
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    skipped: list[str] = []
    hdr_c = copy_headers_case_safe(sysroot_src / "usr" / "include", out / "usr" / "include", skipped)
    hdr_cxx = copy_headers_case_safe(cxx_inc_src, out / "usr" / "include" / "c++" / "11.2.0", skipped)

    lib_r, lib_s = populate_lib_dir(sysroot_src / "lib", out / "lib")
    ulib_r, ulib_s = populate_lib_dir(sysroot_src / "usr" / "lib", out / "usr" / "lib")

    # Copy GCC runtime objects (crtbegin.o, crtend.o, libgcc.a)
    gcc_dst = out / "usr" / "lib" / "gcc"
    gcc_dst.mkdir(parents=True, exist_ok=True)
    for fname in ["crtbegin.o", "crtbeginS.o", "crtbeginT.o", "crtend.o", "crtendS.o", "libgcc.a", "libgcc_eh.a"]:
        src_f = gcclib_src / fname
        if src_f.is_file():
            shutil.copy2(src_f, gcc_dst / fname)

    # Fix lib/libgcc_s.so script if it points to a versioned name
    libgcc_s_script = out / "lib" / "libgcc_s.so"
    if libgcc_s_script.exists():
        libgcc_s_script.write_text("GROUP ( libgcc_s.so.1 libgcc.a )\n", encoding="utf-8")

    # Ensure build.zig.zon exists so Zig package manager can fetch this sysroot directly!
    (out / "build.zig.zon").write_text(
        '.{\n'
        '    .name = .retrofw_sysroot,\n'
        '    .version = "2.3.1",\n'
        '    .minimum_zig_version = "0.15.2",\n'
        '    .paths = .{ "lib", "usr", "README.txt" },\n'
        '}\n',
        encoding="utf-8",
    )
    (out / "README.txt").write_text(
        "RS-97 Plus / RetroFW 2.3+ Windows-Safe Sysroot for rs97-zig-sdk\n"
        "Target: mipsel MIPS32r1 O32 hard-float FP32 legacy-NaN uClibc-ng 1.0.39 + SDL2 2.30.11\n"
        "All POSIX symlinks replaced with LLD INPUT() scripts; NTFS case-collisions stripped.\n",
        encoding="utf-8",
    )

    # Verify zero symlinks and zero case collisions anywhere in output
    sym_count = 0
    for root, dirs, files in os.walk(out):
        seen = set()
        for name in dirs + files:
            p = Path(root) / name
            if p.is_symlink():
                sym_count += 1
            low = name.lower()
            if low in seen:
                raise RuntimeError(f"Case collision remaining in {root}: {name}")
            seen.add(low)

    print(f"Headers: {hdr_c} C/system + {hdr_cxx} C++ (skipped {len(skipped)} NTFS case-collisions)")
    print(f"/lib:     {lib_r} real + {lib_s} linker scripts")
    print(f"/usr/lib: {ulib_r} real + {ulib_s} linker scripts")
    print(f"Symlinks remaining: {sym_count}")
    if sym_count != 0:
        sys.exit(1)

    if args.tarball:
        args.tarball.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(args.tarball, "w:gz", compresslevel=9) as tf:
            for item in sorted(out.iterdir()):
                tf.add(item, arcname=item.name)
        sz = args.tarball.stat().st_size
        sha = hashlib.sha256(args.tarball.read_bytes()).hexdigest()
        print(f"Tarball: {args.tarball} ({sz / (1024*1024):.2f} MB), SHA256={sha}")


if __name__ == "__main__":
    main()
