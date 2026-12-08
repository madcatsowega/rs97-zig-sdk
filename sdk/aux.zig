//! Ingenic JZ4760B 330 MHz AUX Core host driver (/dev/jz_aux v2) + mandatory
//! SCHED_IDLE anti-idle guard (prevents Linux cpu_idle() MIPS `wait` AUX corruption).
//!
//! Pure Zig — zero C dependencies, works identically in static musl and dynamic uClibc builds!
//! Matches /home/sean/retrofw-aux/include/jz_aux_uapi.h bit-for-bit.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

pub const DEV_PATH = "/dev/jz_aux";

pub const TCSM0_SIZE: usize = 0x4000; // 16 KB
pub const TCSM1_SIZE: usize = 0x8000; // 32 KB (JZ4760B physical; 0x8000 mirrors 0x0000)

pub const MMAP_TCSM0: i64 = 0x00000;
pub const MMAP_TCSM1: i64 = 0x10000;
pub const MMAP_SRAM: i64 = 0x20000;
pub const MMAP_CTRL: i64 = 0x30000;

pub const DMA_CACHED: u32 = 0;
pub const DMA_UNCACHED: u32 = 1 << 0;

pub const SyncDir = enum(u32) {
    to_dev = 1, // Main CPU -> DDR2 (writeback dirty L1 lines for DMAGP1 read)
    to_cpu = 2, // DDR2 -> Main CPU (invalidate stale L1 lines after DMAGP1 write)
    both = 3,   // Writeback + invalidate
};

pub const AuxInfo = extern struct {
    hclk_mhz: u32 = 0,
    cclk_mhz: u32 = 0,
    tcsm0_size: u32 = 0,
    tcsm1_size: u32 = 0,
    sram_size: u32 = 0,
    sram_bitmap: u32 = 0,
};

pub const AuxLoadReq = extern struct {
    fw_ptr: u32,
    fw_size: u32,
    clear_tcsm0: u32,
    auto_start: u32,
};

pub const AuxStatus = extern struct {
    ctrl: u32 = 0,
    aux_msg: u32 = 0,
    core_msg: u32 = 0,
};

const AuxDmaAllocReq = extern struct {
    size: u32,
    flags: u32,
    slot: u32 = 0,
    phys_addr: u32 = 0,
    alloc_size: u32 = 0,
    mmap_offset: u32 = 0,
};

const AuxDmaSyncReq = extern struct {
    slot: u32,
    offset: u32,
    size: u32,
    dir: u32,
};

const IOC_MAGIC: u8 = 'A';
const IOC_INFO = sys.linuxIor(IOC_MAGIC, 0x01, AuxInfo);
const IOC_LOAD = sys.linuxIow(IOC_MAGIC, 0x02, AuxLoadReq);
const IOC_START = sys.linuxIo(IOC_MAGIC, 0x03);
const IOC_STOP = sys.linuxIo(IOC_MAGIC, 0x04);
const IOC_STATUS = sys.linuxIor(IOC_MAGIC, 0x05, AuxStatus);
const IOC_DMA_ALLOC = sys.linuxIowr(IOC_MAGIC, 0x06, AuxDmaAllocReq);
const IOC_DMA_FREE = sys.linuxIow(IOC_MAGIC, 0x07, u32);
const IOC_DMA_SYNC = sys.linuxIow(IOC_MAGIC, 0x08, AuxDmaSyncReq);

pub const DmaBuf = struct {
    mem: []align(std.heap.page_size_min) u8,
    phys_addr: u32,
    slot: u32,
    flags: u32,
};

