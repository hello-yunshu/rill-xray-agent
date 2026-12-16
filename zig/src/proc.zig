//! Bounded, allowlisted external-process execution (no shell, no PATH search).
//!
//! The former Python entrypoints used `subprocess.run(list, ...)`; this is the
//! native equivalent for the two fixed programs the root components need:
//!
//!   * `xray run -test -config <candidate>`  (candidate pre-validation)
//!   * `/bin/systemctl {restart,is-active}`  (live convergence)
//!
//! Contract:
//!   * argv is an explicit vector of already-validated absolute paths and
//!     fixed arguments -- never a string handed to a shell;
//!   * the child environment is replaced with a fixed `PATH` (the reference
//!     implementation passed `env={"PATH": ...}`), so a hostile service
//!     environment can never influence the probe;
//!   * stdout/stderr are captured into one bounded buffer and only their
//!     SHA-256 is ever persisted by callers;
//!   * a wall-clock deadline kills the child (SIGKILL) and reports 124, while
//!     a spawn failure reports 127 -- the same codes the reference used.
const std = @import("std");
const linux = std.os.linux;
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;

/// Fixed environment for every probe: same PATH the Python reference used.
pub const FIXED_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

pub const Result = struct {
    code: i32,
    output: []u8,
};

pub const DEFAULT_TIMEOUT_MS: u64 = 30_000;
pub const DEFAULT_MAX_OUTPUT: usize = 1024 * 1024;

fn waitStatusToCode(status: u32) i32 {
    if (linux.W.IFEXITED(status)) return @intCast(linux.W.EXITSTATUS(status));
    if (linux.W.IFSIGNALED(status)) return 128 + @as(i32, @intCast(@intFromEnum(linux.W.TERMSIG(status))));
    return 1;
}

/// Run `argv` with a fixed PATH. Returns the exit code and the merged output.
pub fn run(alloc: Allocator, argv: []const []const u8, timeout_ms: u64, max_output: usize) !Result {
    if (argv.len == 0) return error.InvalidArgument;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    if (argv[0].len == 0 or argv[0][0] != '/') return error.InvalidArgument;
    const zargv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| {
        const z = try a.allocSentinel(u8, arg.len, 0);
        @memcpy(z[0..arg.len], arg);
        zargv[i] = z.ptr;
    }
    const zpath = try a.allocSentinel(u8, argv[0].len, 0);
    @memcpy(zpath[0..argv[0].len], argv[0]);
    const path_pair = blk: {
        const raw = try std.fmt.allocPrint(a, "PATH={s}", .{FIXED_PATH});
        const z = try a.allocSentinel(u8, raw.len, 0);
        @memcpy(z[0..raw.len], raw);
        break :blk z;
    };
    const zenvp = try a.allocSentinel(?[*:0]const u8, 1, null);
    zenvp[0] = path_pair.ptr;

    var fds: [2]linux.fd_t = undefined;
    const pipe_rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
    if (linux.errno(pipe_rc) != .SUCCESS) return error.SpawnFailed;

    const pid_rc = linux.syscall2(.clone, @intFromEnum(linux.SIG.CHLD), 0);
    const pid: linux.pid_t = @intCast(pid_rc);
    switch (linux.errno(pid_rc)) {
        .SUCCESS => {},
        else => {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            return error.SpawnFailed;
        },
    }
    if (pid == 0) {
        // Child: never returns. A failed exec is reported as 127.
        _ = linux.close(fds[0]);
        _ = linux.dup2(fds[1], 1);
        _ = linux.dup2(fds[1], 2);
        if (fds[1] > 2) _ = linux.close(fds[1]);
        _ = linux.execve(zpath.ptr, zargv.ptr, zenvp.ptr);
        linux.exit(127);
    }

    _ = linux.close(fds[1]);
    const read_fd = fds[0];
    defer _ = linux.close(read_fd);
    // Non-blocking read so the deadline covers a silent child too.
    const flags_rc = linux.fcntl(read_fd, linux.F.GETFL, 0);
    if (linux.errno(flags_rc) == .SUCCESS) {
        const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
        _ = linux.fcntl(read_fd, linux.F.SETFL, flags_rc | nonblock);
    }

    var out = std.array_list.Managed(u8).init(a);
    var status: i32 = 0;
    var reaped = false;
    var timed_out = false;
    const start = util.nowMillis();
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        var pfd = [_]linux.pollfd{.{ .fd = read_fd, .events = linux.POLL.IN }};
        const prc = linux.poll(&pfd, 1, 20);
        if (linux.errno(prc) == .SUCCESS and prc > 0) {
            const n = linux.read(read_fd, &buf, buf.len);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) {
                        // EOF: child closed stdout/stderr.
                    } else if (out.items.len < max_output) {
                        const take = @min(@as(usize, n), max_output - out.items.len);
                        try out.appendSlice(buf[0..take]);
                    }
                },
                .AGAIN => {},
                else => {},
            }
        }
        if (reaped) {
            // Drain whatever is already buffered, then stop.
            if (linux.errno(prc) != .SUCCESS or prc == 0) break;
            if (pfd[0].revents & (linux.POLL.HUP | linux.POLL.ERR) != 0) break;
            continue;
        }
        const wrc = linux.wait4(pid, &status, linux.W.NOHANG, null);
        switch (linux.errno(wrc)) {
            .SUCCESS => {
                if (wrc == @as(usize, @intCast(pid))) reaped = true;
            },
            .CHILD => {
                reaped = true;
                status = 0;
            },
            else => {},
        }
        if (!reaped and util.nowMillis() - @as(i64, @intCast(start)) > @as(i64, @intCast(timeout_ms))) {
            _ = linux.kill(pid, .KILL);
            const wrc2 = linux.wait4(pid, &status, 0, null);
            if (linux.errno(wrc2) == .SUCCESS) reaped = true;
            timed_out = true;
            break;
        }
        if (reaped) {
            // One more poll pass to collect the tail before exiting.
            continue;
        }
    }
    const owned = try alloc.dupe(u8, out.items);
    if (timed_out) return .{ .code = 124, .output = owned };
    return .{ .code = waitStatusToCode(@bitCast(status)), .output = owned };
}

/// Convenience predicate for probes whose only contract is "exit code 0".
pub fn succeeds(alloc: Allocator, argv: []const []const u8, timeout_ms: u64) bool {
    const r = run(alloc, argv, timeout_ms, 64 * 1024) catch return false;
    return r.code == 0;
}

test "run captures output and exit status without a shell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try run(a, &.{ "/bin/echo", "hello" }, 5_000, 4096);
    try std.testing.expectEqual(@as(i32, 0), ok.code);
    try std.testing.expectEqualStrings("hello\n", ok.output);
    const no = try run(a, &.{ "/bin/sh", "-c", "exit 3" }, 5_000, 4096);
    try std.testing.expectEqual(@as(i32, 3), no.code);
    const missing = run(a, &.{"/nonexistent/binary"}, 5_000, 4096) catch unreachable;
    try std.testing.expectEqual(@as(i32, 127), missing.code);
}

test "run enforces the deadline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), &.{ "/bin/sleep", "30" }, 150, 4096);
    try std.testing.expectEqual(@as(i32, 124), r.code);
}

test "run rejects relative executables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidArgument, run(arena.allocator(), &.{"echo"}, 1000, 64));
}
