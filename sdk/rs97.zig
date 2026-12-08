//! RS-97 Plus (Ingenic JZ4760B / RetroFW 2.3+) Zig Hardware SDK
//!
//! Root module re-exporting all silicon-verified hardware interfaces:
//!   - `sys`:     /proc/jz/* telemetry, backlight, battery, MIPS32 ioctl helpers
//!   - `input`:   RS-97 Plus evdev (/dev/input/event0) & SDL2 button constants
//!   - `display`: Direct 320x480 native RGB565 /dev/fb0 double-buffered driver
//!   - `audio`:   Direct OSS /dev/dsp 16-bit stereo audio
//!   - `mxu`:     Silicon-verified Base MXU 1.0 SIMD intrinsics (with host fallback)
//!   - `aux`:     /dev/jz_aux v2 driver (DMAGP1/VPUTLB DMA + SCHED_IDLE anti-idle guard)
//!   - `gc200`:   197 MHz Vivante GC200 2D GPU (blits, 9-tap filter, Bayer dither, zero-copy wrap)
pub const sys = @import("sys.zig");
pub const input = @import("input.zig");
pub const display = @import("display.zig");
pub const audio = @import("audio.zig");
pub const mxu = @import("mxu.zig");
pub const aux = @import("aux.zig");
pub const gc200 = @import("gc200.zig");

pub const SCREEN_WIDTH: u32 = display.NATIVE_WIDTH;
pub const SCREEN_HEIGHT: u32 = display.NATIVE_HEIGHT;
pub const SOC_NAME = "JZ4760B";
pub const DEVICE_NAME = "RS-97 Plus";

test {
    _ = input;
    _ = display;
    _ = mxu;
}
