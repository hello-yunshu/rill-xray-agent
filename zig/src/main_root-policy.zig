//! rill-xray-agent-root-policy (native Zig)
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const fs = lib.fsutil;
const policy = lib.policy;
const audit_mod = lib.audit;

fn fail(alloc: std.mem.Allocator, command: []const u8, code: []const u8, message: []const u8) noreturn {
    var o = util.objAlloc(alloc);
    util.putInt(&o, "schemaVersion", 1) catch {};
    util.putBool(&o, "ok", false) catch {};
    util.putStr(&o, "command", command) catch {};
    var e = util.objAlloc(alloc);
    util.putStr(&e, "code", code) catch {};
    util.putStr(&e, "message", message[0..@min(message.len, 400)]) catch {};
    util.put(&o, "error", e) catch {};
    const body = util.prettyAlloc(alloc, o) catch return std.process.exit(1);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
    std.process.exit(1);
}

fn username(alloc: std.mem.Allocator, uid: u32) []const u8 {
    const data = fs.readFileAlloc(alloc, "/etc/passwd", 1024 * 1024) catch return "unknown";
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const uid_s = fields.next() orelse continue;
        if (std.fmt.parseInt(u32, uid_s, 10) catch null) |u| {
            if (u == uid) return alloc.dupe(u8, line[0..std.mem.indexOfScalar(u8, line, ':').?]) catch "unknown";
        }
    }
    return "unknown";
}

fn usage() void {
    std.debug.print(
        \\usage: rill-xray-agent-root-policy [--root-dir DIR] [--projection PATH] COMMAND
        \\commands: status | confirm-auto | revoke-auto | safe-disable |
        \\          acknowledge-fuse | reset | mode VALUE | route-stage VALUE
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var root_dir: []const u8 = policy.DEFAULT_ROOT_DIR;
    var projection: []const u8 = policy.DEFAULT_PROJECTION_PATH;
    var command: []const u8 = "";
    var value: []const u8 = "";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const k = args[i];
        if (util.eql(k, "--root-dir")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            root_dir = args[i];
        } else if (util.eql(k, "--projection")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            projection = args[i];
        } else {
            command = k;
            if (i + 1 < args.len) value = args[i + 1];
            break;
        }
    }
    if (command.len == 0) {
        usage();
        std.process.exit(2);
    }
    const euid = std.os.linux.geteuid();
    const mutating = !util.eql(command, "status");
    if (mutating and util.eql(root_dir, policy.DEFAULT_ROOT_DIR) and euid != 0) {
        fail(alloc, command, "root_required", "mutating root policy requires root; refusing");
    }

    var p = policy.RootExecutionPolicy.load(alloc, root_dir, null, .{}) catch |err| {
        fail(alloc, command, "root_policy_corrupt", @errorName(err));
    };

    if (util.eql(command, "status")) {
        const snap = p.snapshot(alloc) catch |err| {
            fail(alloc, command, "root_policy_corrupt", @errorName(err));
        };
        var o = util.objAlloc(alloc);
        try util.putStr(&o, "command", "status");
        try util.putBool(&o, "ok", true);
        try util.put(&o, "policy", snap);
        try util.putInt(&o, "schemaVersion", 1);
        try emit(alloc, o);
        return;
    }

    const before = p.snapshot(alloc) catch |err| {
        fail(alloc, command, "root_policy_corrupt", @errorName(err));
    };
    var changed: ?bool = false;
    var event_type: []const u8 = "";
    if (util.eql(command, "confirm-auto")) {
        changed = p.setAutoConfirmed(true) catch |err| policyFailure(alloc, command, err);
        event_type = "policy.auto_confirm";
    } else if (util.eql(command, "revoke-auto")) {
        changed = p.setAutoConfirmed(false) catch |err| policyFailure(alloc, command, err);
        event_type = "policy.auto_revoke";
    } else if (util.eql(command, "safe-disable")) {
        changed = p.safeDisable() catch |err| policyFailure(alloc, command, err);
        event_type = "policy.safe_disable";
    } else if (util.eql(command, "acknowledge-fuse")) {
        p.acknowledgeFuse(true) catch |err| policyFailure(alloc, command, err);
        changed = null;
        event_type = "policy.acknowledge_fuse";
    } else if (util.eql(command, "reset")) {
        p.resetPolicy() catch |err| policyFailure(alloc, command, err);
        changed = null;
        event_type = "policy.reset";
    } else if (util.eql(command, "mode")) {
        if (!policy.inList(&policy.MODES, value)) {
            usage();
            std.process.exit(2);
        }
        changed = p.setMode(value) catch |err| policyFailure(alloc, command, err);
        event_type = "policy.mode";
    } else if (util.eql(command, "route-stage")) {
        if (!policy.inList(&policy.ROUTE_STAGES, value)) {
            usage();
            std.process.exit(2);
        }
        changed = p.setRouteStage(value) catch |err| policyFailure(alloc, command, err);
        event_type = "policy.route_stage";
    } else {
        usage();
        std.process.exit(2);
    }
    const after = p.snapshot(alloc) catch |err| {
        fail(alloc, command, "root_policy_corrupt", @errorName(err));
    };

    // Audit (append-only, fail closed on error).
    var details = util.objAlloc(alloc);
    try util.putStr(&details, "command", command);
    if (changed) |c| try util.putBool(&details, "changed", c) else try util.put(&details, "changed", .null);
    try util.put(&details, "before", before);
    try util.put(&details, "after", after);
    const audit_root = std.fmt.allocPrint(alloc, "{s}/audit", .{root_dir}) catch return error.OutOfMemory;
    var log = audit_mod.AuditLog.init(alloc, audit_root) catch |err| {
        fail(alloc, command, "audit_error", @errorName(err));
    };
    const actor = std.fmt.allocPrint(alloc, "{s}", .{username(alloc, euid)}) catch "unknown";
    const audit_event = log.append(event_type, "operator", actor, details, util.nowSeconds()) catch |err| {
        fail(alloc, command, "audit_error", @errorName(err));
    };
    p.writeProjection(projection) catch |err| {
        fail(alloc, command, "projection_error", @errorName(err));
    };

    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putBool(&o, "ok", true);
    try util.putStr(&o, "command", command);
    if (changed) |c| try util.putBool(&o, "changed", c) else try util.put(&o, "changed", .null);
    try util.putStr(&o, "auditEventHash", util.getStr(audit_event, "eventHash") orelse "");
    try util.put(&o, "auditError", .null);
    try util.put(&o, "projectionError", .null);
    try util.put(&o, "policy", after);
    try emit(alloc, o);
}

fn policyFailure(alloc: std.mem.Allocator, command: []const u8, err: anyerror) noreturn {
    if (err == error.RootPolicyIntegrity) fail(alloc, command, "root_policy_corrupt", "execution policy or auto ledger corrupt");
    fail(alloc, command, "root_policy_io", @errorName(err));
}

fn emit(alloc: std.mem.Allocator, v: util.Value) !void {
    const body = try util.prettyAlloc(alloc, v);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
}
