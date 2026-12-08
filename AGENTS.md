# RS-97 Plus (`rs97-zig-sdk`) — Agent & Developer Rules

> **Purpose:** Portable ground-truth instructions for AI coding agents (Antigravity, etc.) and developers working on RS-97 Plus / RetroFW 2.3+ software from **Windows, Linux, or macOS** using `rs97-zig-sdk`.

## 1. Hardware Ground Truth (`RS-97 Plus`, Ingenic `JZ4760B`)
- Read `docs/JZ4760B_SILICON_MAP.md` for empirically silicon-verified registers, DMA descriptors, and benchmarks, and `docs/RETROFW_2_3_PLUS.md` for OS/ABI/packaging conventions.
- **CPU:** MIPS32r1 (`XBurst1`), O32 ABI, hard-float FP32 (`-mfp32`), legacy NaN (`-mnan=legacy`), NO MIPS16, **NO MIPS32r2** (`ext`/`ins`/`seb`/`seh`/`rotr`/`wsbh`/`rdhwr` will `SIGILL`!).
- **Main CPU (Core 0):** 660 MHz default (safe atomic scaling `240..816 MHz`), 16 KB L1 I$ + 16 KB L1 D$, **Base MXU 1.0 SIMD**.
- **AUX / VPU Core (Core 1):** 330 MHz second MIPS32r1 core (`HCLK = CCLK/2`), own Base MXU 1.0 SIMD, **60 KB zero-wait SRAM** (`32 KB TCSM1` @ `0xF4000000` [1-cycle; `0x8000` mirrors `0x0000`] + `16 KB TCSM0` @ `0x132B0000` + `12 KB SRAM` @ `0x132D0000`). Cannot directly load/store DDR2 — uses **`VPUTLB` (`0x13240000`) + `DMAGP1` (`0x13220000`)** for 258–369 MB/s bidirectional 2D `DDR2 <-> TCSM1` hardware DMA.
- **2D GPU:** 197 MHz **Vivante GC200** (`/dev/gc200`, PE 2.0, blits, alpha/add/mod blend, 9-tap hardware filter/blur/upscale, 4x4 Bayer dither, zero-copy `gc200_wrap_external`).
- **Display:** `320x480` native 1:1 IPS panel (`/dev/fb0` RGB565), JZ4760B IPU scaler, LCDC Dual-OSD.
- **OS:** RetroFW 2.3+ (`Linux 2.6.31.3`, `HZ=250`, `uClibc-ng 1.0.39`, `/lib/ld-uClibc.so.0`, `SDL2 2.30.11`).

## 2. Mandatory JZ4760B Silicon Guardrails
- **AUX `cpu_idle()` Erratum:** NEVER sleep (`usleep`/`nanosleep`/`std.Thread.sleep`/blocking I/O) on Core 0 while AUX is actively running **without** arming `rs97.aux.IdleGuard` (`SCHED_IDLE`, policy=5). Linux `cpu_idle()` MIPS `wait` corrupts a running AUX pipeline. Conversely, NEVER spin-wait inside a high-priority (`nice -20`) audio thread.
- **AUX `TCSM1` vs `TCSM0`:** Keep hot inner-loop data/code in 1-cycle `TCSM1` (`0xF4000000`, max 32 KB); `TCSM0` (`0x132B0000`) incurs AHB1 wait states. Always validate AUX firmware size with `elf2bin` (`<= 32768 B` including `.bss` + stack).
- **`DMAGP1` / `DMAGP0` Bus Safety:**
  - NEVER write `0x2` to `GP_DCS` (wedges AHB1 until reboot!).
  - ALWAYS poll `(GP_DCS & 0x4) != 0` (`ENDF`) before writing `GP_DHA` or launching.
  - ALWAYS perform one dummy read of `GP_DHA` after writing `GP_DCS = 1` before polling `ENDF`.
  - Use `rs97_aux_fw.DmaGp1` / `DmaGp0` which enforce all three rules automatically.
  - `DMAGP2` does NOT exist on JZ4760B. `DMAGP0` is `TCSM0 <-> TCSM1` only.
