# rs97-zig-sdk

Native **Windows / Linux / macOS** cross-compilation SDK and hardware framework for the **RS-97 Plus** handheld (**Ingenic JZ4760B** MIPS32r1 SoC, **RetroFW 2.3+**), powered by **Zig 0.15.2**.

No WSL, no MSYS2, no Docker, no Buildroot required. Clone on Windows, run `zig build`, and go straight from Zig / C / C++17 source to hardware-accelerated **Base MXU 1.0**, **330 MHz AUX Core**, **197 MHz Vivante GC200**, **SDL2 2.30.11**, and **gzip SquashFS `.opk`** packages.

---

## Features

- **3 Silicon-Verified Target Modes:**
  1. **Static Zero-Sysroot (`mipsel-linux-musleabihf`)** — Pure Zig & C binaries talking straight to `/dev/fb0`, `/dev/gc200`, `/dev/jz_aux`, `/dev/dsp`, `/dev/input/event0`. Zero external libraries needed.
  2. **Dynamic RetroFW 2.3+ (`uClibc-ng 1.0.39` + `SDL2 2.30.11` + `libstdc++`)** — Cross-compile Zig, C, and C++17 apps linked against RetroFW's system SDL2 stack using our **symlink-free, NTFS-case-safe Windows sysroot** (~12 MB).
  3. **Bare-Metal 330 MHz AUX Core Firmware (`mipsel-freestanding-eabi`)** — Write 330 MHz AUX firmware in pure Zig at `0xF4000000` (`TCSM1`), bounds-checked against the 32 KB hardware mirror limit by `elf2bin`, and `@embedFile`d directly into your main binary in one `zig build`.
- **Safe JZ4760B Hardware Modules (`sdk/`):**
  - `rs97.mxu` & `sdk/c/rs97_mxu.h`: Silicon-verified Base MXU 1.0 `.word` intrinsics (`Q8MUL`, `D16MAC`, etc.) — impossible to accidentally emit illegal MXU-enhance ops; includes scalar host fallback for native Windows unit tests.
  - `rs97.aux`: `/dev/jz_aux` v2 wrapper (`VPUTLB` + `DMAGP1` contiguous DMA + `DMA_SYNC`) with our silicon-proven **`SCHED_IDLE` `IdleGuard`** baked in to prevent the JZ4760B `cpu_idle()` `wait` erratum.
  - `rs97_aux_fw`: Freestanding AUX runtime with bus-safe `DmaGp1`/`DmaGp0` wrappers (never writes `0x2` to `GP_DCS`, enforces `ENDF` polling + `DHA` read barrier).
  - `rs97.gc200` & `sdk/c/libgc200.{h,c}`: Vivante GC200 2D GPU blits, alpha/add/mod blend, 9-tap hardware filter/blur/upscale, 4×4 Bayer dither, and zero-copy `wrapExternal` for `/dev/fb0` and `DMAGP1`.
  - `rs97.display`, `rs97.input`, `rs97.audio`, `rs97.sys`: Direct 320×480 native RGB565 framebuffer, evdev + SDL2 button maps, OSS `/dev/dsp`, battery/backlight/proc telemetry.
- **Pure-Zig Cross-Platform Host Tools (`tools/`):**
  - `mkopk`: Pure-Zig SquashFS v4.0 (`-comp gzip` / RFC 1950 zlib) `.opk` packager (no `mksquashfs` needed on Windows).
  - `deploy`: Pure-Zig FTP + Telnet deployer to `169.254.1.1` with `losetup -a` safety checks, MD5 verification, and `--run` silicon self-testing.
  - `elf2bin`: Bare-metal AUX ELF-to-binary extractor enforcing the 32 KB `TCSM1` budget.
  - `rs97-cc`: Drop-in Windows/Linux/macOS C & C++17 cross-compiler wrapper (`CC=rs97-cc` / `RS97_CXX=1`) for porting Makefile/CMake projects.
- **Portable AI / Antigravity Knowledge Pack:** Includes `AGENTS.md`, `docs/JZ4760B_SILICON_MAP.md`, and `docs/RETROFW_2_3_PLUS.md`.

---

## Quick Start (Windows, Linux, macOS)

