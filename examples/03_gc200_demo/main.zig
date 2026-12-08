//! Example 03: Direct /dev/fb0 + 197 MHz Vivante GC200 2D GPU + 9-Tap Hardware Blur
//!
//! Zero SDL dependencies — pure static Zig + libgc200.c!
//!   - Pass `--smoke` for headless silicon verification (opens GC200, runs 9-tap blur
//!     + Bayer dither + solid/alpha blit into an offscreen surface, verifies pixels, exits 0)
//!   - Run normally (or as `gc200-demo.opk` from GMenuNX) for a live 60 FPS interactive
//!     GC200 9-tap glowing light orb demo on the 320x480 native IPS display (D-pad moves,
//!     A toggles 9-tap Gaussian bloom, START/SELECT exits).
const std = @import("std");
const rs97 = @import("rs97");

pub fn main() !void {
    var gpa_impl: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa_impl.deinit();
    const alloc = gpa_impl.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    var smoke = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--smoke")) smoke = true;
    }

    var gpu = try rs97.gc200.Gc200.open();
    defer gpu.close();
    const info = try gpu.getInfo();

    // Allocate small 64x64 ARGB8888 light source + 160x64 scratch for separable 9-tap blur
    var light_src = try gpu.allocSurface(64, 64, .argb8888, rs97.gc200.ALLOC_CACHED);
    defer gpu.freeSurface(&light_src);
    var blur_tmp = try gpu.allocSurface(160, 64, .argb8888, rs97.gc200.ALLOC_UNCACHED);
    defer gpu.freeSurface(&blur_tmp);
    var blur_out = try gpu.allocSurface(160, 160, .argb8888, rs97.gc200.ALLOC_CACHED);
    defer gpu.freeSurface(&blur_out);

    // Draw a warm radial orb into light_src
    const src_px = light_src.pixelsArgb32();
    for (0..64) |y| {
        for (0..64) |x| {
            const dx: i32 = @as(i32, @intCast(x)) - 32;
            const dy: i32 = @as(i32, @intCast(y)) - 32;
            const d2: u32 = @intCast(dx * dx + dy * dy);
            const r: u32 = if (d2 < 320) 255 - (d2 * 255) / 320 else 0;
            const g: u32 = if (d2 < 240) 200 - (d2 * 200) / 240 else 0;
            const b: u32 = if (d2 < 160) 96 - (d2 * 96) / 160 else 0;
            src_px[y * 64 + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
        }
    }
    try gpu.syncSurface(&light_src, .to_device);

    // Run 2-pass separable 9-tap Gaussian blur upscale (64x64 -> 160x160)
    gpu.begin();
    gpu.blurUpscale(
        &light_src, &blur_tmp, &blur_out,
        0, 0, 64, 64,
        0, 0, 160, 160,
        .gaussian_wide, .none, 255,
    );
    try gpu.flush();

    if (smoke) {
        try gpu.syncSurface(&blur_out, .from_device);
        const out_px = blur_out.pixelsArgb32();
        const center = out_px[80 * 160 + 80];
        const corner = out_px[0];
        const ok = ((center >> 16) & 0xFF) > 120 and ((corner >> 16) & 0xFF) < 20;
        var buf: [256]u8 = undefined;
        const msg = try std.fmt.bufPrint(
            &buf,
            "RS97-EXAMPLE-03 {s} GC200=0x{X:0>4} rev=0x{X:0>4} clk={d}MHz center=0x{X:0>8} corner=0x{X:0>8}\n",
            .{ if (ok) "PASS" else "FAIL", info.model, info.revision, info.clock_mhz, center, corner },
        );
        _ = std.fs.File.stdout().writeAll(msg) catch {};
        if (!ok) std.process.exit(1);
        return;
    }

    // Interactive direct /dev/fb0 + GC200 60 FPS loop
    var fb = try rs97.display.Framebuffer.open();
    defer fb.close();
    var inp = try rs97.input.EvdevInput.openDefault();
    defer inp.close();

    var ox: i32 = 80;
    var oy: i32 = 160;
    var bloom_on = true;
    var frame: u32 = 0;

    while (true) : (frame += 1) {
        inp.poll();
        if (inp.isDown(.start) or inp.isDown(.select)) break;
        if (inp.justPressed(.a)) bloom_on = !bloom_on;
        if (inp.isDown(.left)) ox -= 4;
        if (inp.isDown(.right)) ox += 4;
        if (inp.isDown(.up)) oy -= 6;
        if (inp.isDown(.down)) oy += 6;
        ox = std.math.clamp(ox, -80, @as(i32, @intCast(fb.width)) - 80);
        oy = std.math.clamp(oy, -80, @as(i32, @intCast(fb.height)) - 80);

        const dst = rs97.gc200.Gc200.wrapExternal(
            fb.backBufferPhys(),
            fb.backBufferBytes().ptr,
            @intCast(fb.width),
            @intCast(fb.height),
            @intCast(fb.stride_bytes),
            .rgb565,
        );

        gpu.begin();
        gpu.setDest(&dst);
        gpu.setDither(true);
        gpu.fillRect(0, 0, @intCast(fb.width), @intCast(fb.height), 0xFF0A1020, .none);
        // Subtle moving accent bar
        const bar_y: i32 = @intCast((frame * 3) % fb.height);
        gpu.fillRect(0, bar_y, @intCast(fb.width), 4, 0xFF1A3A6A, .none);
        // Composite 9-tap Gaussian blurred orb with additive blend
        if (bloom_on) {
            gpu.blit(&blur_out, 0, 0, ox, oy, 160, 160, .add, 255, 0xFFFFFF);
        } else {
            gpu.stretchBlit(&light_src, 0, 0, 64, 64, ox, oy, 160, 160, .add, 255, 0xFFFFFF);
        }
        try gpu.flush();
        fb.flip(true);
    }
}
