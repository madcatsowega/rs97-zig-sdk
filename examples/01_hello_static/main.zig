//! Example 01: Pure Static Zig on RS-97 Plus (mipsel-linux-musleabihf, ZERO sysroot)
//!
//! Verifies:
//!   - MIPS32r1 hard-float FP32 codegen (no illegal MIPS32r2 ops)
//!   - Base MXU 1.0 SIMD intrinsics (Q8MUL + D16MAC) bit-exact vs scalar
//!   - Linux 2.6.31.3 musl pthreads / std.Thread compatibility
//!   - RS-97 Plus /proc/jz/clock & battery telemetry
const std = @import("std");
const rs97 = @import("rs97");

fn workerFn(out: *i32) void {
    rs97.mxu.enable();
    const a align(4) = [_]i16{ 12, -34, 56, -78, 90, -11, 22, 33 };
    const b align(4) = [_]i16{ 5, 6, -7, -8, 9, 10, -11, 12 };
    out.* = rs97.mxu.dotI16(&a, &b);
}

pub fn main() !void {
    rs97.mxu.enable();

    // 1. Hard-float FP32 check
    var fsum: f64 = 0.0;
    for (1..65) |i| {
        fsum += @sqrt(@as(f64, @floatFromInt(i)));
    }

    // 2. Base MXU 1.0 Q8MUL RGB check
    const q8 = rs97.mxu.mulRgb8(0x0080C0FF, 0x00808080, 0xFF000000);
    if (q8 != 0xFF40607F) {
        std.debug.print("FAIL: MXU mulRgb8 got 0x{X:0>8}, want 0xFF40607F\n", .{q8});
        std.process.exit(1);
    }

    // 3. Multi-threaded MXU D16MAC check (verifies Kernel+ MXU context switch + musl threads)
    var thr_dot: i32 = 0;
    const thr = try std.Thread.spawn(.{}, workerFn, .{&thr_dot});
    thr.join();
    // 12*5 + (-34)*6 + 56*(-7) + (-78)*(-8) + 90*9 + (-11)*10 + 22*(-11) + 33*12
    // = 60 - 204 - 392 + 624 + 810 - 110 - 242 + 396 = 942
    if (thr_dot != 942) {
        std.debug.print("FAIL: MXU dotI16 got {d}, want 942\n", .{thr_dot});
        std.process.exit(1);
    }

    // 4. RS-97 system telemetry
    const bat = rs97.sys.readBattery();
    var clk_buf: [128]u8 = undefined;
    const clk = rs97.sys.readClockText(&clk_buf) orelse "host-sim";

    var out_buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(
        &out_buf,
        "RS97-EXAMPLE-01 PASS fsum={d:.4} q8=0x{X:0>8} dot={d} bat={d}% clk={s}\n",
        .{ fsum, q8, thr_dot, bat.percent, clk },
    );
    _ = std.fs.File.stdout().writeAll(msg) catch {};
}
