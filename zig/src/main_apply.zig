//! rill-xray-agent-apply (native Zig): production root oneshot.
//!
//! Drop-in replacement for the Python entrypoint invoked by
//! `rill-xray-agent-apply.service` (User=root). It drains one ApplyRequest
//! from the fixed spool, re-validates every input against the CURRENT release
//! manifest, digest/generation bindings and root policy, then performs the
//! mutation through the native RootTransaction (backup / apply / restart /
//! verify / commit | rollback / crash recovery).
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const apply_mod = lib.apply;
const auth = lib.auth;

const DEFAULT_STATE_ROOT = "/var/lib/rill-xray-agent-runtime";
const DEFAULT_TXN_ROOT = "/var/lib/rill-xray-agent-root/transactions";
const DEFAULT_SPOOL = "/var/spool/rill-xray-agent-apply";
const DEFAULT_ROOT_DIR = "/var/lib/rill-xray-agent-root";
const DEFAULT_GENERATION = "/var/lib/rill-xray-agent-root/generation";
const DEFAULT_PROJECTION = "/var/lib/rill-xray-agent-xray/status/execution-policy.json";
const DEFAULT_RILL_CONFIG = "/etc/rill-xray-agent/config.json";
const DEFAULT_XRAY_BIN = "/usr/local/bin/xray";
const SERVICE_USER = "rill-xray-agent";

fn usage() void {
    std.debug.print(
        \\usage: rill-xray-agent-apply [options]
        \\  --state-root DIR (default {s})
        \\  --transaction-root DIR | --txn-root DIR (default {s})
        \\  --spool-dir DIR (default {s})
        \\  --release-capabilities PATH
        \\  --managed-config PATH (default $RILL_MANAGED_CONFIG or
        \\     $RILL_XRAY_HOST_ROOT/conf/xray/config.json)
        \\  --root-dir DIR --projection PATH --generation PATH
        \\  --rill-config PATH --xray-bin PATH --xray-service NAME
        \\  --producer-uid UID (repeatable; root and the service user are always
        \\     authorized)
        \\
    , .{ DEFAULT_STATE_ROOT, DEFAULT_TXN_ROOT, DEFAULT_SPOOL });
}

fn emit(alloc: std.mem.Allocator, v: util.Value) !void {
    const body = try util.pyJsonDumps(alloc, v);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
}

pub fn main(init: std.process.Init) !void {
    // Oneshot entrypoint: process-lifetime arena-style allocation, no
    // DebugAllocator leak report on exit (stderr must stay clean).
    const alloc = std.heap.smp_allocator;
    util.setEnviron(init.minimal.environ);
    _ = util.setScratch(alloc);
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    // The host identity token lives ONLY in the integration tree (units/env),
    // never inside the ELF payload. Without an explicit host root the executor
    // fails closed on the managed-config gate instead of guessing a path.
    const host_root = util.getenv("RILL_XRAY_HOST_ROOT") orelse "";
    const managed_env = util.getenv("RILL_MANAGED_CONFIG") orelse blk: {
        if (host_root.len == 0) break :blk "";
        break :blk std.fmt.allocPrint(alloc, "{s}/conf/xray/config.json", .{host_root}) catch "";
    };
    var cfg = apply_mod.Config{
        .alloc = alloc,
        .state_root = DEFAULT_STATE_ROOT,
        .txn_root = DEFAULT_TXN_ROOT,
        .spool_dir = DEFAULT_SPOOL,
        .managed_config_path = managed_env,
        .release_capabilities_path = null,
        .root_dir = DEFAULT_ROOT_DIR,
        .root_policy_projection_path = DEFAULT_PROJECTION,
        .generation_path = DEFAULT_GENERATION,
        .xray_bin = util.getenv("RILL_XRAY_BIN") orelse DEFAULT_XRAY_BIN,
        .xray_service = util.getenv("RILL_XRAY_SERVICE") orelse "xray",
        .systemctl_bin = util.getenv("RILL_SYSTEMCTL_BIN") orelse "/bin/systemctl",
        .rill_config_path = util.getenv("RILL_XRAY_AGENT_RUNTIME_CONFIG") orelse DEFAULT_RILL_CONFIG,
        .allowed_producer_uids = &.{},
        .euid = std.os.linux.geteuid(),
    };
    var uids = std.array_list.Managed(u32).init(alloc);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const k = args[i];
        const need = struct {
            fn v(argv: []const [:0]const u8, idx: *usize) ![]const u8 {
                if (idx.* + 1 >= argv.len) return error.BadUsage;
                idx.* += 1;
                return argv[idx.*];
            }
        }.v;
        if (util.eql(k, "--state-root")) {
            cfg.state_root = try need(args, &i);
        } else if (util.eql(k, "--transaction-root") or util.eql(k, "--txn-root")) {
            cfg.txn_root = try need(args, &i);
        } else if (util.eql(k, "--spool-dir")) {
            cfg.spool_dir = try need(args, &i);
        } else if (util.eql(k, "--release-capabilities")) {
            cfg.release_capabilities_path = try need(args, &i);
        } else if (util.eql(k, "--managed-config")) {
            cfg.managed_config_path = try need(args, &i);
        } else if (util.eql(k, "--root-dir")) {
            cfg.root_dir = try need(args, &i);
        } else if (util.eql(k, "--projection")) {
            cfg.root_policy_projection_path = try need(args, &i);
        } else if (util.eql(k, "--generation")) {
            cfg.generation_path = try need(args, &i);
        } else if (util.eql(k, "--rill-config")) {
            cfg.rill_config_path = try need(args, &i);
        } else if (util.eql(k, "--xray-bin")) {
            cfg.xray_bin = try need(args, &i);
        } else if (util.eql(k, "--xray-service")) {
            cfg.xray_service = try need(args, &i);
        } else if (util.eql(k, "--producer-uid")) {
            const raw = try need(args, &i);
            try uids.append(std.fmt.parseInt(u32, raw, 10) catch return error.BadUsage);
        } else if (util.eql(k, "-h") or util.eql(k, "--help")) {
            usage();
            return;
        } else {
            usage();
            return error.BadUsage;
        }
    }
    // Secure default producer allowlist: root (the executor's own secure
    // default) plus the fixed Runtime service account, resolved from passwd.
    // Never a hardcoded numeric uid.
    try uids.append(0);
    if (try auth.lookupUid(alloc, SERVICE_USER)) |service_uid| {
        var present = false;
        for (uids.items) |u| if (u == service_uid) {
            present = true;
        };
        if (!present) try uids.append(service_uid);
    }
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
