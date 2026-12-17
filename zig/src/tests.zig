const std = @import("std");
pub const lib = @import("lib.zig");
pub const util = lib.util;
pub const fsutil = lib.fsutil;
pub const audit = lib.audit;

test {
    _ = lib;
    _ = @import("backup.zig");
    _ = @import("tests_migrated.zig");
}

test "canonical json matches python ordering and separators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try util.parse(a, "{\"b\":1,\"a\":[true,null,\"x\\u00e9\"],\"c\":{\"z\":2,\"y\":\"\\\"\"}}");
    const out = try util.canonicalAlloc(a, parsed.value);
    try std.testing.expectEqualStrings("{\"a\":[true,null,\"xé\"],\"b\":1,\"c\":{\"y\":\"\\\"\",\"z\":2}}", out);
}

test "digest is sha256 of canonical bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try util.parse(a, "{\"b\":2,\"a\":1}");
    const hex = try util.digestHex(a, parsed.value);
    const expect = util.sha256Hex("{\"a\":1,\"b\":2}");
    try std.testing.expectEqualStrings(&expect, &hex);
}

test "uuid5 dns namespace" {
    // Python: str(uuid.uuid5(uuid.NAMESPACE_DNS, "example.com"))
    const id = util.uuid5Dns("example.com");
    try std.testing.expectEqualStrings("cfbff0d1-9375-5685-968c-48ce8b15ae17", &id);
}

test "runtime executes two mutations in separate connection arenas" {
    const alloc = std.heap.smp_allocator;
    var tmp = util.TestTmp.init("tmp") catch return error.SkipZigTest;
    defer tmp.deinit();
    const base = try alloc.dupe(u8, tmp.pathBuf());
    defer alloc.free(base);
    const p = struct {
        fn join(a: std.mem.Allocator, b: []const u8, n: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/{s}", .{ b, n });
        }
    }.join;
    const cfg = lib.runtime_service.Config{
        .state_root = try p(alloc, base, "state"),
        .txn_root = try p(alloc, base, "txn"),
        .allow_open = true,
        .observation_path = try p(alloc, base, "obs.json"),
        .timeline_dir = try p(alloc, base, "timeline"),
        .topology_path = try p(alloc, base, "topo.json"),
        .release_capabilities_path = try p(alloc, base, "release.json"),
        .auto_policy_path = try p(alloc, base, "state/auto-policy.json"),
        .route_history_path = try p(alloc, base, "state/route-history.jsonl"),
        .apply_spool_dir = try p(alloc, base, "spool"),
        .root_policy_projection_path = try p(alloc, base, "rp.json"),
        .rillml_root = try p(alloc, base, "rillml"),
    };
    const svc = try lib.runtime_service.RuntimeService.init(alloc, cfg);
    {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const e = try util.parse(arena.allocator(), "{\"schemaVersion\":3,\"requestId\":\"r\",\"method\":\"mode\",\"body\":{\"mode\":\"normal\"}}");
        _ = try svc.handle(&arena, e.value, 1000);
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const e = try util.parse(arena.allocator(), "{\"schemaVersion\":3,\"requestId\":\"r\",\"method\":\"register\",\"body\":{\"decisionId\":\"d\",\"capability\":\"route\",\"modelGeneration\":1,\"createdAtEpochSeconds\":1700000000}}");
        const out = try svc.handle(&arena, e.value, 1000);
        try std.testing.expectEqual(true, util.getBool(out, "ok") orelse false);
    }
}

