//! Pure-Zig Safe RS-97 Plus FTP + Telnet Deployer & Silicon Self-Tester
//!
//! Runs natively on Windows, Linux, and macOS with ZERO Python/curl/nc dependencies!
//! Enforces ALL RS-97 Plus deployment safety rules:
//!   - Default USB IP: 169.254.1.1 (FTP port 21, Telnet port 23, user `root`, empty password)
//!   - Pre-flight `losetup -a` check: NEVER overwrites an actively mounted .opk on /dev/loop1
//!   - Optional `--unmount` cleans up a stale `/mnt` loop-mount ONLY when no app is running
//!   - Computes local MD5 and verifies remote `sync && md5sum` matches 100%
//!   - `--run` mode uploads a standalone test binary to `/tmp/`, executes it, prints output
//!     and `RC=...`, and deletes `/tmp/<bin>` cleanly afterward
//!
//! Usage:
//!   deploy opk  <local.opk> <remote_dir> [--host=169.254.1.1] [--unmount]
//!   deploy run  <local_bin> [--host=169.254.1.1] [--args="..."]
//!   deploy stat [--host=169.254.1.1]
const std = @import("std");

const TelnetClient = struct {
    stream: std.net.Stream,
    alloc: std.mem.Allocator,

    fn connect(alloc: std.mem.Allocator, host: []const u8, port: u16) !TelnetClient {
        const addr = try std.net.Address.parseIp4(host, port);
        const stream = try std.net.tcpConnectToAddress(addr);
        var client: TelnetClient = .{ .stream = stream, .alloc = alloc };

        // Login as root (empty password on RetroFW)
        _ = try client.readUntil("login:", 5000);
        try client.sendRaw("root\n");
        _ = try client.readUntil("# ", 5000);
        return client;
    }

    fn close(self: *TelnetClient) void {
        self.stream.close();
    }

    fn sendRaw(self: *TelnetClient, data: []const u8) !void {
        try self.stream.writeAll(data);
    }

    fn readUntil(self: *TelnetClient, needle: []const u8, timeout_ms: u32) ![]u8 {
        var acc: std.ArrayList(u8) = .empty;
        errdefer acc.deinit(self.alloc);
        const deadline = std.time.milliTimestamp() + @as(i64, timeout_ms);
        var tmp: [1024]u8 = undefined;

        while (std.time.milliTimestamp() < deadline) {
            const n = self.stream.read(&tmp) catch |err| switch (err) {
                error.WouldBlock => {
                    std.Thread.sleep(10 * std.time.ns_per_ms);
                    continue;
                },
                else => return err,
            };
            if (n == 0) break;
            // Strip telnet IAC 3-byte sequences (0xFF, cmd, opt)
            var i: usize = 0;
            while (i < n) {
                if (tmp[i] == 0xFF and i + 2 < n) {
                    i += 3;
                    continue;
                }
                try acc.append(self.alloc, tmp[i]);
                i += 1;
            }
            if (std.mem.indexOf(u8, acc.items, needle) != null) {
                return try acc.toOwnedSlice(self.alloc);
            }
        }
        return try acc.toOwnedSlice(self.alloc);
    }

    /// Execute a command using a split printf sentinel so command echo never matches early!
    fn exec(self: *TelnetClient, cmd: []const u8, timeout_ms: u32) ![]u8 {
        const full = try std.fmt.allocPrint(
            self.alloc,
            "{s}; printf '__RS97_%s__\\n' 'DONE'\n",
            .{cmd},
        );
        defer self.alloc.free(full);
        try self.sendRaw(full);
        const raw = try self.readUntil("__RS97_DONE__", timeout_ms);
        defer self.alloc.free(raw);

        // Trim leading echoed command line and trailing sentinel
        var start: usize = 0;
        if (std.mem.indexOfScalar(u8, raw, '\n')) |nl| {
            start = nl + 1;
        }
        const end = std.mem.indexOf(u8, raw[start..], "__RS97_DONE__") orelse (raw.len - start);
        return try self.alloc.dupe(u8, std.mem.trim(u8, raw[start .. start + end], "\r\n"));
    }
};

fn ftpReadLine(stream: std.net.Stream, buf: []u8) ![]const u8 {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try stream.read(buf[total .. total + 1]);
        if (n == 0) break;
        total += 1;
        if (total >= 2 and buf[total - 2] == '\r' and buf[total - 1] == '\n') break;
    }
    return buf[0..total];
}

