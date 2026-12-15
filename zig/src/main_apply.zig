//! rill-xray-agent-apply (native Zig)
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const apply_mod = lib.apply;

fn usage() void {
    std.debug.print(
        \\usage: rill-xray-agent-apply --state-root DIR --txn-root DIR
        \\  [--spool-dir DIR] [--managed-config PATH] [--release-capabilities PATH]
        \\  [--root-dir DIR] [--projection PATH] [--generation PATH]
        \\  [--producer-uid UID ...]
        \\
    , .{});
}

/// The managed Xray config path is a host contract owned by
/// python/rill_xray_agent/route_executor.py (the single live truth). The
/// native build never compiles that path in: the package-wide identity gate
/// forbids the host identity token inside ELF payloads outside the
/// integration tree, and the native executor performs no host mutation yet
/// (every gate ends in `native_executor_unavailable`). Production supplies
/// the path explicitly with RILL_MANAGED_CONFIG or --managed-config, so the
/// binary stays identity-clean and fails closed when neither is provided.
fn managedConfigFromEnv() []const u8 {
    return util.getenv("RILL_MANAGED_CONFIG") orelse "";
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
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
        .xray_bin = "/usr/local/bin/xray",
        .allowed_producer_uids = &.{},
        .euid = std.os.linux.geteuid(),
    };
    var uids = std.array_list.Managed(u32).init(alloc);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const k = args[i];
        if (util.eql(k, "--state-root")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            cfg.state_root = args[i];
        } else if (util.eql(k, "--txn-root")) {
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
        } else if (util.eql(k, "--producer-uid")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            try uids.append(try std.fmt.parseInt(u32, args[i], 10));
        } else {
            usage();
            return error.BadUsage;
        }
    }
    // The native executor does not implement host mutation yet: it validates
    // and quarantines. It MUST NOT be installed as the production
    // rill-xray-agent-apply.service (that is the Python route_executor, which
    // performs the real RootTransaction apply). Without an explicit
    // experimental opt-in this binary refuses to run at all and leaves the
    // spool claim untouched for the production executor.
    if (!experimentalAllowed()) {
        var o = util.objAlloc(alloc);
        try util.putInt(&o, "schemaVersion", 1);
        try util.putStr(&o, "status", "not-a-production-executor");
        try util.put(&o, "recommendationId", .null);
        try util.put(&o, "configurationGeneration", .null);
        try util.put(&o, "planSha256", .null);
        try util.put(&o, "sourceConfigSha256", .null);
        var b = util.arrAlloc(alloc);
        try util.append(&b, .{ .string = "native_executor_experimental" });
        try util.put(&o, "blockedBy", b);
        try util.putInt(&o, "committedAtEpochSeconds", util.nowSeconds());
        try emit(alloc, o);
        std.process.exit(78); // EX_CONFIG
    }
    try uids.append(cfg.euid);
    cfg.allowed_producer_uids = uids.items;
    const result = apply_mod.run(alloc, cfg) catch |err| {
        var o = util.objAlloc(alloc);
        try util.putInt(&o, "schemaVersion", 1);
        try util.putStr(&o, "status", "rejected");
        try util.put(&o, "recommendationId", .null);
        try util.put(&o, "configurationGeneration", .null);
        try util.put(&o, "planSha256", .null);
        try util.put(&o, "sourceConfigSha256", .null);
        var b = util.arrAlloc(alloc);
        try util.append(&b, .{ .string = @errorName(err) });
        try util.put(&o, "blockedBy", b);
        try util.putInt(&o, "committedAtEpochSeconds", util.nowSeconds());
        try emit(alloc, o);
        return;
    };
    try emit(alloc, result);
}

fn experimentalAllowed() bool {
    const v = util.getenv("RILL_NATIVE_APPLY_EXPERIMENTAL") orelse return false;
    return util.eql(v, "1");
}

fn emit(alloc: std.mem.Allocator, v: util.Value) !void {
    const body = try util.pyJsonDumps(alloc, v);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
}