- **Linux 2.6 DMA Fragmentation & L1 Write-Back Sync:** Keep individual `jz_aux_dma_alloc` / `allocDma` buffers `<= 1 MB` (`order:8`, max 4 slots) instead of requesting a single 4 MB block. Before launching an AUX `DMAGP1` job on a **cached** DDR2 buffer whose destination Core 0 touched, call `syncDma(&dma, 0, 0, .both)` so dirty Core 0 L1 D-cache lines cannot overwrite `DMAGP1` output, then call `syncDma(..., .to_cpu)` after completion.
- **Dynamic uClibc Zig Optimization Mode:** Build Mode B (dynamic uClibc-ng + SDL2) Zig targets with `.ReleaseFast`/`.ReleaseSmall` (the default in `build.zig`); Zig `.Debug` emits a `PT_TLS` segment that crashes RetroFW's `ld-uClibc.so.0`.
- **Zig `@min` Integer Narrowing Gotcha:** `@min(u32_val, 512)` narrows to `u10` (`0..1023`), which wraps if multiplied by 4! Always annotate explicit `: u32` on bounds/byte counts in AUX firmware (`const count: u32 = @min(val, @as(u32, buf.len));`).
- **Base MXU 1.0 Constraints:** Do NOT emit MXU-enhance ops (`S32AND`, `S32OR`, `S32XOR`). Always call `rs97.mxu.enable()` / `rs97_mxu_enable()` once per thread before executing MXU instructions. Keep active tiled working sets `<= 12 KB` for the 16 KB 4-way L1 D-cache.
- **GC200 9-Tap Filter Pass:** On GC200 rev `0x4510`, `HOR_FILTER_BLT` / `VER_FILTER_BLT` always writes opaquely. Run 2-pass H+V into a scratch surface (with `gc200.barrier()` between passes), then composite with `BLEND_MOD` / `BLEND_ADD` / `BLEND_ALPHA`.

## 3. Toolchain & Build Rules (Windows / Linux / macOS)
- **Pinned Zig Version:** `0.15.2` (works identically on Windows, Linux, and macOS).
- **Mode A (Static Zero-Sysroot):** `-target mipsel-linux-musleabihf -mcpu=mips32`. Ideal for native Zig/C apps talking directly to `/dev/fb0`, `/dev/gc200`, `/dev/jz_aux`, `/dev/dsp`, `/dev/input/event0`.
- **Mode B (Dynamic RetroFW 2.3+ SDL2 / uClibc-ng):** Uses the symlink-free, NTFS-case-safe `.sysroot-retrofw-2.3` + `zig ld.lld --hash-style=sysv --image-base=0x00400000 -dynamic-linker /lib/ld-uClibc.so.0`. Use `build.zig`'s `addDynamicUclibcExecutable` or the `zig-out/bin/rs97-cc` wrapper (`RS97_CXX=1` for C++17/20).
- **Mode C (Bare-Metal AUX Firmware):** `-target mipsel-freestanding-eabi -mcpu=mips32+noabicalls -fno-PIC` + `sdk/ld/aux_tcsm1.ld` + `elf2bin` -> `@embedFile("aux_fw.bin")`.
- **Host Testing First:** Run `zig build test` natively on your dev machine before deploying to the handheld.

## 4. Device Access, Packaging & Safety Rules (STRICT)
- **USB Device IP:** `169.254.1.1` (Telnet port `23`, FTP port `21`, user `root`, empty password).
- **OPK Packaging:** ALWAYS use gzip/zlib SquashFS v4.0 (`zig-out/bin/mkopk` or `mksquashfs ... -comp gzip`). RetroFW's kernel does NOT support xz or zstd.
- **Loop-Mount Safety:** NEVER overwrite an `.opk` while it is loop-mounted on `/mnt` (`/dev/loop1`). Always use `zig-out/bin/deploy opk ...` (which runs `losetup -a` pre-flight checks and verifies MD5 after `sync`).
- **Clock Safety:** NEVER modify `/proc/jz/clock` while a user is actively playing on the handheld.
- **Save Data Paths:** Store persistent app/game saves on external SD under `/media/RETROFW/.<appname>` (FAT32-safe, no symlinks).
