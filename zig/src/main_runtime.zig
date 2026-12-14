//! rill-xray-agent-runtime (native Zig)
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const fs = lib.fsutil;
const ipc = lib.ipc;
const svc = lib.runtime_service;

var g_stop_path: ?[]const u8 = null;

fn onSignal(_: c_int) callconv(.c) void {
    if (g_stop_path) |p| ipc.requestStop(p);
}

fn sendError(fd: std.posix.socket_t, rid: []const u8, code: []const u8, message: []const u8, alloc: std.mem.Allocator) void {
    var o = util.objAlloc(alloc);
    util.putInt(&o, "schemaVersion", 3) catch return;
    util.putStr(&o, "requestId", rid) catch return;
    util.putBool(&o, "ok", false) catch return;
    var e = util.objAlloc(alloc);
    util.putStr(&e, "code", code) catch return;
    util.putStr(&e, "message", if (message.len > 256) message[0..256] else message) catch return;
    util.put(&o, "error", e) catch return;
    const body = util.canonicalAlloc(alloc, o) catch return;
    const with_nl = std.fmt.allocPrint(alloc, "{s}\n", .{body}) catch return;
    ipc.writeFrame(fd, with_nl);
}

fn handleConn(ctx: *anyopaque, fd: std.posix.socket_t, creds: ipc.Creds) void {
    const service: *svc.RuntimeService = @ptrCast(@alignCast(ctx));
    defer std.posix.close(fd);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rid: []const u8 = "unknown";
    const frame = ipc.readFrame(a, fd) catch {
        service.logAccess(creds, null, false);
        sendError(fd, rid, "transportError", "read failed", a);
        return;
    };
    const parsed = util.parse(a, frame) catch {
        service.logAccess(creds, null, false);
        sendError(fd, rid, "transportError", "invalid JSON frame", a);
        return;
    };
    const envelope = parsed.value;
    if (util.getStr(envelope, "requestId")) |r| {
        if (r.len > 0) rid = r;
    }
    const method = util.getStr(envelope, "method");
    if (!service.acl.authorize(creds)) {
        service.logAccess(creds, method, false);
        sendError(fd, rid, "forbiddenPeer", "peer uid not allowed", a);
        return;
    }
    const out = service.handle(&arena, envelope, if (creds.available) creds.uid else null) catch {
        service.logAccess(creds, method, false);
        sendError(fd, rid, "transportError", "internal error", a);
        return;
    };
    service.logAccess(creds, method, util.getBool(out, "ok") orelse false);
    const body = util.canonicalAlloc(a, out) catch {
        sendError(fd, rid, "transportError", "encode failed", a);
        return;
    };
    const with_nl = std.fmt.allocPrint(a, "{s}\n", .{body}) catch return;
    ipc.writeFrame(fd, with_nl);
}

fn usage() void {
    std.debug.print(
        \\usage: rill-xray-agent-runtime --state-root DIR --txn-root DIR [options]
        \\  --socket PATH
        \\  --max-concurrency N (default 32)
        \\  --max-completed N (default 4096)
        \\  --ledger-max-entries N
        \\  --ledger-max-bytes N
        \\  --replay-protection-seconds N (default 21600)
        \\  --default-uid UID
        \\  --allowed-uid UID (repeatable)
        \\  --allow-open (tests only)
        \\  --observation-path PATH --timeline-dir DIR --topology-path PATH
        \\  --release-capabilities PATH --apply-spool-dir DIR
        \\  --root-policy-projection PATH --rillml-root DIR
        \\
    , .{});
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const alloc = gpa.allocator();
    const args = try std.process.argsAlloc(alloc);
    var cfg = svc.Config{ .state_root = "/var/lib/rill-xray-agent-runtime", .txn_root = "/var/lib/rill-xray-agent-root/transactions" };
    var allowed = std.ArrayList(u32).init(alloc);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const k = args[i];
        const need = struct {
            fn v(argv: [][:0]u8, idx: *usize) ![]const u8 {
                if (idx.* + 1 >= argv.len) return error.BadUsage;
                idx.* += 1;
                return argv[idx.*];
            }
        }.v;
        if (util.eql(k, "--state-root")) cfg.state_root = try need(args, &i)
        else if (util.eql(k, "--txn-root")) cfg.txn_root = try need(args, &i)
        else if (util.eql(k, "--socket")) cfg.socket_path = try need(args, &i)
        else if (util.eql(k, "--max-concurrency")) cfg.max_concurrency = try std.fmt.parseInt(u64, try need(args, &i), 10)
        else if (util.eql(k, "--max-completed")) cfg.max_completed = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--ledger-max-entries")) cfg.ledger_max_entries = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--ledger-max-bytes")) cfg.ledger_max_bytes = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--replay-protection-seconds")) cfg.replay_protection_seconds = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--default-uid")) cfg.default_uid = try std.fmt.parseInt(u32, try need(args, &i), 10)
        else if (util.eql(k, "--allowed-uid")) try allowed.append(try std.fmt.parseInt(u32, try need(args, &i), 10))
        else if (util.eql(k, "--allow-open")) cfg.allow_open = true
        else if (util.eql(k, "--observation-path")) cfg.observation_path = try need(args, &i)
        else if (util.eql(k, "--timeline-dir")) cfg.timeline_dir = try need(args, &i)
        else if (util.eql(k, "--topology-path")) cfg.topology_path = try need(args, &i)
        else if (util.eql(k, "--release-capabilities")) cfg.release_capabilities_path = try need(args, &i)
        else if (util.eql(k, "--auto-policy-path")) cfg.auto_policy_path = try need(args, &i)
        else if (util.eql(k, "--route-history-path")) cfg.route_history_path = try need(args, &i)
        else if (util.eql(k, "--apply-spool-dir")) cfg.apply_spool_dir = try need(args, &i)
        else if (util.eql(k, "--root-policy-projection")) cfg.root_policy_projection_path = try need(args, &i)
        else if (util.eql(k, "--rillml-root")) cfg.rillml_root = try need(args, &i)
        else {
            usage();
            return error.BadUsage;
        }
    }
    cfg.allowed_uids = allowed.items;
    const service = try svc.RuntimeService.init(alloc, cfg);
    g_stop_path = cfg.socket_path;
    var act = std.posix.Sigaction{
        .handler = .{ .handler = onSignal },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    try ipc.serveWithQueue(alloc, cfg.socket_path, service.queue, service, handleConn);
}