fn ftpExpect(stream: std.net.Stream, expected_prefix: []const u8) ![]u8 {
    var line_buf: [512]u8 = undefined;
    while (true) {
        const line = try ftpReadLine(stream, &line_buf);
        if (line.len < 4) return error.FtpProtocolError;
        // Skip multiline continuations ("220-...")
        if (line[3] == '-') continue;
        if (!std.mem.startsWith(u8, line, expected_prefix)) {
            std.debug.print("FTP unexpected reply (expected {s}): {s}", .{ expected_prefix, line });
            return error.FtpCommandFailed;
        }
        // Return static-ish slice copy? Caller doesn't need heap except PASV
        return line_buf[0..line.len];
    }
}

fn ftpUpload(alloc: std.mem.Allocator, host: []const u8, local_bytes: []const u8, remote_path: []const u8) !void {
    const addr = try std.net.Address.parseIp4(host, 21);
    const ctrl = try std.net.tcpConnectToAddress(addr);
    defer ctrl.close();

    var resp_buf: [512]u8 = undefined;
    // 220 Welcome
    _ = try ftpReadLine(ctrl, &resp_buf);

    try ctrl.writeAll("USER root\r\n");
    const user_line = try ftpReadLine(ctrl, &resp_buf);
    if (std.mem.startsWith(u8, user_line, "331")) {
        try ctrl.writeAll("PASS \r\n");
        const pass_line = try ftpReadLine(ctrl, &resp_buf);
        if (!std.mem.startsWith(u8, pass_line, "230")) return error.FtpAuthFailed;
    } else if (!std.mem.startsWith(u8, user_line, "230")) {
        return error.FtpAuthFailed;
    }

    try ctrl.writeAll("TYPE I\r\n");
    const type_line = try ftpReadLine(ctrl, &resp_buf);
    if (!std.mem.startsWith(u8, type_line, "200")) return error.FtpTypeFailed;

    try ctrl.writeAll("PASV\r\n");
    const pasv_line = try ftpReadLine(ctrl, &resp_buf);
    if (!std.mem.startsWith(u8, pasv_line, "227")) return error.FtpPasvFailed;

    // Parse PASV "(h1,h2,h3,h4,p1,p2)"
    const lparen = std.mem.indexOfScalar(u8, pasv_line, '(') orelse return error.FtpPasvParse;
    const rparen = std.mem.indexOfScalar(u8, pasv_line[lparen..], ')') orelse return error.FtpPasvParse;
    var nums: [6]u8 = undefined;
    var it = std.mem.splitScalar(u8, pasv_line[lparen + 1 .. lparen + rparen], ',');
    for (&nums) |*dst| {
        const tok = it.next() orelse return error.FtpPasvParse;
        dst.* = try std.fmt.parseInt(u8, std.mem.trim(u8, tok, " \r\n"), 10);
    }
    const data_port: u16 = (@as(u16, nums[4]) << 8) | @as(u16, nums[5]);
    const data_addr = std.net.Address.initIp4(.{ nums[0], nums[1], nums[2], nums[3] }, data_port);

    const stor_cmd = try std.fmt.allocPrint(alloc, "STOR {s}\r\n", .{remote_path});
    defer alloc.free(stor_cmd);
    try ctrl.writeAll(stor_cmd);

    const data_stream = try std.net.tcpConnectToAddress(data_addr);
    const stor_line = try ftpReadLine(ctrl, &resp_buf);
    if (!std.mem.startsWith(u8, stor_line, "150") and !std.mem.startsWith(u8, stor_line, "125")) {
        data_stream.close();
        std.debug.print("FTP STOR failed: {s}", .{stor_line});
        return error.FtpStorFailed;
    }

    try data_stream.writeAll(local_bytes);
    data_stream.close();

    const done_line = try ftpReadLine(ctrl, &resp_buf);
    if (!std.mem.startsWith(u8, done_line, "226") and !std.mem.startsWith(u8, done_line, "250")) {
        std.debug.print("FTP transfer completion failed: {s}", .{done_line});
        return error.FtpTransferFailed;
    }
    try ctrl.writeAll("QUIT\r\n");
}