/// Silicon-proven SCHED_IDLE (policy = 5) anti-idle guard thread.
///
/// JZ4760B ERRATUM: Calling usleep()/nanosleep()/blocking I/O on Core 0 while
/// the AUX core is actively running allows Linux cpu_idle() -> MIPS `wait`
/// (LCR_LPM_IDLE), which corrupts the running AUX pipeline.
///
/// Pattern: Call `guard.arm()` right before triggering an async AUX job, and
/// `guard.disarm()` once the AUX job completes:
///   - While armed & main thread is working: uses ~0% CPU (SCHED_IDLE).
///   - While armed & main thread sleeps: keeps Core 0 out of MIPS `wait`.
///   - While disarmed: sleeps on condition variable (0% CPU).
pub const IdleGuard = struct {
    thread: ?std.Thread = null,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    const SCHED_IDLE: usize = 5;

    pub fn start(self: *IdleGuard) !void {
        if (builtin.os.tag != .linux) return;
        self.stop.store(false, .release);
        self.busy.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, workerFn, .{self});
    }

    pub fn deinit(self: *IdleGuard) void {
        if (self.thread) |thr| {
            self.mutex.lock();
            self.stop.store(true, .release);
            self.busy.store(false, .release);
            self.cond.signal();
            self.mutex.unlock();
            thr.join();
            self.thread = null;
        }
    }

    pub fn arm(self: *IdleGuard) void {
        if (self.thread == null) return;
        self.mutex.lock();
        self.busy.store(true, .release);
        self.cond.signal();
        self.mutex.unlock();
    }

    pub fn disarm(self: *IdleGuard) void {
        if (self.thread == null) return;
        self.busy.store(false, .release);
    }

    fn workerFn(self: *IdleGuard) void {
        if (builtin.os.tag == .linux) {
            // Set SCHED_IDLE (policy = 5) via raw Linux syscall (no libc needed)
            var param = extern struct { sched_priority: i32 = 0 }{};
            _ = std.os.linux.syscall3(
                .sched_setscheduler,
                0,
                SCHED_IDLE,
                @intFromPtr(&param),
            );
        }
        while (true) {
            self.mutex.lock();
            while (!self.busy.load(.acquire) and !self.stop.load(.acquire)) {
                self.cond.wait(&self.mutex);
            }
            const should_stop = self.stop.load(.acquire);
            self.mutex.unlock();
            if (should_stop) break;

            while (self.busy.load(.acquire) and !self.stop.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
        }
    }
};

