//! Deterministic audit-chain replay tool (test/benchmark only).
//!
//! Usage: audit-replay ROOT SPEC.jsonl [--bench N]
//!   SPEC.jsonl: one event per line:
//!     {"eventType":"...","actorType":"...","actorId":"...","details":{...},"now":123}
//!
//! Prints {"appended":N,"elapsedMs":X} on stdout.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const fs = lib.fsutil;
const audit = lib.audit;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: audit-replay ROOT SPEC.jsonl\n", .{});
        return error.BadUsage;
    }
    const root = args[1];
    const spec = args[2];
    const data = try fs.readFileAlloc(alloc, spec, 64 * 1024 * 1024);
    var log = try audit.AuditLog.init(alloc, root);
    var timer = try std.time.Timer.start();
    var count: u64 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try util.parse(alloc, line);
        const v = parsed.value;
        const event_type = util.getStr(v, "eventType") orelse "test.event";
        const actor_type = util.getStr(v, "actorType") orelse "system";
        const actor_id = util.getStr(v, "actorId") orelse "runtime";
        const details: util.Value = util.get(v, "details") orelse util.objAlloc(alloc);
        const now = util.getInt(v, "now") orelse 0;
        _ = try log.append(event_type, actor_type, actor_id, details, now);
        count += 1;
    }
    const elapsed_ns = timer.read();
    const head = try log.verify();
    const out = try std.fmt.allocPrint(alloc,
        "{{\"appended\":{d},\"elapsedMs\":{d},\"sequence\":{d},\"headHash\":\"{s}\"}}\n", .{
            count,
            @divTrunc(elapsed_ns, std.time.ns_per_ms),
            head.sequence,
            &head.hash,
        });
    try std.io.getStdOut().writeAll(out);
}
