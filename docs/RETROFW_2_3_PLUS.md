# RetroFW 2.3+ Platform Reference (RS-97 Plus)

## Target ABI & Dynamic Linker
| Property | Value |
|---|---|
| Architecture | `mipsel` (little-endian MIPS32r1, Ingenic XBurst1) |
| ABI | O32 (`-mabi=32`), Hard-Float FP32 (`-mfp32`), Legacy NaN (`-mnan=legacy`) |
| Forbidden ISA | MIPS32r2 (`ext`, `ins`, `seb`, `seh`, `rotr`, `wsbh`, `rdhwr`), MIPS16, MXU-enhance (`S32AND/OR/XOR`) |
| Kernel | Linux `2.6.31.3` (`HZ=250`, `PREEMPT_VOLUNTARY`, MXU saved in `thread_info`) |
| System C Library | `uClibc-ng 1.0.39` (`SONAME: libc.so.0`, interpreter `/lib/ld-uClibc.so.0`) |
| Hash Style | SysV (`--hash-style=sysv` required by `ld-uClibc`) |
| System SDL2 | `libSDL2-2.0.so.0` (`2.30.11`, custom `retrofw` video/IPU/GC200 driver) |
| Kernel Drivers | `jz_aux.ko` (`/dev/jz_aux`, `/proc/jz_aux_stat`), `gc200.ko` (`/dev/gc200`, `/proc/gc200_stat`) |

## RS-97 Plus Button Mappings
| Handheld Button | Linux Evdev (`/dev/input/event0`) | SDL2 `SDL_Keycode` |
|---|---|---|
| D-Pad Up / Down / Left / Right | `KEY_UP` (103) / `KEY_DOWN` (108) / `KEY_LEFT` (105) / `KEY_RIGHT` (106) | `SDLK_UP` / `DOWN` / `LEFT` / `RIGHT` |
| **A** | `KEY_LEFTCTRL` (29) | `SDLK_LCTRL` |
| **B** | `KEY_LEFTALT` (56) | `SDLK_LALT` |
| **X** | `KEY_SPACE` (57) | `SDLK_SPACE` |
| **Y** | `KEY_LEFTSHIFT` (42) | `SDLK_LSHIFT` |
| **L** | `KEY_TAB` (15) | `SDLK_TAB` |
| **R** | `KEY_BACKSPACE` (14) | `SDLK_BACKSPACE` |
| **START** | `KEY_ENTER` (28) | `SDLK_RETURN` |
| **SELECT** | `KEY_ESC` (1) | `SDLK_ESCAPE` |
| **POWER** | `KEY_POWER` (116) / `KEY_END` (107) | — |

## Device Paths & OPK Packaging
- **GMenuNX Home:** `/home/retrofw/apps/gmenu2x`
- **Install Folders:** `/media/RETROFW/apps/`, `/media/RETROFW/game/`, `/media/RETROFW/emu/`
- **External SD Saves:** `/media/RETROFW/.<appname>/` (FAT32 — avoid symlinks and colons in filenames)
- **OPK Format:** SquashFS v4.0 with **gzip/zlib** compression (`mkopk` in this repo handles this natively on Windows/Linux/macOS with zero external tools).
- **Desktop Entry (`default.retrofw.desktop`):**
  ```ini
  [Desktop Entry]
  Name=My RS97 App
  Comment=Built with rs97-zig-sdk
  Exec=myapp.dge
  Icon=icon
  Terminal=false
  Type=Application
  Categories=games;
  ```

## Safe Deployment over USB (`169.254.1.1`)
- USB Ethernet gadget provides `169.254.1.1` (Telnet port `23`, FTP port `21`, user `root`, empty password).
- **Never** overwrite an `.opk` while it is mounted on `/mnt` (`/dev/loop1`). Use `zig-out/bin/deploy`:
  ```bash
  # Inspect live device clocks, loaded drivers, loop mounts, AUX/GC200 stats:
  zig-out/bin/deploy stat

  # Run a standalone test binary in /tmp/ and verify RC=0:
  zig-out/bin/deploy run zig-out/rs97/01_hello_static

  # Safely deploy an .opk with losetup check + sync + MD5 verification:
  zig-out/bin/deploy opk zig-out/opk/gc200-demo.opk /media/RETROFW/apps
  ```
