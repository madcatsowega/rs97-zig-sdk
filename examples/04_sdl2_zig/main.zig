//! Example 04: Zig App Dynamically Linked Against RetroFW 2.3+ SDL2 + uClibc-ng
//!
//! Demonstrates full Zig -> RetroFW 2.3+ system `libSDL2-2.0.so.0` + `libc.so.0` linking
//! via our Windows-safe sysroot!
//!   - Pass `--smoke` for headless verification (checks SDL2 version + available video drivers)
//!   - Run normally (or as `sdl2-zig-demo.opk`) for an interactive SDL2 2D bouncing demo!
const std = @import("std");
const rs97 = @import("rs97");

const SDL_version = extern struct { major: u8, minor: u8, patch: u8 };
const SDL_Rect = extern struct { x: c_int, y: c_int, w: c_int, h: c_int };
const SDL_Window = opaque {};
const SDL_Renderer = opaque {};
const SDL_Keysym = extern struct { scancode: u32, sym: i32, mod: u16, unused: u32 };
const SDL_KeyboardEvent = extern struct { type: u32, timestamp: u32, windowID: u32, state: u8, repeat: u8, pad2: u8, pad3: u8, keysym: SDL_Keysym };
const SDL_Event = extern union { type: u32, key: SDL_KeyboardEvent, padding: [56]u8 };

const SDL_INIT_VIDEO: u32 = 0x00000020;
const SDL_WINDOW_SHOWN: u32 = 0x00000004;
const SDL_RENDERER_ACCELERATED: u32 = 0x00000002;
const SDL_QUIT: u32 = 0x100;
const SDL_KEYDOWN: u32 = 0x300;

extern fn SDL_GetVersion(ver: *SDL_version) void;
extern fn SDL_GetNumVideoDrivers() c_int;
extern fn SDL_GetVideoDriver(index: c_int) ?[*:0]const u8;
extern fn SDL_Init(flags: u32) c_int;
extern fn SDL_Quit() void;
extern fn SDL_CreateWindow(title: [*:0]const u8, x: c_int, y: c_int, w: c_int, h: c_int, flags: u32) ?*SDL_Window;
extern fn SDL_DestroyWindow(win: *SDL_Window) void;
extern fn SDL_CreateRenderer(win: *SDL_Window, index: c_int, flags: u32) ?*SDL_Renderer;
extern fn SDL_DestroyRenderer(ren: *SDL_Renderer) void;
extern fn SDL_SetRenderDrawColor(ren: *SDL_Renderer, r: u8, g: u8, b: u8, a: u8) c_int;
extern fn SDL_RenderClear(ren: *SDL_Renderer) c_int;
extern fn SDL_RenderFillRect(ren: *SDL_Renderer, rect: *const SDL_Rect) c_int;
extern fn SDL_RenderPresent(ren: *SDL_Renderer) void;
extern fn SDL_PollEvent(event: *SDL_Event) c_int;
extern fn SDL_Delay(ms: u32) void;
extern fn printf(fmt: [*:0]const u8, ...) c_int;
extern fn strcmp(a: [*:0]const u8, b: [*:0]const u8) c_int;

export fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    rs97.mxu.enable();

    var v: SDL_version = undefined;
    SDL_GetVersion(&v);

    var smoke = false;
    var i: usize = 1;
    while (i < @as(usize, @intCast(argc))) : (i += 1) {
        if (strcmp(argv[i], "--smoke") == 0) smoke = true;
    }

    if (smoke) {
        const ndrv = SDL_GetNumVideoDrivers();
        const drv0 = if (ndrv > 0) (SDL_GetVideoDriver(0) orelse "none") else "none";
        const q8 = rs97.mxu.mulRgb8(0x0080C0FF, 0x00808080, 0xFF000000);
        _ = printf(
            "RS97-EXAMPLE-04 PASS SDL2=%d.%d.%d drv0=%s q8=0x%08X\n",
            @as(c_int, v.major),
            @as(c_int, v.minor),
            @as(c_int, v.patch),
            drv0,
            q8,
        );
        return if (q8 == 0xFF40607F) 0 else 1;
    }

    if (SDL_Init(SDL_INIT_VIDEO) != 0) return 1;
    defer SDL_Quit();

    const win = SDL_CreateWindow("RS97 Zig SDL2", 0, 0, 320, 480, SDL_WINDOW_SHOWN) orelse return 2;
    defer SDL_DestroyWindow(win);

    const ren = SDL_CreateRenderer(win, -1, SDL_RENDERER_ACCELERATED) orelse
        SDL_CreateRenderer(win, -1, 0) orelse return 3;
    defer SDL_DestroyRenderer(ren);

    var bx: c_int = 120;
    var by: c_int = 180;
    var vx: c_int = 3;
    var vy: c_int = 4;
    var running = true;

    while (running) {
        var ev: SDL_Event = undefined;
        while (SDL_PollEvent(&ev) != 0) {
            if (ev.type == SDL_QUIT) running = false;
            if (ev.type == SDL_KEYDOWN) {
                const sym = ev.key.keysym.sym;
                if (sym == rs97.input.Sdl2Key.START or sym == rs97.input.Sdl2Key.SELECT) {
                    running = false;
                } else if (sym == rs97.input.Sdl2Key.A) {
                    vx = -vx;
                }
            }
        }

        bx += vx;
        by += vy;
        if (bx < 0 or bx > 260) vx = -vx;
        if (by < 0 or by > 420) vy = -vy;

        _ = SDL_SetRenderDrawColor(ren, 12, 20, 36, 255);
        _ = SDL_RenderClear(ren);

        const box: SDL_Rect = .{ .x = bx, .y = by, .w = 60, .h = 60 };
        _ = SDL_SetRenderDrawColor(ren, 240, 170, 50, 255);
        _ = SDL_RenderFillRect(ren, &box);

        SDL_RenderPresent(ren);
        SDL_Delay(16);
    }
    return 0;
}
