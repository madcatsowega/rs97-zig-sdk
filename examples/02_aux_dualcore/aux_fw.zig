//! Example 02 (Bare-Metal 330 MHz AUX Core Firmware — Pure Zig!)
//!
//! Runs directly from 1-cycle zero-wait TCSM1 (`0xF4000000`, 32 KB).
//! On each job submitted via 12 KB SRAM mailbox:
//!   1. Pulls input RGB pixels DDR2 -> TCSM1 via bus-safe DMAGP1 (`0x13220000`)
//!   2. Multiplies each pixel by `tint_rgb` using AUX's own Base MXU 1.0 `Q8MUL`
//!   3. Pushes result pixels TCSM1 -> DDR2 via DMAGP1
//!   4. Signals completion via `mailbox.done_seq`
const aux_fw = @import("rs97_aux_fw");
const proto = @import("proto.zig");

// Keep descriptor + 2 KB pixel work buffer in fast 1-cycle TCSM1 (.bss)!
var dma_desc: aux_fw.DmaDesc align(16) = undefined;
var tcsm1_buf: [512]u32 align(16) = undefined;

fn auxMain() callconv(.c) noreturn {
    const mb = aux_fw.sramPtr(proto.Mailbox);
    const buf: [*]volatile u32 = &tcsm1_buf;
    const buf_phys = aux_fw.tcsm1VaToPhys(@intFromPtr(&tcsm1_buf));
    mb.done_seq = 0;
    mb.magic = proto.MAGIC_READY;

    var last_seq: u32 = 0;
    while (true) {
        const seq = mb.submit_seq;
        if (seq == last_seq) continue;

        const max_px: u32 = tcsm1_buf.len;
        const count: u32 = @min(mb.pixel_count, max_px);
        const bytes: u32 = count * @sizeOf(u32);
        const tint: u32 = mb.tint_rgb;

        if (bytes > 0) {
            // 1. DDR2 -> TCSM1 via DMAGP1
            aux_fw.DmaGp1.copy1d(&dma_desc, mb.src_ddr_phys, buf_phys, bytes, true);

            // 2. Process in 1-cycle zero-wait TCSM1 with Base MXU 1.0 Q8MUL
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                buf[i] = aux_fw.mxu.mulRgb8(buf[i], tint, 0xFF000000);
            }

            // 3. TCSM1 -> DDR2 via DMAGP1
            aux_fw.DmaGp1.copy1d(&dma_desc, buf_phys, mb.dst_ddr_phys, bytes, true);
        }

        last_seq = seq;
        mb.done_seq = seq;
    }
}

comptime {
    aux_fw.exportEntry(auxMain);
}
