//! Pure-Zig SquashFS v4.0 (-comp gzip / RFC 1950 zlib) .opk packager for RS-97 Plus / RetroFW 2.3+.
//!
//! Runs natively on Windows, Linux, and macOS with ZERO external dependencies
//! (no mksquashfs, no WSL, no MSYS2).
//!
//! RetroFW's Linux 2.6.31.3 kernel ONLY supports gzip/zlib SquashFS v4.0 (never xz/zstd).
//! Every output image is root-owned (uid=0, gid=0), no-exports, no-xattrs, 4 KB padded,
//! and verified compatible with both Linux `unsquashfs` and RetroFW 2.3+ loop-mount.
//!
//! Usage:
//!   mkopk <input_dir> <output.opk> [--exec=<relpath>]...
const std = @import("std");

const SQUASHFS_MAGIC: u32 = 0x73717368; // "hsqs"
const BLOCK_SIZE: u32 = 131072; // 128 KB
const BLOCK_LOG: u16 = 17;
const META_BLOCK_SIZE: usize = 8192;
const COMP_GZIP: u16 = 1;
const FLAG_NO_FRAGMENTS: u16 = 0x0010;
const FLAG_NO_XATTRS: u16 = 0x0200;
const INODE_DIR: u16 = 1;
const INODE_REG: u16 = 2;
const INVALID_BLK: u64 = 0xFFFFFFFFFFFFFFFF;
const NO_FRAGMENT: u32 = 0xFFFFFFFF;
const DATA_UNCOMPRESSED_BIT: u32 = 1 << 24;
const META_UNCOMPRESSED_BIT: u16 = 0x8000;

// ---------------------------------------------------------------------------
// Self-contained RFC 1950 (zlib) + RFC 1951 (LZ77 + Fixed Huffman) compressor
// ---------------------------------------------------------------------------
const BitWriter = struct {
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    bits: u64 = 0,
    nbits: u6 = 0,

    fn writeBits(self: *BitWriter, val: u32, count: u6) !void {
        self.bits |= (@as(u64, val) << self.nbits);
        self.nbits += count;
        while (self.nbits >= 8) {
            try self.out.append(self.alloc, @truncate(self.bits & 0xFF));
            self.bits >>= 8;
            self.nbits -= 8;
        }
    }

    fn writeBitsRev(self: *BitWriter, val: u32, count: u5) !void {
        var i: u5 = count;
        while (i > 0) {
            i -= 1;
            const b: u32 = (val >> i) & 1;
            try self.writeBits(b, 1);
        }
    }

    fn flush(self: *BitWriter) !void {
        if (self.nbits > 0) {
            try self.out.append(self.alloc, @truncate(self.bits & 0xFF));
            self.bits = 0;
            self.nbits = 0;
        }
    }
};

fn emitFixedLitLen(bw: *BitWriter, sym: u16) !void {
    if (sym <= 143) {
        try bw.writeBitsRev(0x30 + sym, 8);
    } else if (sym <= 255) {
        try bw.writeBitsRev(0x190 + (sym - 144), 9);
    } else if (sym <= 279) {
        try bw.writeBitsRev(sym - 256, 7);
    } else {
        try bw.writeBitsRev(0xC0 + (sym - 280), 8);
    }
}

const len_base = [_]u16{
    3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
    31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};
const len_extra = [_]u6{
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
    2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
};
const dist_base = [_]u16{
    1,    2,    3,    4,    5,    7,    9,    13,   17,   25,
    33,   49,   65,   97,   129,  193,  257,  385,  513,  769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};
const dist_extra = [_]u6{
    0, 0, 0, 0, 1, 1, 2, 2,  3,  3,
    4, 4, 5, 5, 6, 6, 7, 7,  8,  8,
    9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};

