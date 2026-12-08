//! Zero-dependency OSS (/dev/dsp) 16-bit stereo PCM audio output for RS-97 Plus.
//! Works in both static musl and dynamic uClibc builds without SDL2_mixer or ALSA.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

const SNDCTL_DSP_SPEED: u32 = sys.linuxIowr('P', 2, i32);
const SNDCTL_DSP_STEREO: u32 = sys.linuxIowr('P', 3, i32);
const SNDCTL_DSP_SETFMT: u32 = sys.linuxIowr('P', 5, i32);
const SNDCTL_DSP_SETFRAGMENT: u32 = sys.linuxIowr('P', 10, i32);

const AFMT_S16_LE: i32 = 0x00000010;

pub const OssAudio = struct {
    fd: if (builtin.os.tag == .linux) std.posix.fd_t else void,
    sample_rate: u32,
    channels: u32,

    pub const Config = struct {
        sample_rate: u32 = 44100,
        stereo: bool = true,
        /// Fragment log2 size (e.g. 11 => 2048 bytes = 512 stereo s16 frames)
        frag_shift: u16 = 11,
        frag_count: u16 = 4,
    };

    pub fn open(cfg: Config) !OssAudio {
        if (builtin.os.tag != .linux) {
            return .{ .fd = {}, .sample_rate = cfg.sample_rate, .channels = if (cfg.stereo) 2 else 1 };
        }
        const fd = try std.posix.open("/dev/dsp", .{ .ACCMODE = .WRONLY }, 0);
        errdefer std.posix.close(fd);

        var frag: i32 = (@as(i32, cfg.frag_count) << 16) | @as(i32, cfg.frag_shift);
        _ = std.os.linux.ioctl(fd, SNDCTL_DSP_SETFRAGMENT, @intFromPtr(&frag));

        var fmt: i32 = AFMT_S16_LE;
        if (std.os.linux.ioctl(fd, SNDCTL_DSP_SETFMT, @intFromPtr(&fmt)) != 0)
            return error.AudioFormatUnsupported;

        var stereo: i32 = if (cfg.stereo) 1 else 0;
        if (std.os.linux.ioctl(fd, SNDCTL_DSP_STEREO, @intFromPtr(&stereo)) != 0)
            return error.AudioChannelsUnsupported;

        var rate: i32 = @intCast(cfg.sample_rate);
        if (std.os.linux.ioctl(fd, SNDCTL_DSP_SPEED, @intFromPtr(&rate)) != 0)
            return error.AudioRateUnsupported;

        return .{
            .fd = fd,
            .sample_rate = @intCast(rate),
            .channels = if (stereo != 0) 2 else 1,
        };
    }

    pub fn close(self: *OssAudio) void {
        if (builtin.os.tag == .linux) {
            std.posix.close(self.fd);
        }
    }

    /// Write interleaved signed 16-bit PCM samples to /dev/dsp.
    pub fn writeS16(self: *OssAudio, samples: []const i16) !usize {
        if (builtin.os.tag != .linux) return samples.len;
        const bytes = std.mem.sliceAsBytes(samples);
        const written = try std.posix.write(self.fd, bytes);
        return written / @sizeOf(i16);
    }
};
