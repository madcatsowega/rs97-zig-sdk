//! Example 02 (Shared Protocol): Core 0 <-> 330 MHz AUX Core mailbox layout in 12 KB SRAM (`0x132D0000`)
pub const MAGIC_READY: u32 = 0x5A494732; // "ZIG2"

pub const Mailbox = extern struct {
    magic: u32,        // +0x00: AUX writes MAGIC_READY on boot
    submit_seq: u32,   // +0x04: Core 0 increments to dispatch a job
    done_seq: u32,     // +0x08: AUX updates once DMAGP1 push finishes
    src_ddr_phys: u32, // +0x0C: Physical DDR2 address of input u32 RGB pixels
    dst_ddr_phys: u32, // +0x10: Physical DDR2 address of output u32 RGB pixels
    tint_rgb: u32,     // +0x14: 0x00RRGGBB tint color for MXU Q8MUL
    pixel_count: u32,  // +0x18: Number of u32 pixels (<= 512 per batch)
    reserved: u32,     // +0x1C
};