fn emitMatch(bw: *BitWriter, length: usize, distance: usize) !void {
    var lidx: usize = 0;
    while (lidx + 1 < len_base.len and length >= len_base[lidx + 1]) : (lidx += 1) {}
    try emitFixedLitLen(bw, @intCast(257 + lidx));
    if (len_extra[lidx] > 0) {
        try bw.writeBits(@intCast(length - len_base[lidx]), len_extra[lidx]);
    }
    var didx: usize = 0;
    while (didx + 1 < dist_base.len and distance >= dist_base[didx + 1]) : (didx += 1) {}
    try bw.writeBitsRev(@intCast(didx), 5);
    if (dist_extra[didx] > 0) {
        try bw.writeBits(@intCast(distance - dist_base[didx]), dist_extra[didx]);
    }
}

fn hash3(data: []const u8, pos: usize) usize {
    const v: u32 = (@as(u32, data[pos]) << 16) | (@as(u32, data[pos + 1]) << 8) | @as(u32, data[pos + 2]);
    return @intCast(((v *% 0x1E35A7BD) >> 18) & 0x3FFF);
}

fn adler32(data: []const u8) u32 {
    var s1: u32 = 1;
    var s2: u32 = 0;
    for (data) |b| {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}

/// Compress `src` into an RFC 1950 zlib stream (fixed Huffman + LZ77 hash chain).
fn zlibCompress(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, src.len / 2 + 64);

    // Zlib header: CMF=0x78 (deflate 32K), FLG=0x9C (default, FCHECK valid)
    try out.append(alloc, 0x78);
    try out.append(alloc, 0x9C);

    var bw: BitWriter = .{ .out = &out, .alloc = alloc };
    // BFINAL=1, BTYPE=01 (fixed Huffman)
    try bw.writeBits(1, 1);
    try bw.writeBits(1, 2);

    const head = try alloc.alloc(i32, 16384);
    defer alloc.free(head);
    @memset(head, -1);

    const prev = try alloc.alloc(i32, 32768);
    defer alloc.free(prev);
    @memset(prev, -1);

    var pos: usize = 0;
    while (pos < src.len) {
        var best_len: usize = 0;
        var best_dist: usize = 0;

        if (pos + 3 <= src.len) {
            const h = hash3(src, pos);
            var cur = head[h];
            prev[pos & 32767] = cur;
            head[h] = @intCast(pos);

            var chain: usize = 0;
            const max_len = @min(@as(usize, 258), src.len - pos);
            while (cur >= 0 and chain < 32) : (chain += 1) {
                const cpos: usize = @intCast(cur);
                const dist = pos - cpos;
                if (dist == 0 or dist > 32768) break;
                if (src[cpos] == src[pos] and src[cpos + best_len] == src[pos + best_len]) {
                    var l: usize = 0;
                    while (l < max_len and src[cpos + l] == src[pos + l]) : (l += 1) {}
                    if (l > best_len) {
                        best_len = l;
                        best_dist = dist;
                        if (l == max_len) break;
                    }
                }
                const next_cur = prev[cpos & 32767];
                if (next_cur >= cur) break;
                cur = next_cur;
            }
        }

        if (best_len >= 3) {
            try emitMatch(&bw, best_len, best_dist);
            var k: usize = 1;
            while (k < best_len) : (k += 1) {
                if (pos + k + 3 <= src.len) {
                    const h2 = hash3(src, pos + k);
                    prev[(pos + k) & 32767] = head[h2];
                    head[h2] = @intCast(pos + k);
                }
            }
            pos += best_len;
        } else {
            try emitFixedLitLen(&bw, src[pos]);
            pos += 1;
        }
    }

    // End-of-block symbol (256)
    try emitFixedLitLen(&bw, 256);
    try bw.flush();

    // Big-endian Adler-32 trailer
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, adler32(src), .big);
    try out.appendSlice(alloc, &trailer);
    return try out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// SquashFS Metadata Block Builder (8 KB uncompressed chunks -> zlib/raw)
// ---------------------------------------------------------------------------
const MetaRef = struct {
    block_offset: u32,
    byte_offset: u16,
};

