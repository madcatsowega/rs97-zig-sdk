//! Idiomatic Zig bindings for the RS-97 Plus 197 MHz Vivante GC200 2D GPU (/dev/gc200).
//!
//! Backed by silicon-verified `sdk/c/libgc200.c` (blits, stretch blits, alpha/add/mod
//! blending, 9-tap hardware filter/blur/upscale, 4x4 Bayer dither, PE2D barriers,
//! and zero-copy `wrapExternal` for `/dev/fb0` and `DMAGP1` buffers).
const std = @import("std");

pub const Format = enum(c_int) {
    rgb565 = 0,
    argb8888 = 1,
    xrgb8888 = 2,
    abgr8888 = 3,
    xbgr8888 = 4,
};

pub const Blend = enum(c_int) {
    none = 0,
    alpha = 1,
    add = 2,
    mod = 3,
};

pub const Kernel = enum(c_int) {
    gaussian_soft = 0,
    gaussian_wide = 1,
    lanczos3 = 2,
    streak_h = 3,
};

pub const SyncDir = enum(u32) {
    to_device = 1,
    from_device = 2,
    both = 3,
};

pub const ALLOC_CACHED: u32 = 0;
pub const ALLOC_UNCACHED: u32 = 1;

pub const Info = extern struct {
    model: u32 = 0,
    revision: u32 = 0,
    features: u32 = 0,
    minor_features0: u32 = 0,
    clock_mhz: u32 = 0,
    reserved: u32 = 0,
};

pub const Surface = extern struct {
    handle: u32 = 0,
    phys_addr: u32 = 0,
    alloc_size: u32 = 0,
    flags: u32 = 0,
    virt: ?*anyopaque = null,
    width: c_int = 0,
    height: c_int = 0,
    stride: c_int = 0,
    format: Format = .rgb565,

    pub fn bytes(self: *const Surface) []u8 {
        const ptr: [*]u8 = @ptrCast(self.virt.?);
        return ptr[0..@intCast(@as(usize, @intCast(self.height)) * @as(usize, @intCast(self.stride)))];
    }

    pub fn pixelsRgb565(self: *const Surface) []u16 {
        const b = self.bytes();
        return std.mem.bytesAsSlice(u16, @as([]align(2) u8, @alignCast(b)));
    }

    pub fn pixelsArgb32(self: *const Surface) []u32 {
        const b = self.bytes();
        return std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(b)));
    }
};

const OpaqueCtx = opaque {};

extern fn gc200_open() ?*OpaqueCtx;
extern fn gc200_close(ctx: *OpaqueCtx) void;
extern fn gc200_get_info(ctx: *OpaqueCtx, info: *Info) c_int;
extern fn gc200_alloc_surface(ctx: *OpaqueCtx, w: c_int, h: c_int, fmt: Format, flags: u32, out: *Surface) c_int;
extern fn gc200_free_surface(ctx: *OpaqueCtx, surf: *Surface) void;
extern fn gc200_sync_surface(ctx: *OpaqueCtx, surf: *const Surface, dir: u32) c_int;
extern fn gc200_wrap_external(phys: u32, virt: ?*anyopaque, w: c_int, h: c_int, stride: c_int, fmt: Format, out: *Surface) void;
extern fn gc200_begin(ctx: *OpaqueCtx) void;
extern fn gc200_flush(ctx: *OpaqueCtx) c_int;
extern fn gc200_set_dest(ctx: *OpaqueCtx, dst: *const Surface) void;
extern fn gc200_set_clip(ctx: *OpaqueCtx, x: c_int, y: c_int, w: c_int, h: c_int) void;
extern fn gc200_fill_rect(ctx: *OpaqueCtx, x: c_int, y: c_int, w: c_int, h: c_int, argb32: u32, blend: Blend) void;
extern fn gc200_blit(ctx: *OpaqueCtx, src: *const Surface, sx: c_int, sy: c_int, dx: c_int, dy: c_int, w: c_int, h: c_int, blend: Blend, opacity: u8, rgb_mod: u32) void;
extern fn gc200_stretch_blit(ctx: *OpaqueCtx, src: *const Surface, sx: c_int, sy: c_int, sw: c_int, sh: c_int, dx: c_int, dy: c_int, dw: c_int, dh: c_int, blend: Blend, opacity: u8, rgb_mod: u32) void;
extern fn gc200_barrier(ctx: *OpaqueCtx) void;
extern fn gc200_set_dither(ctx: *OpaqueCtx, enabled: c_int) void;
extern fn gc200_load_filter_kernel(ctx: *OpaqueCtx, kernel: Kernel, is_vert: c_int) void;
extern fn gc200_filter_blit(ctx: *OpaqueCtx, src: *const Surface, sx: c_int, sy: c_int, sw: c_int, sh: c_int, dx: c_int, dy: c_int, dw: c_int, dh: c_int, is_vert: c_int, blend: Blend, opacity: u8) void;
extern fn gc200_blur_upscale(ctx: *OpaqueCtx, src: *const Surface, tmp_h: *const Surface, dst: *const Surface, sx: c_int, sy: c_int, sw: c_int, sh: c_int, dx: c_int, dy: c_int, dw: c_int, dh: c_int, kernel: Kernel, final_blend: Blend, opacity: u8) void;