pub const JzAux = struct {
    fd: if (builtin.os.tag == .linux) std.posix.fd_t else void,
    info: AuxInfo,
    tcsm0: []align(std.heap.page_size_min) volatile u8,
    sram: ?[]align(std.heap.page_size_min) volatile u8,
    tcsm1: ?[]align(std.heap.page_size_min) volatile u8 = null,

    pub fn open() !JzAux {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;

        const fd = try std.posix.open(DEV_PATH, .{ .ACCMODE = .RDWR }, 0);
        errdefer std.posix.close(fd);

        var info: AuxInfo = .{};
        if (std.os.linux.ioctl(fd, IOC_INFO, @intFromPtr(&info)) != 0)
            return error.IoctlFailed;

        const t0 = try std.posix.mmap(
            null,
            TCSM0_SIZE,
            std.posix.PROT.READ | std.posix.PROT.WRITE,
            .{ .TYPE = .SHARED },
            fd,
            MMAP_TCSM0,
        );
        errdefer std.posix.munmap(t0);

        var sram_slice: ?[]align(std.heap.page_size_min) volatile u8 = null;
        if (info.sram_size >= 4096) {
            if (std.posix.mmap(
                null,
                info.sram_size,
                std.posix.PROT.READ | std.posix.PROT.WRITE,
                .{ .TYPE = .SHARED },
                fd,
                MMAP_SRAM,
            )) |sr| {
                sram_slice = sr;
            } else |_| {}
        }

        return .{
            .fd = fd,
            .info = info,
            .tcsm0 = t0,
            .sram = sram_slice,
        };
    }

    pub fn close(self: *JzAux) void {
        if (builtin.os.tag == .linux) {
            _ = std.os.linux.ioctl(self.fd, IOC_STOP, 0);
            if (self.sram) |sr| std.posix.munmap(@volatileCast(sr));
            if (self.tcsm1) |t1| std.posix.munmap(@volatileCast(t1));
            std.posix.munmap(@volatileCast(self.tcsm0));
            std.posix.close(self.fd);
        }
    }

    pub fn loadFirmware(self: *JzAux, fw_bytes: []const u8, clear_tcsm0: bool, auto_start: bool) !void {
        if (fw_bytes.len == 0 or fw_bytes.len > TCSM1_SIZE) return error.FirmwareTooLarge;
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;

        var req: AuxLoadReq = .{
            .fw_ptr = @intCast(@intFromPtr(fw_bytes.ptr)),
            .fw_size = @intCast(fw_bytes.len),
            .clear_tcsm0 = if (clear_tcsm0) 1 else 0,
            .auto_start = if (auto_start) 1 else 0,
        };
        if (std.os.linux.ioctl(self.fd, IOC_LOAD, @intFromPtr(&req)) != 0)
            return error.LoadFailed;
    }

    pub fn start(self: *JzAux) !void {
        if (builtin.os.tag != .linux) return;
        if (std.os.linux.ioctl(self.fd, IOC_START, 0) != 0) return error.IoctlFailed;
    }

    pub fn stop(self: *JzAux) !void {
        if (builtin.os.tag != .linux) return;
        if (std.os.linux.ioctl(self.fd, IOC_STOP, 0) != 0) return error.IoctlFailed;
    }

    pub fn status(self: *JzAux) !AuxStatus {
        var st: AuxStatus = .{};
        if (builtin.os.tag != .linux) return st;
        if (std.os.linux.ioctl(self.fd, IOC_STATUS, @intFromPtr(&st)) != 0) return error.IoctlFailed;
        return st;
    }

    pub fn mapTcsm1(self: *JzAux) ![]align(std.heap.page_size_min) volatile u8 {
        if (self.tcsm1) |t1| return t1;
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        const t1 = try std.posix.mmap(
            null,
            TCSM1_SIZE,
            std.posix.PROT.READ | std.posix.PROT.WRITE,
            .{ .TYPE = .SHARED },
            self.fd,
            MMAP_TCSM1,
        );
        self.tcsm1 = t1;
        return t1;
    }

    /// Allocate a physically contiguous DDR2 buffer reachable by AUX DMAGP1.
    /// Tip: Keep individual allocations <= 1 MB (Linux 2.6 order:8 fragmentation rule).
    pub fn allocDma(self: *JzAux, size: u32, flags: u32) !DmaBuf {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        var req: AuxDmaAllocReq = .{ .size = size, .flags = flags };
        if (std.os.linux.ioctl(self.fd, IOC_DMA_ALLOC, @intFromPtr(&req)) != 0)
            return error.DmaAllocFailed;

        const mem = std.posix.mmap(
            null,
            req.alloc_size,
            std.posix.PROT.READ | std.posix.PROT.WRITE,
            .{ .TYPE = .SHARED },
            self.fd,
            @intCast(req.mmap_offset),
        ) catch |err| {
            var slot = req.slot;
            _ = std.os.linux.ioctl(self.fd, IOC_DMA_FREE, @intFromPtr(&slot));
            return err;
        };

        return .{
            .mem = mem,
            .phys_addr = req.phys_addr,
            .slot = req.slot,
            .flags = flags,
        };
    }

    pub fn freeDma(self: *JzAux, buf: *DmaBuf) void {
        if (builtin.os.tag == .linux) {
            std.posix.munmap(buf.mem);
            var slot = buf.slot;
            _ = std.os.linux.ioctl(self.fd, IOC_DMA_FREE, @intFromPtr(&slot));
        }
    }

    /// Flush/invalidate Core 0 L1 D-cache for a cached DDR2 DMA buffer range (size=0 => whole buf).
    pub fn syncDma(self: *JzAux, buf: *const DmaBuf, offset: u32, size: u32, dir: SyncDir) !void {
        if (builtin.os.tag != .linux) return;
        if ((buf.flags & DMA_UNCACHED) != 0) return;
        var req: AuxDmaSyncReq = .{
            .slot = buf.slot,
            .offset = offset,
            .size = size,
            .dir = @intFromEnum(dir),
        };
        if (std.os.linux.ioctl(self.fd, IOC_DMA_SYNC, @intFromPtr(&req)) != 0)
            return error.DmaSyncFailed;
    }

    /// Typed volatile view of the 12 KB contiguous SRAM mailbox (`0x132D0000`).
    pub inline fn sramPtr(self: *JzAux, comptime T: type) ?*volatile T {
        const sr = self.sram orelse return null;
        if (sr.len < @sizeOf(T)) return null;
        return @ptrCast(@alignCast(sr.ptr));
    }

    /// Typed volatile view of the 16 KB TCSM0 region (`0x132B0000`).
    pub inline fn tcsm0Ptr(self: *JzAux, comptime T: type) *volatile T {
        std.debug.assert(@sizeOf(T) <= TCSM0_SIZE);
        return @ptrCast(@alignCast(self.tcsm0.ptr));
    }
};
