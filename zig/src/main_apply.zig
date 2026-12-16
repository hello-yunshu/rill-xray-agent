//! rill-xray-agent-apply (native Zig)
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const apply_mod = lib.apply;
const build_options = @import("build_options");

fn usage() void {
    std.debug.print(
        \\usage: rill-xray-agent-apply --state-root DIR --txn-root DIR
        \\  [--spool-dir DIR] [--managed-config PATH] [--release-capabilities PATH]
        \\  [--root-dir DIR] [--projection PATH] [--generation PATH]
        \\  [--rill-config PATH] [--xray-bin PATH] [--xray-service xray]
        \\  [--producer-uid UID ...]
        \\
    , .{});
}

/// Host deployment supplies the managed path through the existing environment
/// or --managed-config.  Empty remains fail-closed; no request can choose it.
fn managedConfigFromEnv() []const u8 {
    return util.getenv("RILL_MANAGED_CONFIG") orelse "";
}

fn rillConfigFromEnv() []const u8 {
    return util.getenv("RILL_XRAY_AGENT_RUNTIME_CONFIG") orelse apply_mod.DEFAULT_RILL_CONFIG_PATH;
}

const TestProcess = struct {
    fn xrayTest(_: ?*anyopaque, io: std.Io, xray_bin: []const u8, path: []const u8) bool {
        return lib.process_util.xrayTest(std.heap.page_allocator, io, xray_bin, path);
    }

    fn restart(_: ?*anyopaque, io: std.Io, _: []const u8) bool {
        // The isolated test service binary is supplied as xray_bin.  Its
        // "restart" mode performs the fixture's live convergence action.
        const result = lib.process_util.run(std.heap.page_allocator, io, &.{ xrayBinForTest(), "restart" }, 30 * std.time.ns_per_s) catch return false;
        return result.exit_code == 0 and !result.timed_out;
    }
};

var test_xray_bin: []const u8 = "";
fn xrayBinForTest() []const u8 {
    return test_xray_bin;
}

pub fn main(init: std.process.Init) !void {
    // Permanent process storage is reclaimed by Init.arena at exit.  Apply is
    // a one-shot and its returned JSON must survive Exec.deinit until emit.
    const alloc = init.arena.allocator();
    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var cfg = apply_mod.Config{
        .state_root = "/var/lib/rill-xray-agent-runtime",
        .txn_root = "/var/lib/rill-xray-agent-root/transactions",
        .spool_dir = "/var/spool/rill-xray-agent-apply",
        .managed_config_path = managedConfigFromEnv(),
        .release_capabilities_path = null,
        .root_dir = lib.policy.DEFAULT_ROOT_DIR,
        .root_policy_projection_path = lib.policy.DEFAULT_PROJECTION_PATH,
        .generation_path = "/var/lib/rill-xray-agent-root/generation",
        .xray_bin = util.getenv("RILL_XRAY_BIN") orelse "/usr/local/bin/xray",
        .rill_config_path = rillConfigFromEnv(),
        .xray_service = util.getenv("RILL_XRAY_SERVICE") orelse "xray",
        .allowed_producer_uids = &.{},
        .euid = std.os.linux.geteuid(),
        .process = .{ .io = init.io },
    };
    var uids = std.array_list.Managed(u32).init(alloc);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const k = args[i];
        if (util.eql(k, "--state-root")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.state_root = args[i];
        } else if (util.eql(k, "--txn-root") or util.eql(k, "--transaction-root")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.txn_root = args[i];
        } else if (util.eql(k, "--spool-dir")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.spool_dir = args[i];
        } else if (util.eql(k, "--managed-config")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.managed_config_path = args[i];
        } else if (util.eql(k, "--release-capabilities")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.release_capabilities_path = args[i];
        } else if (util.eql(k, "--root-dir")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.root_dir = args[i];
        } else if (util.eql(k, "--projection")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.root_policy_projection_path = args[i];
        } else if (util.eql(k, "--generation")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.generation_path = args[i];
        } else if (util.eql(k, "--rill-config")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.rill_config_path = args[i];
        } else if (util.eql(k, "--xray-bin")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.xray_bin = args[i];
        } else if (util.eql(k, "--xray-service")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            if (!util.eql(args[i], "xray")) return error.BadUsage;
            cfg.xray_service = args[i];
        } else if (util.eql(k, "--producer-uid")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            try uids.append(try std.fmt.parseInt(u32, args[i], 10));
        } else {
            usage();
            return error.BadUsage;
        }
    }
    try uids.append(cfg.euid);
    // The unprivileged Runtime is the legitimate producer in production. UID
    // 0 is always present for root-generated fixtures; explicit test UIDs are
    // additive and never replace this fixed system identity.
    if (std.os.linux.getuid() == 0) {
        if (std.process.getUserInfo(init.io, "rill-xray-agent")) |info| {
            try uids.append(info.uid);
        } else |_| {}
    }
    cfg.allowed_producer_uids = uids.items;

    if (build_options.apply_test_hooks and util.eql(util.getenv("RILL_APPLY_TEST_PROCESS") orelse "", "1")) {
        test_xray_bin = cfg.xray_bin;
        cfg.process = .{
            .io = init.io,
            .xray_test = TestProcess.xrayTest,
            .restart = TestProcess.restart,
        };
    }

    const result = apply_mod.run(alloc, cfg) catch |err| {
        var o = util.objAlloc(alloc);
        try util.putInt(&o, "schemaVersion", 1);
        try util.putStr(&o, "status", "rejected");
        try util.put(&o, "recommendationId", .null);
        try util.put(&o, "configurationGeneration", .null);
        try util.put(&o, "planSha256", .null);
        try util.put(&o, "sourceConfigSha256", .null);
        var b = util.arrAlloc(alloc);
        // Keep the Python executor's stable human-readable rejection reasons
        // for the root-transaction error domain. Callers match on these (and
        // operators see them); @errorName remains available in diagnostics.
        const reason = transactionErrorReason(err);
        try util.append(&b, .{ .string = reason });
        try util.put(&o, "blockedBy", b);
        try util.putInt(&o, "committedAtEpochSeconds", util.nowSeconds());
        try emit(alloc, o);
        return;
    };
    try emit(alloc, result);
}

fn transactionErrorReason(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidDecisionId => "invalid recommendationId",
        error.GenerationMismatch => "generation mismatch",
        error.PreVerifyFailed => "candidate pre-validation failed",
        error.RestartFailed => "live restart failed",
        error.VerifyFailed => "verify failed",
        error.RollbackUnverified => "rollback unverified; recovery will retry",
        error.RestoreFailed => "restore verification failed",
        error.CommitDigestMismatch, error.InvalidBundle => "commit digest",
        else => @errorName(err),
    };
}

fn emit(alloc: std.mem.Allocator, v: util.Value) !void {
    const body = try util.pyJsonDumps(alloc, v);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
}