pub const Gc200 = struct {
    raw: *OpaqueCtx,

    pub fn open() !Gc200 {
        const ptr = gc200_open() orelse return error.Gc200OpenFailed;
        return .{ .raw = ptr };
    }

    pub fn close(self: *Gc200) void {
        gc200_close(self.raw);
    }

    pub fn getInfo(self: *Gc200) !Info {
        var info: Info = .{};
        if (gc200_get_info(self.raw, &info) < 0) return error.IoctlFailed;
        return info;
    }

    pub fn allocSurface(self: *Gc200, width: i32, height: i32, fmt: Format, flags: u32) !Surface {
        var surf: Surface = .{};
        if (gc200_alloc_surface(self.raw, width, height, fmt, flags, &surf) < 0)
            return error.Gc200AllocFailed;
        return surf;
    }

    pub fn freeSurface(self: *Gc200, surf: *Surface) void {
        gc200_free_surface(self.raw, surf);
    }

    pub fn syncSurface(self: *Gc200, surf: *const Surface, dir: SyncDir) !void {
        if (gc200_sync_surface(self.raw, surf, @intFromEnum(dir)) < 0)
            return error.Gc200SyncFailed;
    }

    /// Wrap an external contiguous physical buffer (e.g. /dev/fb0 back-buffer or
    /// uncached AUX DMAGP1 buffer) for zero-copy GC200 rendering.
    pub fn wrapExternal(phys_addr: u32, virt: ?*anyopaque, width: i32, height: i32, stride: i32, fmt: Format) Surface {
        var surf: Surface = .{};
        gc200_wrap_external(phys_addr, virt, width, height, stride, fmt, &surf);
        return surf;
    }

    pub fn begin(self: *Gc200) void {
        gc200_begin(self.raw);
    }

    pub fn flush(self: *Gc200) !void {
        if (gc200_flush(self.raw) < 0) return error.Gc200FlushFailed;
    }

    pub fn setDest(self: *Gc200, dst: *const Surface) void {
        gc200_set_dest(self.raw, dst);
    }

    pub fn setClip(self: *Gc200, x: i32, y: i32, w: i32, h: i32) void {
        gc200_set_clip(self.raw, x, y, w, h);
    }

    pub fn fillRect(self: *Gc200, x: i32, y: i32, w: i32, h: i32, argb32: u32, blend: Blend) void {
        gc200_fill_rect(self.raw, x, y, w, h, argb32, blend);
    }

    pub fn blit(self: *Gc200, src: *const Surface, sx: i32, sy: i32, dx: i32, dy: i32, w: i32, h: i32, blend: Blend, opacity: u8, rgb_mod: u32) void {
        gc200_blit(self.raw, src, sx, sy, dx, dy, w, h, blend, opacity, rgb_mod);
    }

    pub fn stretchBlit(self: *Gc200, src: *const Surface, sx: i32, sy: i32, sw: i32, sh: i32, dx: i32, dy: i32, dw: i32, dh: i32, blend: Blend, opacity: u8, rgb_mod: u32) void {
        gc200_stretch_blit(self.raw, src, sx, sy, sw, sh, dx, dy, dw, dh, blend, opacity, rgb_mod);
    }

    pub fn barrier(self: *Gc200) void {
        gc200_barrier(self.raw);
    }

    pub fn setDither(self: *Gc200, enabled: bool) void {
        gc200_set_dither(self.raw, if (enabled) 1 else 0);
    }

    pub fn loadFilterKernel(self: *Gc200, kernel: Kernel, is_vert: bool) void {
        gc200_load_filter_kernel(self.raw, kernel, if (is_vert) 1 else 0);
    }

    pub fn filterBlit(self: *Gc200, src: *const Surface, sx: i32, sy: i32, sw: i32, sh: i32, dx: i32, dy: i32, dw: i32, dh: i32, is_vert: bool, blend: Blend, opacity: u8) void {
        gc200_filter_blit(self.raw, src, sx, sy, sw, sh, dx, dy, dw, dh, if (is_vert) 1 else 0, blend, opacity);
    }

    /// 2-pass separable H -> V 9-tap hardware blur & upscale (uses tmp_h scratch).
    pub fn blurUpscale(self: *Gc200, src: *const Surface, tmp_h: *const Surface, dst: *const Surface, sx: i32, sy: i32, sw: i32, sh: i32, dx: i32, dy: i32, dw: i32, dh: i32, kernel: Kernel, final_blend: Blend, opacity: u8) void {
        gc200_blur_upscale(self.raw, src, tmp_h, dst, sx, sy, sw, sh, dx, dy, dw, dh, kernel, final_blend, opacity);
    }
};
