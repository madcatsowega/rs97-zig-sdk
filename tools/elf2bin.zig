//! Pure-Zig ELF32 -> flat binary extractor for Ingenic JZ4760B 330 MHz AUX firmware.
//!
//! Enforces silicon-verified TCSM1 bounds (0xF4000000, max 32 KB; 0x8000 mirrors 0x0000)
//! so an oversized AUX firmware fails cleanly at build time instead of corrupting
//! the AUX stack or wrapping across the 32 KB mirror boundary.
//!
//! Usage: elf2bin <input.elf> <output.bin> [--max-bytes=<N>] [--base=<HEX>]
const std = @import("std");

pub fn main() !void {
    var gpa_impl: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa_impl.deinit();
    const allocator = gpa_impl.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 3) {
        std.debug.print("Usage: elf2bin <input.elf> <output.bin> [--max-bytes=32768] [--base=0xF4000000]\n", .{});
        std.process.exit(1);
    }

    const in_path = args[1];
    const out_path = args[2];
    var max_bytes: u32 = 32 * 1024;
    var expected_base: u32 = 0xF4000000;

    for (args[3..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--max-bytes=")) {
            max_bytes = try std.fmt.parseInt(u32, arg["--max-bytes=".len..], 0);
        } else if (std.mem.startsWith(u8, arg, "--base=")) {
            expected_base = try std.fmt.parseInt(u32, arg["--base=".len..], 0);
        }
    }

    const elf_bytes = try std.fs.cwd().readFileAlloc(allocator, in_path, 4 * 1024 * 1024);
    defer allocator.free(elf_bytes);

    if (elf_bytes.len < @sizeOf(std.elf.Elf32_Ehdr)) {
        std.debug.print("elf2bin: input too small to be ELF32\n", .{});
        std.process.exit(1);
    }

    const ehdr = std.mem.bytesToValue(std.elf.Elf32_Ehdr, elf_bytes[0..@sizeOf(std.elf.Elf32_Ehdr)]);
    if (!std.mem.eql(u8, ehdr.e_ident[0..4], std.elf.MAGIC) or
        ehdr.e_ident[std.elf.EI_CLASS] != std.elf.ELFCLASS32 or
        ehdr.e_ident[std.elf.EI_DATA] != std.elf.ELFDATA2LSB)
    {
        std.debug.print("elf2bin: expected 32-bit little-endian ELF\n", .{});
        std.process.exit(1);
    }

    var min_addr: u32 = std.math.maxInt(u32);
    var max_file_end: u32 = 0;
    var max_mem_end: u32 = 0;
    var load_count: usize = 0;

    var i: usize = 0;
    while (i < ehdr.e_phnum) : (i += 1) {
        const off = ehdr.e_phoff + i * ehdr.e_phentsize;
        if (off + @sizeOf(std.elf.Elf32_Phdr) > elf_bytes.len) return error.InvalidElf;
        const phdr = std.mem.bytesToValue(
            std.elf.Elf32_Phdr,
            elf_bytes[off .. off + @sizeOf(std.elf.Elf32_Phdr)],
        );
        if (phdr.p_type != std.elf.PT_LOAD) continue;
        if (phdr.p_memsz == 0) continue;

        const base = phdr.p_paddr;
        if (base < min_addr) min_addr = base;
        if (phdr.p_filesz > 0) {
            const fend = base + phdr.p_filesz;
            if (fend > max_file_end) max_file_end = fend;
        }
        const mend = base + phdr.p_memsz;
        if (mend > max_mem_end) max_mem_end = mend;
        load_count += 1;
    }

    if (load_count == 0 or max_file_end <= min_addr) {
        std.debug.print("elf2bin: no PT_LOAD segments found in {s}\n", .{in_path});
        std.process.exit(1);
    }

    if (min_addr != expected_base) {
        std.debug.print(
            "elf2bin: ERROR base address 0x{X:0>8} != expected TCSM1 base 0x{X:0>8}\n",
            .{ min_addr, expected_base },
        );
        std.process.exit(1);
    }

    const bin_size: u32 = max_file_end - min_addr;
    const total_mem: u32 = max_mem_end - min_addr;
    if (total_mem > max_bytes) {
        std.debug.print(
            "elf2bin: ERROR AUX firmware exceeds TCSM1 budget ({d} B total incl. .bss > {d} B limit)\n",
            .{ total_mem, max_bytes },
        );
        std.process.exit(1);
    }

    const out_buf = try allocator.alloc(u8, bin_size);
    defer allocator.free(out_buf);
    @memset(out_buf, 0);

    i = 0;
    while (i < ehdr.e_phnum) : (i += 1) {
        const off = ehdr.e_phoff + i * ehdr.e_phentsize;
        const phdr = std.mem.bytesToValue(
            std.elf.Elf32_Phdr,
            elf_bytes[off .. off + @sizeOf(std.elf.Elf32_Phdr)],
        );
        if (phdr.p_type != std.elf.PT_LOAD or phdr.p_filesz == 0) continue;
        const dst_off = phdr.p_paddr - min_addr;
        if (phdr.p_offset + phdr.p_filesz > elf_bytes.len) return error.InvalidElf;
        @memcpy(
            out_buf[dst_off .. dst_off + phdr.p_filesz],
            elf_bytes[phdr.p_offset .. phdr.p_offset + phdr.p_filesz],
        );
    }

    if (std.fs.path.dirname(out_path)) |dir| {
        std.fs.cwd().makePath(dir) catch {};
    }
    try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = out_buf });
}