const MetaWriter = struct {
    alloc: std.mem.Allocator,
    compressed: std.ArrayList(u8) = .empty,
    pending: [META_BLOCK_SIZE]u8 = undefined,
    pending_len: usize = 0,

    fn deinit(self: *MetaWriter) void {
        self.compressed.deinit(self.alloc);
    }

    fn currentRef(self: *const MetaWriter) MetaRef {
        return .{
            .block_offset = @intCast(self.compressed.items.len),
            .byte_offset = @intCast(self.pending_len),
        };
    }

    fn flushBlock(self: *MetaWriter) !void {
        if (self.pending_len == 0) return;
        const raw = self.pending[0..self.pending_len];
        const comp = try zlibCompress(self.alloc, raw);
        defer self.alloc.free(comp);

        var hdr: [2]u8 = undefined;
        if (comp.len < raw.len) {
            std.mem.writeInt(u16, &hdr, @intCast(comp.len), .little);
            try self.compressed.appendSlice(self.alloc, &hdr);
            try self.compressed.appendSlice(self.alloc, comp);
        } else {
            std.mem.writeInt(u16, &hdr, @as(u16, @intCast(raw.len)) | META_UNCOMPRESSED_BIT, .little);
            try self.compressed.appendSlice(self.alloc, &hdr);
            try self.compressed.appendSlice(self.alloc, raw);
        }
        self.pending_len = 0;
    }

    fn writeBytes(self: *MetaWriter, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const avail = META_BLOCK_SIZE - self.pending_len;
            const take = @min(avail, data.len - off);
            @memcpy(self.pending[self.pending_len .. self.pending_len + take], data[off .. off + take]);
            self.pending_len += take;
            off += take;
            if (self.pending_len == META_BLOCK_SIZE) {
                try self.flushBlock();
            }
        }
    }

    fn writeInt(self: *MetaWriter, comptime T: type, val: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, val, .little);
        try self.writeBytes(&buf);
    }
};

// ---------------------------------------------------------------------------
// Directory Tree Scanner & SquashFS Writer
// ---------------------------------------------------------------------------
const Node = struct {
    name: []u8,
    full_path: []u8,
    is_dir: bool,
    mode: u16,
    mtime: u32,
    inode_num: u32 = 0,
    inode_ref: MetaRef = .{ .block_offset = 0, .byte_offset = 0 },
    children: std.ArrayList(*Node) = .empty,
    // Regular file fields
    file_size: u32 = 0,
    blocks_start: u32 = 0,
    block_sizes: std.ArrayList(u32) = .empty,

    fn deinit(self: *Node, alloc: std.mem.Allocator) void {
        for (self.children.items) |c| {
            c.deinit(alloc);
            alloc.destroy(c);
        }
        self.children.deinit(alloc);
        self.block_sizes.deinit(alloc);
        alloc.free(self.name);
        alloc.free(self.full_path);
    }
};

fn nodeLessThan(_: void, a: *Node, b: *Node) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn isElfOrScript(path: []const u8) bool {
    const file = std.fs.cwd().openFile(path, .{}) catch return false;
    defer file.close();
    var magic: [4]u8 = undefined;
    const n = file.read(&magic) catch return false;
    if (n >= 4 and std.mem.eql(u8, &magic, "\x7fELF")) return true;
    if (n >= 2 and magic[0] == '#' and magic[1] == '!') return true;
    return false;
}

