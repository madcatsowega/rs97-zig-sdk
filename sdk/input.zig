//! RS-97 Plus handheld button mappings (verified against RetroFW Kernel+ jz_gpio_keys.c)
//! plus a zero-dependency Linux evdev reader (/dev/input/event0).
const std = @import("std");
const builtin = @import("builtin");

/// Logical RS-97 Plus buttons.
pub const Button = enum(u4) {
    up = 0,
    down = 1,
    left = 2,
    right = 3,
    a = 4,
    b = 5,
    x = 6,
    y = 7,
    l = 8,
    r = 9,
    start = 10,
    select = 11,
    power = 12,
};

pub const ButtonMask = u16;

pub inline fn bit(b: Button) ButtonMask {
    return @as(ButtonMask, 1) << @intFromEnum(b);
}

/// Linux input-event-codes.h keycodes emitted by RS-97 Plus kernel keypad driver.
pub const EvdevKey = struct {
    pub const UP: u16 = 103;        // KEY_UP
    pub const DOWN: u16 = 108;      // KEY_DOWN
    pub const LEFT: u16 = 105;      // KEY_LEFT
    pub const RIGHT: u16 = 106;     // KEY_RIGHT
    pub const A: u16 = 29;          // KEY_LEFTCTRL
    pub const B: u16 = 56;          // KEY_LEFTALT
    pub const X: u16 = 57;          // KEY_SPACE
    pub const Y: u16 = 42;          // KEY_LEFTSHIFT
    pub const L: u16 = 15;          // KEY_TAB
    pub const R: u16 = 14;          // KEY_BACKSPACE
    pub const START: u16 = 28;      // KEY_ENTER
    pub const SELECT: u16 = 1;      // KEY_ESC
    pub const POWER: u16 = 116;     // KEY_POWER / KEY_END (107)
    pub const END: u16 = 107;
};

/// Matching SDL2 SDL_Keycode values on RetroFW 2.3+ (for SDL2 apps).
pub const Sdl2Key = struct {
    pub const UP: i32 = 0x40000052;     // SDLK_UP
    pub const DOWN: i32 = 0x40000051;   // SDLK_DOWN
    pub const LEFT: i32 = 0x40000050;   // SDLK_LEFT
    pub const RIGHT: i32 = 0x4000004F;  // SDLK_RIGHT
    pub const A: i32 = 0x400000E0;      // SDLK_LCTRL
    pub const B: i32 = 0x400000E2;      // SDLK_LALT
    pub const X: i32 = 0x00000020;      // SDLK_SPACE
    pub const Y: i32 = 0x400000E1;      // SDLK_LSHIFT
    pub const L: i32 = 0x00000009;      // SDLK_TAB
    pub const R: i32 = 0x00000008;      // SDLK_BACKSPACE
    pub const START: i32 = 0x0000000D;  // SDLK_RETURN
    pub const SELECT: i32 = 0x0000001B; // SDLK_ESCAPE
};

pub fn evdevCodeToButton(code: u16) ?Button {
    return switch (code) {
        EvdevKey.UP => .up,
        EvdevKey.DOWN => .down,
        EvdevKey.LEFT => .left,
        EvdevKey.RIGHT => .right,
        EvdevKey.A => .a,
        EvdevKey.B => .b,
        EvdevKey.X => .x,
        EvdevKey.Y => .y,
        EvdevKey.L => .l,
        EvdevKey.R => .r,
        EvdevKey.START => .start,
        EvdevKey.SELECT => .select,
        EvdevKey.POWER, EvdevKey.END => .power,
        else => null,
    };
}

/// Linux 32-bit `struct input_event` (16 bytes on MIPS32 O32 Linux 2.6.31).
pub const LinuxInputEvent32 = extern struct {
    tv_sec: i32,
    tv_usec: i32,
    type: u16,
    code: u16,
    value: i32,
};

const EV_KEY: u16 = 0x01;

/// Non-blocking Linux evdev reader for direct-hardware (non-SDL) RS-97 Plus apps.
pub const EvdevInput = struct {
    fd: if (builtin.os.tag == .linux) std.posix.fd_t else void,
    held: ButtonMask = 0,
    prev: ButtonMask = 0,

    pub fn open(device_path: []const u8) !EvdevInput {
        if (builtin.os.tag != .linux) {
            return .{ .fd = {} };
        }
        const fd = try std.posix.open(device_path, .{
            .ACCMODE = .RDONLY,
            .NONBLOCK = true,
        }, 0);
        return .{ .fd = fd };
    }

    pub fn openDefault() !EvdevInput {
        return open("/dev/input/event0") catch open("/dev/input/event1");
    }

    pub fn close(self: *EvdevInput) void {
        if (builtin.os.tag == .linux) {
            std.posix.close(self.fd);
        }
    }

    /// Drain all pending evdev events and update held / edge state.
    pub fn poll(self: *EvdevInput) void {
        self.prev = self.held;
        if (builtin.os.tag != .linux) return;

        var ev_buf: [16]LinuxInputEvent32 = undefined;
        const raw = std.mem.sliceAsBytes(&ev_buf);
        while (true) {
            const n = std.posix.read(self.fd, raw) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (n < @sizeOf(LinuxInputEvent32)) break;
            const count = n / @sizeOf(LinuxInputEvent32);
            for (ev_buf[0..count]) |ev| {
                if (ev.type != EV_KEY) continue;
                if (evdevCodeToButton(ev.code)) |btn| {
                    if (ev.value != 0) {
                        self.held |= bit(btn);
                    } else {
                        self.held &= ~bit(btn);
                    }
                }
            }
        }
    }

    pub inline fn isDown(self: *const EvdevInput, b: Button) bool {
        return (self.held & bit(b)) != 0;
    }

    pub inline fn justPressed(self: *const EvdevInput, b: Button) bool {
        const m = bit(b);
        return (self.held & m) != 0 and (self.prev & m) == 0;
    }

    pub inline fn justReleased(self: *const EvdevInput, b: Button) bool {
        const m = bit(b);
        return (self.held & m) == 0 and (self.prev & m) != 0;
    }
};

test "button mapping round-trip" {
    try std.testing.expectEqual(Button.a, evdevCodeToButton(EvdevKey.A).?);
    try std.testing.expectEqual(Button.start, evdevCodeToButton(EvdevKey.START).?);
    try std.testing.expectEqual(Button.select, evdevCodeToButton(EvdevKey.SELECT).?);
    try std.testing.expectEqual(@as(?Button, null), evdevCodeToButton(999));
}
