//! Example 02 (Main CPU Host): Loads embedded Zig AUX firmware into 330 MHz AUX Core,
//! streams pixels through DDR2 <-> TCSM1 via VPUTLB + DMAGP1 + Base MXU 1.0, protects
//! Core 0 with SCHED_IDLE IdleGuard, and verifies 100% bit-exact Core 0 vs AUX output.
const std = @import("std");
const rs97 = @import("rs97");
const proto = @import("proto.zig");

const aux_fw_bin = @embedFile("aux_fw.bin");

pub fn main() !void {
    rs97.mxu.enable();

    var aux = try rs97.aux.JzAux.open();
    defer aux.close();

    var guard: rs97.aux.IdleGuard = .{};
    try guard.start();
    defer guard.deinit();

    const mb = aux.sramPtr(proto.Mailbox) orelse return error.SramUnavailable;
    mb.magic = 0;
    mb.submit_seq = 0;
    mb.done_seq = 0;

    // Allocate 16 KB cached contiguous DDR2 buffer (8 KB src + 8 KB dst)
    var dma = try aux.allocDma(16384, rs97.aux.DMA_CACHED);
    defer aux.freeDma(&dma);

    // Load & boot our Zig-compiled bare-metal AUX firmware at 0xF4000000
    try aux.loadFirmware(aux_fw_bin, true, true);

    var wait_boot: usize = 500_000;
    while (mb.magic != proto.MAGIC_READY and wait_boot > 0) : (wait_boot -= 1) {}
    if (mb.magic != proto.MAGIC_READY) {
        std.debug.print("FAIL: AUX firmware boot timeout (magic=0x{X:0>8})\n", .{mb.magic});
        std.process.exit(1);
    }

    const N: usize = 256;
    const src_px = std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(dma.mem[0 .. N * 4])));
    const dst_px = std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(dma.mem[8192 .. 8192 + N * 4])));
    const tint: u32 = 0x00C89060;

    for (0..N) |i| {
        const r: u32 = @intCast((i * 7) & 0xFF);
        const g: u32 = @intCast((i * 13 + 40) & 0xFF);
        const b: u32 = @intCast((255 - i) & 0xFF);
        src_px[i] = (r << 16) | (g << 8) | b;
        dst_px[i] = 0;
    }

    // Writeback src AND flush/invalidate dirty dst lines so Core 0 L1 D$ cannot overwrite DMAGP1 output!
    try aux.syncDma(&dma, 0, 0, .both);

    // Arm SCHED_IDLE anti-idle guard while AUX is actively working!
    guard.arm();
    mb.src_ddr_phys = dma.phys_addr;
    mb.dst_ddr_phys = dma.phys_addr + 8192;
    mb.tint_rgb = tint;
    mb.pixel_count = N;
    mb.submit_seq = 1;

    var spins: usize = 2_000_000;
    while (mb.done_seq < 1 and spins > 0) : (spins -= 1) {
        std.atomic.spinLoopHint();
    }
    guard.disarm();

    if (mb.done_seq < 1) {
        std.debug.print("FAIL: AUX DMAGP1 job timeout\n", .{});
        std.process.exit(2);
    }

    // Invalidate Core 0 L1 D-cache so Core 0 reads DMAGP1's output from DDR2
    try aux.syncDma(&dma, 8192, N * 4, .to_cpu);

    var mismatches: usize = 0;
    for (0..N) |i| {
        const expect = rs97.mxu.mulRgb8(src_px[i], tint, 0xFF000000);
        if (dst_px[i] != expect) {
            if (mismatches < 4) {
                std.debug.print("DIFF[{d}]: got=0x{X:0>8} want=0x{X:0>8}\n", .{ i, dst_px[i], expect });
            }
            mismatches += 1;
        }
    }

    var buf: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(
        &buf,
        "RS97-EXAMPLE-02 {s} fw={d}B hclk={d}MHz pixels={d} diffs={d}\n",
        .{ if (mismatches == 0) "PASS" else "FAIL", aux_fw_bin.len, aux.info.hclk_mhz, N, mismatches },
    );
    _ = std.fs.File.stdout().writeAll(line) catch {};
    if (mismatches != 0) std.process.exit(3);
}
