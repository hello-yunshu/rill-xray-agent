//! rill-xray-agent-auto-evaluate (native Zig)
//! Single-flight (flock, non-blocking) autoProduce producer. A concurrent run
//! exits 0 without producing, exactly like the Python wrapper.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const fs = lib.fsutil;
const ipc = lib.ipc;

const DEFAULT_SOCKET = "/run/rill-xray-agent/runtime.sock";
const DEFAULT_LOCK = "/run/rill-xray-agent/auto-evaluate.lock";

fn printPretty(v: util.Value, alloc: std.mem.Allocator) !void {
    const body = try util.prettyAlloc(alloc, v);
    const stdout = std.io.getStdOut();
    try stdout.writeAll(body);
    try stdout.writeAll("\n");
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const alloc = gpa.allocator();
    const args = try std.process.argsAlloc(alloc);
    var socket_path: []const u8 = DEFAULT_SOCKET;
    var lock_path: []const u8 = DEFAULT_LOCK;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (util.eql(args[i], "--socket")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            socket_path = args[i];
        } else if (util.eql(args[i], "--lock")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            lock_path = args[i];
        } else {
            return error.BadUsage;
        }
    }
    var lock = fs.FileLock.tryAcquire(lock_path) catch null;
    if (lock == null) return; // another auto-evaluate is in flight
    defer lock.?.release();

    const addr = std.net.Address.initUnix(socket_path) catch {
        return printUnavailable(alloc, "runtime unavailable");
    };
    const fd = std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0) catch {
        return printUnavailable(alloc, "runtime unavailable");
    };
    defer std.posix.close(fd);
    std.posix.connect(fd, &addr.any, addr.getOsSockLen()) catch {
        return printUnavailable(alloc, "runtime unavailable");
    };
    var env = util.objAlloc(alloc);
    try util.putInt(&env, "schemaVersion", 3);
    try util.putStr(&env, "requestId", try uuid4(alloc));
    try util.putStr(&env, "method", "autoProduce");
    const body = try util.canonicalAlloc(alloc, env);
    const with_nl = try std.fmt.allocPrint(alloc, "{s}\n", .{body});
    ipc.writeFrame(fd, with_nl);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const frame = ipc.readFrame(arena.allocator(), fd) catch {
        return printUnavailable(alloc, "runtime unavailable");
    };
    const parsed = util.parse(arena.allocator(), frame) catch {
        return printUnavailable(alloc, "runtime response invalid");
    };
    try printPretty(parsed.value, alloc);
}

fn printUnavailable(alloc: std.mem.Allocator, message: []const u8) !void {
    var o = util.objAlloc(alloc);
    try util.putBool(&o, "ok", false);
    var e = util.objAlloc(alloc);
    try util.putStr(&e, "code", "runtimeUnavailable");
    try util.putStr(&e, "message", message);
    try util.put(&o, "error", e);
    try printPretty(o, alloc);
    std.process.exit(1);
}

fn uuid4(alloc: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var oi: usize = 0;
    for (bytes, 0..) |b, idx| {
        if (idx == 4 or idx == 6 or idx == 8 or idx == 10) {
            out[oi] = '-';
            oi += 1;
        }
        out[oi] = hex[(b >> 4) & 0xf];
        out[oi + 1] = hex[b & 0xf];
        oi += 2;
    }
    return alloc.dupe(u8, &out);
}