fn scanDir(
    alloc: std.mem.Allocator,
    dir_path: []const u8,
    name: []const u8,
    exec_overrides: []const []const u8,
    rel_prefix: []const u8,
) !*Node {
    const node = try alloc.create(Node);
    node.* = .{
        .name = try alloc.dupe(u8, name),
        .full_path = try alloc.dupe(u8, dir_path),
        .is_dir = true,
        .mode = 0o755,
        .mtime = @intCast(@max(@as(i64, 0), std.time.timestamp())),
    };

    var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var it = dir.iterate();
    while (try it.next()) |entry| {
        const child_path = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
        errdefer alloc.free(child_path);

        const child_rel = if (rel_prefix.len == 0)
            try alloc.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ rel_prefix, entry.name });
        defer alloc.free(child_rel);

        if (entry.kind == .directory) {
            const child = try scanDir(alloc, child_path, entry.name, exec_overrides, child_rel);
            alloc.free(child_path);
            try node.children.append(alloc, child);
        } else if (entry.kind == .file) {
            var mode: u16 = 0o644;
            // On Windows, POSIX exec bits don't exist, so auto-detect ELF / shebang
            // AND honor explicit --exec=<relpath> flags!
            if (isElfOrScript(child_path)) mode = 0o755;
            if (std.mem.endsWith(u8, entry.name, ".sh")) mode = 0o755;
            for (exec_overrides) |ov| {
                if (std.mem.eql(u8, ov, child_rel) or std.mem.eql(u8, ov, entry.name)) {
                    mode = 0o755;
                }
            }
            const child = try alloc.create(Node);
            child.* = .{
                .name = try alloc.dupe(u8, entry.name),
                .full_path = child_path,
                .is_dir = false,
                .mode = mode,
                .mtime = node.mtime,
            };
            try node.children.append(alloc, child);
        } else {
            alloc.free(child_path);
        }
    }

    std.mem.sort(*Node, node.children.items, {}, nodeLessThan);
    return node;
}

fn assignInodes(node: *Node, next_id: *u32) void {
    // Post-order: children get inode numbers before their parent directory
    for (node.children.items) |c| {
        assignInodes(c, next_id);
    }
    node.inode_num = next_id.*;
    next_id.* += 1;
}

fn writeFileDataBlocks(alloc: std.mem.Allocator, node: *Node, img: *std.ArrayList(u8)) !void {
    if (node.is_dir) {
        for (node.children.items) |c| {
            try writeFileDataBlocks(alloc, c, img);
        }
        return;
    }

    const raw = try std.fs.cwd().readFileAlloc(alloc, node.full_path, 256 * 1024 * 1024);
    defer alloc.free(raw);

    node.file_size = @intCast(raw.len);
    node.blocks_start = @intCast(img.items.len);

    var off: usize = 0;
    while (off < raw.len) {
        const take = @min(@as(usize, BLOCK_SIZE), raw.len - off);
        const chunk = raw[off .. off + take];
        const comp = try zlibCompress(alloc, chunk);
        defer alloc.free(comp);

        if (comp.len < chunk.len) {
            try img.appendSlice(alloc, comp);
            try node.block_sizes.append(alloc, @intCast(comp.len));
        } else {
            try img.appendSlice(alloc, chunk);
            try node.block_sizes.append(alloc, @as(u32, @intCast(chunk.len)) | DATA_UNCOMPRESSED_BIT);
        }
        off += take;
    }
}

