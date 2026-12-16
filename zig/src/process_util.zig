//! Fixed-argument, bounded host process execution for privileged helpers.
//! No shell is involved and callers cannot supply an argv[0] derived from a
//! request. Production call sites pass compile-time trusted paths.
const std = @import("std");

pub const Result = struct {
    exit_code: u8,
    timed_out: bool = false,
};

pub fn run(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8, timeout_ns: i96) !Result {
    if (argv.len == 0 or argv[0].len == 0) return error.InvalidArgument;
    const result = std.process.run(alloc, io, .{
        .argv = argv,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{
            .raw = .{ .nanoseconds = timeout_ns },
            .clock = .awake,
        } },
    }) catch |err| switch (err) {
        error.Timeout => return .{ .exit_code = 124, .timed_out = true },
        else => return err,
    };
    var code: u8 = 127;
    switch (result.term) {
        .exited => |c| code = c,
        .signal => code = 128,
        .stopped => code = 129,
        .unknown => code = 127,
    }
    return .{ .exit_code = code };
}

pub fn xrayTest(alloc: std.mem.Allocator, io: std.Io, xray_bin: []const u8, config_path: []const u8) bool {
    const r = run(alloc, io, &.{ xray_bin, "run", "-test", "-config", config_path }, 30 * std.time.ns_per_s) catch return false;
    return r.exit_code == 0 and !r.timed_out;
}

pub fn restartXray(alloc: std.mem.Allocator, io: std.Io, service: []const u8) bool {
    // The service token is independently restricted by the caller. This
    // function additionally allows only the single production service name.
    if (!std.mem.eql(u8, service, "xray")) return false;
    const restart = run(alloc, io, &.{ "/bin/systemctl", "restart", "xray" }, 30 * std.time.ns_per_s) catch return false;
    if (restart.exit_code != 0 or restart.timed_out) return false;
    const active = run(alloc, io, &.{ "/bin/systemctl", "is-active", "--quiet", "xray" }, 30 * std.time.ns_per_s) catch return false;
    return active.exit_code == 0 and !active.timed_out;
}