pub fn main() !void {
    var gpa_impl: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa_impl.deinit();
    const alloc = gpa_impl.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    if (args.len < 2) {
        std.debug.print(
            \\RS-97 Plus Safe Deployer (FTP + Telnet)
            \\Usage:
            \\  deploy opk  <local.opk> <remote_dir> [--host=169.254.1.1] [--unmount]
            \\  deploy run  <local_bin> [--host=169.254.1.1] [--args="..."]
            \\  deploy stat [--host=169.254.1.1]
            \\
        , .{});
        std.process.exit(1);
    }

    const cmd = args[1];
    var host: []const u8 = "169.254.1.1";
    var allow_unmount = false;
    var run_args: []const u8 = "";

    for (args[2..]) |a| {
        if (std.mem.startsWith(u8, a, "--host=")) {
            host = a["--host=".len..];
        } else if (std.mem.eql(u8, a, "--unmount")) {
            allow_unmount = true;
        } else if (std.mem.startsWith(u8, a, "--args=")) {
            run_args = a["--args=".len..];
        }
    }

    if (std.mem.eql(u8, cmd, "stat")) {
        var tn = try TelnetClient.connect(alloc, host, 23);
        defer tn.close();
        const out = try tn.exec(
            "echo '=== CLOCK ==='; cat /proc/jz/clock 2>/dev/null; echo '=== LSMOD ==='; lsmod; echo '=== LOSETUP ==='; losetup -a; echo '=== AUX ==='; cat /proc/jz_aux_stat 2>/dev/null; echo '=== GC200 ==='; cat /proc/gc200_stat 2>/dev/null",
            5000,
        );
        defer alloc.free(out);
        std.debug.print("{s}\n", .{out});
        return;
    }

    if (std.mem.eql(u8, cmd, "run")) {
        if (args.len < 3) return error.MissingBinaryPath;
        const local_path = args[2];
        const base = std.fs.path.basename(local_path);
        const remote_path = try std.fmt.allocPrint(alloc, "/tmp/{s}", .{base});
        defer alloc.free(remote_path);

        const data = try std.fs.cwd().readFileAlloc(alloc, local_path, 64 * 1024 * 1024);
        defer alloc.free(data);

        std.debug.print("Uploading {s} ({d} B) -> {s}:{s}...\n", .{ local_path, data.len, host, remote_path });
        try ftpUpload(alloc, host, data, remote_path);

        var tn = try TelnetClient.connect(alloc, host, 23);
        defer tn.close();

        const run_cmd = try std.fmt.allocPrint(
            alloc,
            "chmod +x {s} && {s} {s}; RC=$?; echo RC=$RC; rm -f {s}",
            .{ remote_path, remote_path, run_args, remote_path },
        );
        defer alloc.free(run_cmd);

        const out = try tn.exec(run_cmd, 30000);
        defer alloc.free(out);
        std.debug.print("{s}\n", .{out});
        if (std.mem.indexOf(u8, out, "RC=0") == null) {
            std.process.exit(1);
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "opk")) {
        if (args.len < 4) return error.MissingOpkArgs;
        const local_opk = args[2];
        const remote_dir = std.mem.trimRight(u8, args[3], "/");
        const base = std.fs.path.basename(local_opk);
        const remote_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ remote_dir, base });
        defer alloc.free(remote_path);

        const data = try std.fs.cwd().readFileAlloc(alloc, local_opk, 256 * 1024 * 1024);
        defer alloc.free(data);

        var md5_digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &md5_digest, .{});
        const local_md5 = std.fmt.bytesToHex(md5_digest, .lower);

        var tn = try TelnetClient.connect(alloc, host, 23);
        defer tn.close();

        // STRICT SAFETY CHECK: NEVER overwrite a loop-mounted .opk!
        const loop_out = try tn.exec("losetup -a", 5000);
        defer alloc.free(loop_out);
        if (std.mem.indexOf(u8, loop_out, base) != null) {
            if (!allow_unmount) {
                std.debug.print(
                    "SAFETY BLOCK: {s} is currently loop-mounted on device!\n{s}\nExit the app and pass --unmount to safely detach /dev/loop1.\n",
                    .{ base, loop_out },
                );
                std.process.exit(2);
            }
            std.debug.print("Detaching stale loop-mount on /mnt...\n", .{});
            const um_out = try tn.exec("umount /mnt 2>&1; losetup -d /dev/loop1 2>&1; losetup -a", 5000);
            defer alloc.free(um_out);
            if (std.mem.indexOf(u8, um_out, base) != null) {
                std.debug.print("SAFETY BLOCK: Could not unmount {s} (app still running?)\n{s}\n", .{ base, um_out });
                std.process.exit(2);
            }
        }

        std.debug.print("Uploading {s} ({d} B) -> {s}:{s}...\n", .{ local_opk, data.len, host, remote_path });
        try ftpUpload(alloc, host, data, remote_path);

        const verify_cmd = try std.fmt.allocPrint(alloc, "sync && md5sum {s}", .{remote_path});
        defer alloc.free(verify_cmd);
        const md5_out = try tn.exec(verify_cmd, 15000);
        defer alloc.free(md5_out);

        if (std.mem.indexOf(u8, md5_out, &local_md5) == null) {
            std.debug.print("MD5 MISMATCH! local={s} remote={s}\n", .{ local_md5, md5_out });
            std.process.exit(3);
        }
        std.debug.print("DEPLOY OK: {s} (MD5={s})\n", .{ remote_path, local_md5 });
        return;
    }

    std.debug.print("Unknown subcommand: {s}\n", .{cmd});
    std.process.exit(1);
}