test "health scan owns state names after their JSON documents are freed" {
    // Regression: scanTransactions previously retained `parsed.value` strings
    // after parsed.deinit(), then inserted them into ObjectMap without copying.
    // A non-empty transaction tree caused use-after-free at startup/health.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = util.TestTmp.init("health-txn-lifetime") catch return error.SkipZigTest;
    defer tmp.deinit();
    const txn = std.fmt.allocPrint(alloc, "{s}/tx", .{tmp.pathBuf()}) catch return error.OutOfMemory;
    fsutil.mkdirp(txn) catch return error.SkipZigTest;
    for ([_][]const u8{ "applied", "rollbackUnverified", "committed" }) |state| {
        const dir = std.fmt.allocPrint(alloc, "{s}/{s}-dir", .{ txn, state }) catch return error.OutOfMemory;
        fsutil.mkdirp(dir) catch return error.SkipZigTest;
        const path = std.fmt.allocPrint(alloc, "{s}/state.json", .{dir}) catch return error.OutOfMemory;
        const body = std.fmt.allocPrint(alloc, "{{\"schemaVersion\":1,\"state\":\"{s}\"}}\n", .{state}) catch return error.OutOfMemory;
        fsutil.writeAtomic(path, body, 0o600) catch return error.SkipZigTest;
    }
    const scan = try lib.health.scanTransactions(alloc, txn, null);
    // All result/key allocations live in the arena. The critical assertion is
    // that all three names remain readable and the
    // counts are correct after each source document was deinitialized.
    const total = util.getInt(scan, "total") orelse 0;
    const incomplete = util.getInt(scan, "incomplete") orelse 0;
    try std.testing.expectEqual(@as(i64, 3), total);
    try std.testing.expectEqual(@as(i64, 2), incomplete); // applied + rollbackUnverified
    const states = util.get(scan, "states") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i64, 1), util.getInt(states, "applied"));
    try std.testing.expectEqual(@as(?i64, 1), util.getInt(states, "rollbackUnverified"));
    try std.testing.expectEqual(@as(?i64, 1), util.getInt(states, "committed"));
}

test "pending registry admits bounded identities instead of silently evicting" {
    const alloc = std.heap.smp_allocator;
    var tmp = util.TestTmp.init("pending-cap") catch return error.SkipZigTest;
    defer tmp.deinit();
    const base = try alloc.dupe(u8, tmp.pathBuf());
    defer alloc.free(base);
    const p = struct {
        fn join(a: std.mem.Allocator, b: []const u8, n: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/{s}", .{ b, n });
        }
    }.join;
    const cfg = lib.runtime_service.Config{
        .state_root = try p(alloc, base, "state"),
        .txn_root = try p(alloc, base, "txn"),
        .allow_open = true,
        .max_pending = 1,
        .observation_path = try p(alloc, base, "obs.json"),
        .timeline_dir = try p(alloc, base, "timeline"),
        .topology_path = try p(alloc, base, "topo.json"),
        .release_capabilities_path = try p(alloc, base, "release.json"),
        .auto_policy_path = try p(alloc, base, "state/auto-policy.json"),
        .route_history_path = try p(alloc, base, "state/route-history.jsonl"),
        .apply_spool_dir = try p(alloc, base, "spool"),
        .root_policy_projection_path = try p(alloc, base, "rp.json"),
        .rillml_root = try p(alloc, base, "rillml"),
    };
    const svc = try lib.runtime_service.RuntimeService.init(alloc, cfg);
    const Register = struct {
        fn call(s: *lib.runtime_service.RuntimeService, arena: *std.heap.ArenaAllocator, body: []const u8) !util.Value {
            const frame = try std.fmt.allocPrint(arena.allocator(), "{{\"schemaVersion\":3,\"requestId\":\"r\",\"method\":\"register\",\"body\":{s}}}", .{body});
            const e = try util.parse(arena.allocator(), frame);
            return s.handle(arena, e.value, 1000);
        }
    }.call;
    const d1 = "{\"decisionId\":\"d1\",\"capability\":\"route\",\"modelGeneration\":1,\"createdAtEpochSeconds\":1700000000}";
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const out = try Register(svc, &arena, d1);
        try std.testing.expectEqual(true, util.getBool(out, "ok") orelse false);
    }
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const out = try Register(svc, &arena, d1);
        try std.testing.expectEqual(true, util.getBool(out, "ok") orelse false);
        const body = try util.canonicalAlloc(arena.allocator(), out);
        try std.testing.expect(std.mem.indexOf(u8, body, "idempotent") != null);
    }
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const out = try Register(svc, &arena, "{\"decisionId\":\"d2\",\"capability\":\"route\",\"modelGeneration\":1,\"createdAtEpochSeconds\":1700000000}");
        try std.testing.expectEqual(false, util.getBool(out, "ok") orelse true);
        try std.testing.expectEqualStrings("pendingCapacityExhausted", util.getStr(util.get(out, "error").?, "code").?);
    }
}