fn writeInodesAndDirs(
    node: *Node,
    parent_inode: u32,
    inode_mw: *MetaWriter,
    dir_mw: *MetaWriter,
) !void {
    // Post-order: write all children first so their inode_ref is known!
    for (node.children.items) |c| {
        try writeInodesAndDirs(c, node.inode_num, inode_mw, dir_mw);
    }

    if (!node.is_dir) {
        node.inode_ref = inode_mw.currentRef();
        try inode_mw.writeInt(u16, INODE_REG);
        try inode_mw.writeInt(u16, node.mode);
        try inode_mw.writeInt(u16, 0); // uid_idx = 0 (root)
        try inode_mw.writeInt(u16, 0); // gid_idx = 0 (root)
        try inode_mw.writeInt(u32, node.mtime);
        try inode_mw.writeInt(u32, node.inode_num);
        try inode_mw.writeInt(u32, node.blocks_start);
        try inode_mw.writeInt(u32, NO_FRAGMENT);
        try inode_mw.writeInt(u32, 0); // frag offset
        try inode_mw.writeInt(u32, node.file_size);
        for (node.block_sizes.items) |bs| {
            try inode_mw.writeInt(u32, bs);
        }
        return;
    }

    // Directory: write directory table entries first
    const dir_ref = dir_mw.currentRef();
    var dir_bytes: usize = 0;
    var subdirs: u32 = 0;
    for (node.children.items) |c| {
        if (c.is_dir) subdirs += 1;
    }

    var idx: usize = 0;
    while (idx < node.children.items.len) {
        const first = node.children.items[idx];
        const grp_blk = first.inode_ref.block_offset;
        const base_ino = first.inode_num;

        var end = idx + 1;
        while (end < node.children.items.len and (end - idx) < 256) : (end += 1) {
            const c = node.children.items[end];
            if (c.inode_ref.block_offset != grp_blk) break;
            const delta: i64 = @as(i64, c.inode_num) - @as(i64, base_ino);
            if (delta < -32768 or delta > 32767) break;
        }

        const count: u32 = @intCast(end - idx);
        try dir_mw.writeInt(u32, count - 1);
        try dir_mw.writeInt(u32, grp_blk);
        try dir_mw.writeInt(u32, base_ino);
        dir_bytes += 12;

        for (node.children.items[idx..end]) |c| {
            const delta: i16 = @intCast(@as(i64, c.inode_num) - @as(i64, base_ino));
            try dir_mw.writeInt(u16, c.inode_ref.byte_offset);
            try dir_mw.writeInt(i16, delta);
            try dir_mw.writeInt(u16, if (c.is_dir) INODE_DIR else INODE_REG);
            try dir_mw.writeInt(u16, @intCast(c.name.len - 1));
            try dir_mw.writeBytes(c.name);
            dir_bytes += 8 + c.name.len;
        }
        idx = end;
    }

    // Write Basic Directory Inode
    node.inode_ref = inode_mw.currentRef();
    try inode_mw.writeInt(u16, INODE_DIR);
    try inode_mw.writeInt(u16, node.mode);
    try inode_mw.writeInt(u16, 0); // uid_idx
    try inode_mw.writeInt(u16, 0); // gid_idx
    try inode_mw.writeInt(u32, node.mtime);
    try inode_mw.writeInt(u32, node.inode_num);
    try inode_mw.writeInt(u32, dir_ref.block_offset);
    try inode_mw.writeInt(u32, 2 + subdirs); // nlink
    try inode_mw.writeInt(u16, @intCast(dir_bytes + 3)); // SquashFS dir size = entries + 3
    try inode_mw.writeInt(u16, dir_ref.byte_offset);
    try inode_mw.writeInt(u32, parent_inode);
}

