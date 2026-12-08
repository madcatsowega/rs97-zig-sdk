//! Freestanding Ingenic JZ4760B 330 MHz AUX Core Runtime Library (Bare-Metal MIPS32r1)
//!
//! Runs directly from 1-cycle zero-wait TCSM1 (`0xF4000000`, 32 KB).
//! Encodes EVERY silicon-verified JZ4760B AHB1/DMAGP/VPUTLB bus-safety rule:
//!   - DMAGP1 (`0x13220000`): bidirectional 2D DMA DDR2 <-> TCSM1 (258–369 MB/s)
//!   - DMAGP0 (`0x13210000`): AHB1-local 2D DMA TCSM0 <-> TCSM1
//!   - NEVER writes 0x2 to GP_DCS (wedges AHB1!)
//!   - ALWAYS waits for ENDF (bit 2 == 1) before launching
//!   - ALWAYS performs dummy DHA read barrier after writing GP_DCS = 1
//!   - Direct AUX CPU loads/stores ONLY reach TCSM1/TCSM0/SRAM/AHB1 MMIO (never DDR2!)
pub const mxu = @import("mxu.zig");

/// AUX-core address space (empirically verified on JZ4760B silicon)
pub const Addr = struct {
    pub const GP0_BASE: usize = 0x13210000;    // TCSM0 <-> TCSM1 2D DMA
    pub const GP1_BASE: usize = 0x13220000;    // DDR2  <-> TCSM1 2D DMA (requires VPUTLB)
    pub const VPUTLB_BASE: usize = 0x13240000; // 8-entry AHB1->AHB0 TLB (configured by jz_aux.ko)
    pub const CTRL_BASE: usize = 0x132A0000;   // AUX_CTRL
    pub const TCSM0_BASE: usize = 0x132B0000;  // 16 KB (AHB1 wait states)
    pub const TCSM1_PHYS: usize = 0x132C0000;  // 32 KB physical address (for DMAGP descriptors)
    pub const TCSM1_VA: usize = 0xF4000000;    // 32 KB AUX 1-cycle zero-wait VA
    pub const SRAM_BASE: usize = 0x132D0000;   // 12 KB contiguous SRAM
};

pub const TCSM0_SIZE: usize = 16 * 1024;
pub const TCSM1_SIZE: usize = 32 * 1024;
pub const SRAM_SIZE: usize = 12 * 1024;

/// Convert a TCSM1 AUX virtual address (`0xF400xxxx`) to its physical DMA address (`0x132Cxxxx`).
pub inline fn tcsm1VaToPhys(va: usize) u32 {
    return @intCast(Addr.TCSM1_PHYS + (va - Addr.TCSM1_VA));
}

pub inline fn sramPtr(comptime T: type) *volatile T {
    return @ptrFromInt(Addr.SRAM_BASE);
}

pub inline fn tcsm0Ptr(comptime T: type) *volatile T {
    return @ptrFromInt(Addr.TCSM0_BASE);
}

/// 4-word (16-byte) 2D-DMA descriptor node in TCSM1 (must be 4-byte aligned in TCSM1).
pub const DmaDesc = extern struct {
    tsa: u32,  // Source physical address
    tda: u32,  // Destination physical address
    strd: u32, // (TYP<<30) | (TST<<16) | (FRM<<14) | TDT
    unit: u32, // (TAG<<31) | (TRN<<16) | NUM
};

pub inline fn packStrd(src_stride: u32, frm: u32, dst_stride: u32) u32 {
    return ((src_stride & 0x3FFF) << 16) | ((frm & 3) << 14) | (dst_stride & 0x3FFF);
}

pub inline fn packUnit(unlink_last: bool, row_bytes: u32, total_bytes: u32) u32 {
    const ul: u32 = if (unlink_last) 1 else 0;
    return (ul << 31) | ((row_bytes & 0x7FFF) << 16) | (total_bytes & 0xFFFF);
}

/// Bus-safe 2D DMA transfer engine wrapper (works for DMAGP1 and DMAGP0).
pub fn DmaEngine(comptime base_addr: usize) type {
    return struct {
        const dha: *volatile u32 = @ptrFromInt(base_addr + 0x00);
        const dcs: *volatile u32 = @ptrFromInt(base_addr + 0x04);

        /// Spin until ENDF (bit 2) == 1 (engine idle).
        pub inline fn waitIdle() void {
            while ((dcs.* & 4) == 0) {}
        }

        /// Launch a single 2D strided transfer using `desc` located in TCSM1.
        /// Enforces ALL JZ4760B bus safety rules:
        ///   1. Waits for ENDF == 1 before modifying descriptor / DHA
        ///   2. NEVER writes 0x2 to GP_DCS
        ///   3. Issues mandatory dummy DHA read before polling ENDF
        pub inline fn transfer2d(
            desc: *volatile DmaDesc,
            src_phys: u32,
            dst_phys: u32,
            src_stride: u32,
            dst_stride: u32,
            row_bytes: u32,
            total_bytes: u32,
            wait_done: bool,
        ) void {
            waitIdle();
            desc.tsa = src_phys;
            desc.tda = dst_phys;
            desc.strd = packStrd(src_stride, 0, dst_stride);
            desc.unit = packUnit(true, row_bytes, total_bytes);
            dha.* = tcsm1VaToPhys(@intFromPtr(desc));
            dcs.* = 1; // Launch (NEVER write 0x2!)
            _ = dha.*; // Mandatory read barrier before polling ENDF
            if (wait_done) waitIdle();
        }

        /// Convenience 1D contiguous DMA transfer (bytes <= 65535).
        pub inline fn copy1d(
            desc: *volatile DmaDesc,
            src_phys: u32,
            dst_phys: u32,
            num_bytes: u32,
            wait_done: bool,
        ) void {
            transfer2d(desc, src_phys, dst_phys, num_bytes, num_bytes, num_bytes, num_bytes, wait_done);
        }
    };
}

/// DMAGP1 (`0x13220000`): Full bidirectional `DDR2 <-> TCSM1` 2D hardware DMA (258–369 MB/s).
pub const DmaGp1 = DmaEngine(Addr.GP1_BASE);

/// DMAGP0 (`0x13210000`): AHB1-local `TCSM0 <-> TCSM1` 2D hardware DMA.
pub const DmaGp0 = DmaEngine(Addr.GP0_BASE);

/// Standard bare-metal AUX core entry point generator.
/// Initializes `$sp = _stack_top`, enables Base MXU 1.0 (`S32I2M xr16, 1`),
/// zeroes `.bss`, and calls `aux_main()`.
pub fn exportEntry(comptime aux_main_fn: fn () callconv(.c) noreturn) void {
    const Holder = struct {
        export fn aux_main_entry() callconv(.c) noreturn {
            aux_main_fn();
        }
        export fn _start() linksection(".text.entry") callconv(.naked) noreturn {
            asm volatile (
                \\ .set noreorder
                \\ la $sp, _stack_top
                \\ li $v0, 1
                \\ .word 0x7002042f
                \\ la $t0, __bss_start
                \\ la $t1, __bss_end
                \\ 1:
                \\ beq $t0, $t1, 2f
                \\ nop
                \\ sw $zero, 0($t0)
                \\ b 1b
                \\ addiu $t0, $t0, 4
                \\ 2:
                \\ jal aux_main_entry
                \\ nop
                \\ 3:
                \\ b 3b
                \\ nop
            );
        }
    };
    _ = &Holder._start;
}
