//! Benchmark driver for the audit chain append path.
//!
//! Built twice: the normal build uses the optimized append (cached head +
//! last-segment scan + incremental index) while -Daudit-legacy-scan=true
//! reproduces the Python oracle's full-chain scan on every append.
//!
//!   rill-xray-agent-auditbench gen   --dir D --count N [--now T]
//!   rill-xray-agent-auditbench bench --dir D --count N --appends M [--now T]
const std = @import("std");
const lib = @import("lib.zig");

const util = lib.util;
const audit = lib.audit;
const fs = lib.fsutil;

fn argValue(args: []const [:0]const u8, i: *usize) []const u8 {
    i.* += 1;
    return args[i.*];
}

/// Benchmark output goes straight to fd 1: Zig 0.17 has no std.io.getStdOut().
fn emit(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(text);
    var off: usize = 0;
    while (off < text.len) {
        const rc = std.os.linux.write(1, text.ptr + off, text.len - off);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    util.setEnviron(init.minimal.environ);
    var dir: []const u8 = "";
    var count: usize = 0;
    var appends: usize = 0;
    var now: i64 = 1700000000;
    var mode: []const u8 = "bench";
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--dir")) {
            dir = argValue(args, &i);
        } else if (std.mem.eql(u8, a, "--count")) {
            count = try std.fmt.parseInt(usize, argValue(args, &i), 10);
        } else if (std.mem.eql(u8, a, "--appends")) {
            appends = try std.fmt.parseInt(usize, argValue(args, &i), 10);
        } else if (std.mem.eql(u8, a, "--now")) {
            now = try std.fmt.parseInt(i64, argValue(args, &i), 10);
        } else if (std.mem.eql(u8, a, "gen")) {
            mode = "gen";
        } else if (std.mem.eql(u8, a, "bench")) {
            mode = "bench";
        } else if (std.mem.eql(u8, a, "verify")) {
            mode = "verify";
        } else if (std.mem.eql(u8, a, "verify-inc")) {
            mode = "verify-inc";
        }
    }
    if (dir.len == 0) return error.MissingDir;

    if (std.mem.eql(u8, mode, "verify")) {
        // Eager init performs the legacy full-chain verification.
        const t0 = util.nanoTimestamp();
        _ = try audit.AuditLog.init(alloc, dir);
        const t1 = util.nanoTimestamp();
        try emit(alloc, "{{\"verify\":\"full\",\"ms\":{d:.3}}}\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e6});
        return;
    }
    if (std.mem.eql(u8, mode, "verify-inc")) {
        const log = try audit.AuditLog.initLazy(alloc, dir);
        const t0 = util.nanoTimestamp();
        _ = try log.verify();
        const t1 = util.nanoTimestamp();
        try emit(alloc, "{{\"verify\":\"incremental\",\"ms\":{d:.3}}}\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e6});
        return;
    }
    if (std.mem.eql(u8, mode, "gen")) {
        // Fixture generation is deliberately NOT part of the measurement: it
        // writes the same canonical lines/head a real chain has, but without
        // per-event fsync, so a 10k-event baseline is built in seconds. The
        // benchmarks below always go through AuditLog.append (fsync included).
        fs.mkdirp(dir) catch {};
        const segment_bytes: u64 = 1024 * 1024;
        var seg_index: usize = 1;
        var seg_bytes: u64 = 0;
        var file: ?fs.Fd = null;
        defer if (file) |f| f.close();
        var prev: [64]u8 = undefined;
        @memset(&prev, '0');
        var seq: i64 = 0;
        var k: usize = 0;
        while (k < count) : (k += 1) {
            var e = util.objAlloc(alloc);
            try util.putInt(&e, "schemaVersion", 1);
            try util.putInt(&e, "sequence", seq + 1);
            try util.putStr(&e, "eventType", "bench.event");
            try util.putInt(&e, "timestampEpochSeconds", now);
            try util.putStr(&e, "actorType", "system");
            try util.putStr(&e, "actorId", "bench");
            var details = util.objAlloc(alloc);
            try util.putInt(&details, "i", @intCast(k));
            try util.put(&e, "details", details);
            try util.putStr(&e, "previousEventHash", &prev);
            const hash = try util.digestHex(alloc, e);
            try util.putStr(&e, "eventHash", &hash);
            const line = try util.canonicalAlloc(alloc, e);
            if (file == null or seg_bytes + line.len + 1 > segment_bytes) {
                if (file) |f| f.close();
                const name = try std.fmt.allocPrint(alloc, "{s}/events-{d:0>6}.jsonl", .{ dir, seg_index });
                file = try fs.createNoFollow(name, 0o600, true);
                seg_index += 1;
                seg_bytes = 0;
            }
            try file.?.writeAll(line);
            try file.?.writeAll("\n");
            seg_bytes += line.len + 1;
            @memcpy(&prev, &hash);
            seq += 1;
        }
        var ho = util.objAlloc(alloc);
        try util.putInt(&ho, "schemaVersion", 1);
        try util.putInt(&ho, "sequence", seq);
        try util.putStr(&ho, "headHash", &prev);
        const head = try std.fmt.allocPrint(alloc, "{s}/head.json", .{dir});
        fs.writeJson(alloc, head, ho, 0o600) catch {};
        try emit(alloc, "{{\"generated\":{d}}}\n", .{count});
        return;
    }
    if (appends == 0) return error.MissingAppends;
    const log = try audit.AuditLog.init(alloc, dir);
    const times = try alloc.alloc(u64, appends);
    defer alloc.free(times);
    var k: usize = 0;
    while (k < appends) : (k += 1) {
        var d = util.objAlloc(alloc);
        try util.putInt(&d, "i", @intCast(count + k));
        const t0 = util.nanoTimestamp();
        _ = try log.append("bench.event", "system", "bench", d, now);
        const t1 = util.nanoTimestamp();
        times[k] = @intCast(t1 - t0);
    }
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    var total: u64 = 0;
    for (times) |t| total += t;
    const n: f64 = @floatFromInt(appends);
    try emit(
        alloc,
        "{{\"events\":{d},\"appends\":{d},\"totalMs\":{d:.3},\"meanMs\":{d:.4},\"p50Ms\":{d:.4},\"p95Ms\":{d:.4},\"maxMs\":{d:.4}}}\n",
        .{
            count,
            appends,
            @as(f64, @floatFromInt(total)) / 1e6,
            @as(f64, @floatFromInt(total)) / n / 1e6,
            @as(f64, @floatFromInt(times[appends / 2])) / 1e6,
            @as(f64, @floatFromInt(times[(appends * 95) / 100])) / 1e6,
            @as(f64, @floatFromInt(times[appends - 1])) / 1e6,
        },
    );
}