pub fn main() !void {
    var gpa_impl: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa_impl.deinit();
    const alloc = gpa_impl.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    if (args.len < 3) {
        std.debug.print("Usage: mkopk <input_dir> <output.opk> [--exec=<name>]...\n", .{});
        std.process.exit(1);
    }

    const in_dir = args[1];
    const out_opk = args[2];
    var execs: std.ArrayList([]const u8) = .empty;
    defer execs.deinit(alloc);
    for (args[3..]) |a| {
        if (std.mem.startsWith(u8, a, "--exec=")) {
            try execs.append(alloc, a["--exec=".len..]);
        }
    }

    const root = try scanDir(alloc, in_dir, "", execs.items, "");
    defer {
        root.deinit(alloc);
        alloc.destroy(root);
    }

    var next_ino: u32 = 1;
    assignInodes(root, &next_ino);
    const total_inodes: u32 = next_ino - 1;

    var img: std.ArrayList(u8) = .empty;
    defer img.deinit(alloc);

    // Reserve 96-byte SquashFS v4.0 superblock
    try img.appendNTimes(alloc, 0, 96);

    // 1. Write compressed file data blocks
    try writeFileDataBlocks(alloc, root, &img);

    // 2. Build Inode & Directory metadata tables
    var inode_mw: MetaWriter = .{ .alloc = alloc };
    defer inode_mw.deinit();
    var dir_mw: MetaWriter = .{ .alloc = alloc };
    defer dir_mw.deinit();

    try writeInodesAndDirs(root, total_inodes + 1, &inode_mw, &dir_mw);
    try inode_mw.flushBlock();
    try dir_mw.flushBlock();

    const inode_table_start: u64 = img.items.len;
    try img.appendSlice(alloc, inode_mw.compressed.items);

    const dir_table_start: u64 = img.items.len;
    try img.appendSlice(alloc, dir_mw.compressed.items);

    // 3. Build ID Table (single root uid/gid = 0)
    var id_mw: MetaWriter = .{ .alloc = alloc };
    defer id_mw.deinit();
    try id_mw.writeInt(u32, 0);
    try id_mw.flushBlock();

    const id_block_pos: u64 = img.items.len;
    try img.appendSlice(alloc, id_mw.compressed.items);

    const id_table_start: u64 = img.items.len;
    var id_ptr_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &id_ptr_buf, id_block_pos, .little);
    try img.appendSlice(alloc, &id_ptr_buf);

    const bytes_used: u64 = img.items.len;

    // 4. Pad image to 4096-byte boundary (required by Linux SquashFS)
    const pad = (4096 - (img.items.len % 4096)) % 4096;
    if (pad > 0) try img.appendNTimes(alloc, 0, pad);

    // 5. Fill 96-byte SquashFS v4.0 Superblock
    const root_inode_ref: u64 = (@as(u64, root.inode_ref.block_offset) << 16) | @as(u64, root.inode_ref.byte_offset);
    const sb = img.items[0..96];
    std.mem.writeInt(u32, sb[0..4], SQUASHFS_MAGIC, .little);
    std.mem.writeInt(u32, sb[4..8], total_inodes, .little);
    std.mem.writeInt(u32, sb[8..12], root.mtime, .little);
    std.mem.writeInt(u32, sb[12..16], BLOCK_SIZE, .little);
    std.mem.writeInt(u32, sb[16..20], 0, .little); // fragments = 0
    std.mem.writeInt(u16, sb[20..22], COMP_GZIP, .little);
    std.mem.writeInt(u16, sb[22..24], BLOCK_LOG, .little);
    std.mem.writeInt(u16, sb[24..26], FLAG_NO_FRAGMENTS | FLAG_NO_XATTRS, .little);
    std.mem.writeInt(u16, sb[26..28], 1, .little); // no_ids = 1
    std.mem.writeInt(u16, sb[28..30], 4, .little); // s_major = 4
    std.mem.writeInt(u16, sb[30..32], 0, .little); // s_minor = 0
    std.mem.writeInt(u64, sb[32..40], root_inode_ref, .little);
    std.mem.writeInt(u64, sb[40..48], bytes_used, .little);
    std.mem.writeInt(u64, sb[48..56], id_table_start, .little);
    std.mem.writeInt(u64, sb[56..64], INVALID_BLK, .little); // xattr_id_table_start
    std.mem.writeInt(u64, sb[64..72], inode_table_start, .little);
    std.mem.writeInt(u64, sb[72..80], dir_table_start, .little);
    std.mem.writeInt(u64, sb[80..88], INVALID_BLK, .little); // fragment_table_start
    std.mem.writeInt(u64, sb[88..96], INVALID_BLK, .little); // lookup_table_start

    if (std.fs.path.dirname(out_opk)) |d| {
        std.fs.cwd().makePath(d) catch {};
    }
    try std.fs.cwd().writeFile(.{ .sub_path = out_opk, .data = img.items });

    var md5_digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(img.items, &md5_digest, .{});
    std.debug.print(
        "mkopk: {s} ({d} bytes, {d} inodes, gzip/zlib SquashFS 4.0, MD5={s})\n",
        .{ out_opk, img.items.len, total_inodes, std.fmt.bytesToHex(md5_digest, .lower) },
    );
}
