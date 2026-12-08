//! RS-97 Plus system utilities: /proc/jz/backlight, /proc/jz/clock (read-only),
//! /proc/jz_aux_stat, /proc/gc200_stat, and battery telemetry.
//! Compiles cleanly on non-Linux hosts (Windows/macOS) with safe stub fallbacks.
const std = @import("std");
const builtin = @import("builtin");

pub const is_rs97_target = builtin.os.tag == .linux and builtin.cpu.arch == .mipsel;

/// Architecture-accurate Linux ioctl number encoder (MIPS32 vs x86/ARM).
/// CRITICAL: On MIPS Linux (asm/ioctl.h), DIRBITS=3, SIZEBITS=13,
/// _IOC_NONE=1 (0x20000000), _IOC_READ=2 (0x40000000), _IOC_WRITE=4 (0x80000000).
pub fn linuxIoc(dir: u32, magic: u8, nr: u8, size: u32) u32 {
    if (builtin.cpu.arch == .mipsel or builtin.cpu.arch == .mips) {
        return (dir << 29) | ((size & 0x1FFF) << 16) | (@as(u32, magic) << 8) | @as(u32, nr);
    } else {
        return (dir << 30) | ((size & 0x3FFF) << 16) | (@as(u32, magic) << 8) | @as(u32, nr);
    }
}

pub fn linuxIo(magic: u8, nr: u8) u32 {
    const none: u32 = if (builtin.cpu.arch == .mipsel or builtin.cpu.arch == .mips) 1 else 0;
    return linuxIoc(none, magic, nr, 0);
}

pub fn linuxIor(magic: u8, nr: u8, comptime T: type) u32 {
    return linuxIoc(2, magic, nr, @sizeOf(T));
}

pub fn linuxIow(magic: u8, nr: u8, comptime T: type) u32 {
    const wr: u32 = if (builtin.cpu.arch == .mipsel or builtin.cpu.arch == .mips) 4 else 1;
    return linuxIoc(wr, magic, nr, @sizeOf(T));
}

pub fn linuxIowr(magic: u8, nr: u8, comptime T: type) u32 {
    const rw: u32 = if (builtin.cpu.arch == .mipsel or builtin.cpu.arch == .mips) 6 else 3;
    return linuxIoc(rw, magic, nr, @sizeOf(T));
}

pub const ClockInfo = struct {
    cclk_mhz: u32 = 660,
    hclk_mhz: u32 = 330,
};

pub const BatteryInfo = struct {
    percent: u8 = 100,
    charging: bool = false,
};

/// Read a small procfs/sysfs file into `buf`. Returns null if unavailable (e.g. on desktop host).
pub fn readProcFile(path: []const u8, buf: []u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    const file = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer file.close();
    const n = file.readAll(buf) catch return null;
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

/// Read current LCD backlight percentage (0..100) from /proc/jz/backlight.
pub fn getBacklight() ?u8 {
    var buf: [32]u8 = undefined;
    const txt = readProcFile("/proc/jz/backlight", &buf) orelse return null;
    const val = std.fmt.parseInt(u32, txt, 10) catch return null;
    return @intCast(@min(val, 100));
}

/// Set LCD backlight percentage (0..100) via /proc/jz/backlight.
/// Note: RetroFW Kernel+ #12+ cleanly powers off PWM at 0 with a 2 ms wake kick.
pub fn setBacklight(percent: u8) !void {
    if (builtin.os.tag != .linux) return;
    const clamped = @min(percent, 100);
    const file = try std.fs.openFileAbsolute("/proc/jz/backlight", .{ .mode = .write_only });
    defer file.close();
    var buf: [16]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{d}\n", .{clamped});
    try file.writeAll(line);
}

/// Read current JZ4760B CPU/AHB clock info from /proc/jz/clock (strictly read-only).
pub fn readClockText(buf: []u8) ?[]const u8 {
    return readProcFile("/proc/jz/clock", buf);
}

/// Read live AUX core utilization telemetry from /proc/jz_aux_stat (jz_aux.ko v2).
pub fn readAuxStatText(buf: []u8) ?[]const u8 {
    return readProcFile("/proc/jz_aux_stat", buf);
}

/// Read live Vivante GC200 2D GPU utilization telemetry from /proc/gc200_stat.
pub fn readGc200StatText(buf: []u8) ?[]const u8 {
    return readProcFile("/proc/gc200_stat", buf);
}

/// Read RS-97 Plus battery percentage from sysfs or /proc/jz/battery.
pub fn readBattery() BatteryInfo {
    var buf: [64]u8 = undefined;
    var info: BatteryInfo = .{};
    if (readProcFile("/sys/class/power_supply/battery/capacity", &buf)) |txt| {
        if (std.fmt.parseInt(u32, txt, 10)) |v| {
            info.percent = @intCast(@min(v, 100));
        } else |_| {}
    } else if (readProcFile("/proc/jz/battery", &buf)) |txt| {
        // Rough mV fallback (3400 mV .. 4150 mV)
        if (std.fmt.parseInt(u32, txt, 10)) |mv| {
            if (mv <= 3400) {
                info.percent = 0;
            } else if (mv >= 4150) {
                info.percent = 100;
            } else {
                info.percent = @intCast(((mv - 3400) * 100) / 750);
            }
        } else |_| {}
    }
    if (readProcFile("/sys/class/power_supply/battery/status", &buf)) |st| {
        info.charging = std.mem.startsWith(u8, st, "Charging");
    }
    return info;
}