### 1. Install Zig `0.15.2`
- **Windows:** Download `zig-x86_64-windows-0.15.2.zip` from [ziglang.org/download/](https://ziglang.org/download/) and add it to your `PATH` (or `scoop install zig@0.15.2`).
- **Linux/macOS:** Install Zig `0.15.2` and add `zig` to `PATH`.

### 2. Clone & (Optional) Download the Windows-Safe RetroFW 2.3+ Sysroot
For **pure static Zig/C + AUX + GC200** apps, no sysroot is needed — just run `zig build`!

To also build **SDL2 / C++17 dynamic uClibc** apps (Examples 04 & 05, plus `rs97-cc`):
1. Download `retrofw-2.3-sysroot.tar.gz` (~11.9 MB, zero symlinks, NTFS-safe) from [`v0.1.0` GitHub Releases](https://github.com/madcatsowega/rs97-zig-sdk/releases/tag/v0.1.0):
   ```powershell
   # Windows PowerShell (uses built-in curl.exe and tar.exe):
   curl.exe -L -o retrofw-2.3-sysroot.tar.gz https://github.com/madcatsowega/rs97-zig-sdk/releases/download/v0.1.0/retrofw-2.3-sysroot.tar.gz
   mkdir .sysroot-retrofw-2.3
   tar -xzf retrofw-2.3-sysroot.tar.gz -C .sysroot-retrofw-2.3
   ```

### 3. Run Host Tests & Build Everything
```bash
# Run native unit tests (MXU scalar parity, RGB565, button maps) on your PC:
zig build test

# Build host tools + all RS-97 Plus examples + gzip .opk packages:
zig build
```

Outputs land in:
- `zig-out/bin/` — Host tools (`mkopk`, `deploy`, `elf2bin`, `rs97-cc`)
- `zig-out/rs97/` — RS-97 Plus MIPS32r1 executables (`01_hello_static` .. `05_sdl2_cpp`)
- `zig-out/opk/` — Device-ready gzip `.opk` packages (`gc200-demo.opk`, `sdl2-zig-demo.opk`, `sdl2-cpp-demo.opk`)

### 4. Test & Deploy to Your RS-97 Plus (`169.254.1.1`)
```bash
# Check live device status (clock, lsmod, losetup, AUX/GC200):
zig-out/bin/deploy stat

# Run silicon self-tests directly in /tmp/:
zig-out/bin/deploy run zig-out/rs97/01_hello_static
zig-out/bin/deploy run zig-out/rs97/02_aux_dualcore
zig-out/bin/deploy run zig-out/rs97/03_gc200_demo --args="--smoke"
zig-out/bin/deploy run zig-out/rs97/04_sdl2_zig --args="--smoke"
zig-out/bin/deploy run zig-out/rs97/05_sdl2_cpp --args="--smoke"

# Safely deploy an .opk to external SD (verifies losetup + sync + MD5):
zig-out/bin/deploy opk zig-out/opk/gc200-demo.opk /media/RETROFW/apps
```

### 5. Cross-Compiling Existing C / C++ Projects on Windows (`rs97-cc`)
```powershell
# PowerShell example: compile a C++17 + SDL2 app directly to RS-97 Plus:
$env:RS97_SYSROOT = "$PWD\.sysroot-retrofw-2.3"
$env:RS97_SDK_C   = "$PWD\sdk\c"
$env:RS97_CXX     = "1"
.\zig-out\bin\rs97-cc.exe -O2 -std=c++17 myapp.cpp -lSDL2 -o myapp.dge
.\zig-out\bin\mkopk.exe .\staging myapp.opk
```

---

## Repository Layout
```text
rs97-zig-sdk/
├── AGENTS.md                   # Portable AI agent rules for Windows/Linux/macOS
├── build.zig / build.zig.zon   # Reusable Zig SDK build helpers & examples
├── docs/
│   ├── JZ4760B_SILICON_MAP.md  # Empirically verified JZ4760B silicon map
│   └── RETROFW_2_3_PLUS.md     # RetroFW 2.3+ ABI, buttons, OPK & safety guide
├── sdk/                        # Zig hardware modules + C/C++ headers/sources
│   ├── rs97.zig, mxu.zig, aux.zig, aux_fw.zig, gc200.zig, display.zig, input.zig, audio.zig, sys.zig
│   ├── c/                      # libjzaux, libgc200, rs97_mxu.h
│   └── ld/aux_tcsm1.ld         # 32 KB TCSM1 bare-metal AUX linker script
├── tools/                      # Pure-Zig cross-platform host tools
│   ├── elf2bin.zig             # AUX ELF -> flat bin + 32 KB TCSM1 guard
│   ├── mkopk.zig               # Pure-Zig SquashFS v4.0 (-comp gzip) OPK packager
│   ├── deploy.zig              # Pure-Zig FTP + Telnet safe deployer & test runner
│   ├── rs97-cc.zig             # Drop-in C/C++ cross-compiler wrapper
│   └── build_sysroot.py        # Reproducible Windows-safe sysroot builder
└── examples/
    ├── 01_hello_static/        # Pure static Zig + MXU + threads
    ├── 02_aux_dualcore/        # Main CPU + Zig 330 MHz AUX firmware (DMAGP1 + MXU + IdleGuard)
    ├── 03_gc200_demo/          # Direct /dev/fb0 + Vivante GC200 9-tap blur (.opk)
    ├── 04_sdl2_zig/            # Zig + RetroFW 2.3+ dynamic SDL2 + uClibc (.opk)
    └── 05_sdl2_cpp/            # C++17 + STL + SDL2 + GC200 + MXU (.opk)
```

## License
SDK code, tools, examples, and documentation are licensed under the **MIT License** (`LICENSE`). The optional pre-built RetroFW 2.3+ sysroot release bundle contains headers and link stubs from upstream open-source components (uClibc-ng LGPL, SDL2 zlib, GCC libstdc++ GPL-with-runtime-exception, FreeType, libpng, zlib) under their respective licenses.

---

## About This Project

This is a personal hobby project built for my own RS-97 Plus using AI-assisted workflows, with all features and builds tested on real hardware. I'm sharing it as-is in case others find it useful, but I'm not accepting pull requests or providing ongoing support / issue triage. Feel free to fork the repository and adapt it however you like!
