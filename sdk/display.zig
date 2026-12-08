//! Direct Linux framebuffer (/dev/fb0) driver for RS-97 Plus (320x480 native 1:1 IPS, RGB565).
//!
//! Exposes the physical DMA address of the active back buffer (`backBufferPhys()`)
//! so Vivante GC200 can render directly into `/dev/fb0` via `gc200.wrapExternal()`
//! with zero extra CPU copies.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

pub const NATIVE_WIDTH: u32 = 320;
pub const NATIVE_HEIGHT: u32 = 480;

pub inline fn rgb565(r: u8, g: u8, b: u8) u16 {
    return (@as(u16, r & 0xF8) << 8) | (@as(u16, g & 0xFC) << 3) | (@as(u16, b) >> 3);
}

// Linux fbdev ioctl numbers (MIPS32-safe via sys.linuxIow)
const FBIOGET_VSCREENINFO: u32 = 0x4600;
const FBIOPUT_VSCREENINFO: u32 = 0x4601;
const FBIOGET_FSCREENINFO: u32 = 0x4602;
const FBIOPAN_DISPLAY: u32 = 0x4606;
const FBIO_WAITFORVSYNC: u32 = sys.linuxIow('F', 0x20, u32);

const FbBitfield = extern struct {
    offset: u32,
    length: u32,
    msb_right: u32,
};

const FbFixScreeninfo = extern struct {
    id: [16]u8,
    smem_start: usize,
    smem_len: u32,
    type: u32,
    type_aux: u32,
    visual: u32,
    xpanstep: u16,
    ypanstep: u16,
    ywrapstep: u16,
    _pad0: u16,
    line_length: u32,
    mmio_start: usize,
    mmio_len: u32,
    accel: u32,
    reserved: [3]u16,
};

const FbVarScreeninfo = extern struct {
    xres: u32,
    yres: u32,
    xres_virtual: u32,
    yres_virtual: u32,
    xoffset: u32,
    yoffset: u32,
    bits_per_pixel: u32,
    grayscale: u32,
    red: FbBitfield,
    green: FbBitfield,
    blue: FbBitfield,
    transp: FbBitfield,
    nonstd: u32,
    activate: u32,
    height: u32,
    width: u32,
    accel_flags: u32,
    pixclock: u32,
    left_margin: u32,
    right_margin: u32,
    upper_margin: u32,
    lower_margin: u32,
    hsync_len: u32,
    vsync_len: u32,
    sync: u32,
    vmode: u32,
    rotate: u32,
    reserved: [5]u32,
};

pub const Framebuffer = struct {
    fd: if (builtin.os.tag == .linux) std.posix.fd_t else void,
    mem: []align(std.heap.page_size_min) u8,
    phys_base: u32,
    width: u32,
    height: u32,
    stride_bytes: u32,
    bpp: u32,
    double_buffered: bool,
    back_page: u32 = 0,
    vinfo: FbVarScreeninfo,

    pub fn open() !Framebuffer {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;

        const fd = try std.posix.open("/dev/fb0", .{ .ACCMODE = .RDWR }, 0);
        errdefer std.posix.close(fd);

        var finfo: FbFixScreeninfo = std.mem.zeroes(FbFixScreeninfo);
        var vinfo: FbVarScreeninfo = std.mem.zeroes(FbVarScreeninfo);
        if (std.os.linux.ioctl(fd, FBIOGET_FSCREENINFO, @intFromPtr(&finfo)) != 0)
            return error.IoctlFailed;
        if (std.os.linux.ioctl(fd, FBIOGET_VSCREENINFO, @intFromPtr(&vinfo)) != 0)
            return error.IoctlFailed;

        const double_buf = vinfo.yres_virtual >= vinfo.yres * 2 and
            finfo.smem_len >= finfo.line_length * vinfo.yres * 2;

        const map_len = finfo.smem_len;
        const mem = try std.posix.mmap(
            null,
            map_len,
            std.posix.PROT.READ | std.posix.PROT.WRITE,
            .{ .TYPE = .SHARED },
            fd,
            0,
        );

        return .{
            .fd = fd,
            .mem = mem,
            .phys_base = @truncate(finfo.smem_start),
            .width = vinfo.xres,
            .height = vinfo.yres,
            .stride_bytes = finfo.line_length,
            .bpp = vinfo.bits_per_pixel,
            .double_buffered = double_buf,
            .back_page = if (double_buf) 1 else 0,
            .vinfo = vinfo,
        };
    }

    pub fn close(self: *Framebuffer) void {
        if (builtin.os.tag == .linux) {
            // Reset pan to page 0 before exiting back to GMenuNX
            self.vinfo.yoffset = 0;
            _ = std.os.linux.ioctl(self.fd, FBIOPAN_DISPLAY, @intFromPtr(&self.vinfo));
            std.posix.munmap(self.mem);
            std.posix.close(self.fd);
        }
    }

    pub inline fn pageByteOffset(self: *const Framebuffer) usize {
        return @as(usize, self.back_page) * @as(usize, self.height) * @as(usize, self.stride_bytes);
    }

    /// Physical DDR2 address of the current back buffer (for `gc200.wrapExternal`).
    pub inline fn backBufferPhys(self: *const Framebuffer) u32 {
        return self.phys_base + @as(u32, @intCast(self.pageByteOffset()));
    }

    /// Raw byte slice of the current back buffer.
    pub inline fn backBufferBytes(self: *Framebuffer) []u8 {
        const off = self.pageByteOffset();
        const len = @as(usize, self.height) * @as(usize, self.stride_bytes);
        return self.mem[off .. off + len];
    }

    /// RGB565 pixel slice of the current back buffer (when bpp == 16).
    pub inline fn backBufferRgb565(self: *Framebuffer) []u16 {
        const bytes = self.backBufferBytes();
        return std.mem.bytesAsSlice(u16, @as([]align(2) u8, @alignCast(bytes)));
    }

    /// Flip the back buffer onto the display (and optionally wait for VBlank).
    pub fn flip(self: *Framebuffer, wait_vsync: bool) void {
        if (builtin.os.tag != .linux) return;
        if (self.double_buffered) {
            self.vinfo.xoffset = 0;
            self.vinfo.yoffset = self.back_page * self.height;
            _ = std.os.linux.ioctl(self.fd, FBIOPAN_DISPLAY, @intFromPtr(&self.vinfo));
            if (wait_vsync) {
                var zero: u32 = 0;
                _ = std.os.linux.ioctl(self.fd, FBIO_WAITFORVSYNC, @intFromPtr(&zero));
            }
            self.back_page ^= 1;
        } else if (wait_vsync) {
            var zero: u32 = 0;
            _ = std.os.linux.ioctl(self.fd, FBIO_WAITFORVSYNC, @intFromPtr(&zero));
        }
    }
};

test "rgb565 packing" {
    try std.testing.expectEqual(@as(u16, 0xF800), rgb565(255, 0, 0));
    try std.testing.expectEqual(@as(u16, 0x07E0), rgb565(0, 255, 0));
    try std.testing.expectEqual(@as(u16, 0x001F), rgb565(0, 0, 255));
    try std.testing.expectEqual(@as(u16, 0xFFFF), rgb565(255, 255, 255));
}
