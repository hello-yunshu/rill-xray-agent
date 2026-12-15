//! rill-xray-agent-agent (native Zig): fail-closed read/write access layer
//! in front of the Runtime socket.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const ipc = lib.ipc;
const auth = lib.auth;

const ALLOWED = [_][]const u8{
    "health",      "metrics",     "mode",        "config",       "register",
    "rootResult",  "feedback",    "inspect",     "snapshot",     "routeStatus",
    "routeStage",  "routePlan",   "routeApprove", "routeReject", "routeHistory",
    "autoStatus",  "autoConfirm", "rillmlStatus",
};
const ROOT_ONLY = [_][]const u8{"mode"};

fn in(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (util.eql(x, v)) return true;
    return false;
}

const Agent = struct {
    alloc: std.mem.Allocator,
    runtime_socket: []const u8,
    acl: ipc.AccessControl,
};

fn methodAllowed(method: []const u8) bool {
    return in(&ALLOWED, method);
}

fn sendError(alloc: std.mem.Allocator, fd: std.posix.socket_t, rid: []const u8, code: []const u8, message: []const u8, deadline: ipc.Deadline) void {
    var o = util.objAlloc(alloc);
    util.putInt(&o, "schemaVersion", 3) catch return;
    util.putStr(&o, "requestId", rid) catch return;
    util.putBool(&o, "ok", false) catch return;
    var e = util.objAlloc(alloc);
    util.putStr(&e, "code", code) catch return;
    util.putStr(&e, "message", message[0..@min(message.len, 256)]) catch return;
    util.put(&o, "error", e) catch return;
    const body = util.canonicalAlloc(alloc, o) catch return;
    const with_nl = std.fmt.allocPrint(alloc, "{s}\n", .{body}) catch return;
    _ = ipc.writeFrameDeadline(fd, with_nl, deadline);
}

fn proxy(alloc: std.mem.Allocator, upstream: []const u8, envelope: util.Value, deadline: ipc.Deadline) !util.Value {
    const fd = try ipc.connectUnix(upstream);
    defer {
        _ = std.os.linux.close(fd);
    }
    const body = try util.canonicalAlloc(alloc, envelope);
    const with_nl = try std.fmt.allocPrint(alloc, "{s}\n", .{body});
    if (!ipc.writeFrameDeadline(fd, with_nl, deadline)) return error.UpstreamWrite;
    const frame = try ipc.readFrameDeadline(alloc, fd, deadline);
    const parsed = try util.parse(alloc, frame);
    return parsed.value;
}

fn handleConn(ctx: *anyopaque, fd: std.posix.socket_t, creds: ipc.Creds) void {
    const agent: *Agent = @ptrCast(@alignCast(ctx));
    // The IPC server owns the accepted descriptor and closes it after this
    // handler returns (a handler-side close double-closes the fd and can hit a
    // newer connection that reused the number).
    const deadline = ipc.Deadline.in(ipc.REQUEST_DEADLINE_MS);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rid: []const u8 = "unknown";
    const frame = ipc.readFrameDeadline(a, fd, deadline) catch {
        sendError(a, fd, rid, "transportError", "read failed", deadline);
        return;
    };
    // Deny an unauthorized peer before spending anything on JSON parsing.
    if (!agent.acl.authorize(creds)) {
        sendError(a, fd, rid, "forbiddenPeer", "peer uid not allowed", deadline);
        return;
    }
    const parsed = util.parse(a, frame) catch {
        sendError(a, fd, rid, "transportError", "invalid JSON frame", deadline);
        return;
    };
    const envelope = parsed.value;
    if (util.getStr(envelope, "requestId")) |r| {
        if (r.len > 0) rid = r;
    }
    const method = util.getStr(envelope, "method") orelse {
        sendError(a, fd, rid, "contractViolation", "invalid envelope/method", deadline);
        return;
    };
    if (!methodAllowed(method)) {
        sendError(a, fd, rid, "forbiddenMethod", "not allowed", deadline);
        return;
    }
    if (in(&ROOT_ONLY, method) and (!creds.available or creds.uid != 0)) {
        sendError(a, fd, rid, "forbiddenPeer", "peer uid not allowed", deadline);
        return;
    }
    const out = proxy(a, agent.runtime_socket, envelope, deadline) catch {
        sendError(a, fd, rid, "runtimeUnavailable", "runtime unavailable", deadline);
        return;
    };
    const body = util.canonicalAlloc(a, out) catch {
        sendError(a, fd, rid, "transportError", "encode failed", deadline);
        return;
    };
    const with_nl = std.fmt.allocPrint(a, "{s}\n", .{body}) catch return;
    _ = ipc.writeFrameDeadline(fd, with_nl, deadline);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var socket_path: []const u8 = "/run/rill-xray-agent/agent.sock";
    var runtime_socket: []const u8 = "/run/rill-xray-agent/runtime.sock";
    var allowed = std.array_list.Managed(u32).init(alloc);
    var operators = std.array_list.Managed([]const u8).init(alloc);
    var service_user: []const u8 = auth.DEFAULT_SERVICE_USER;
    var strict_allowlist = false;
    var allow_open = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (util.eql(args[i], "--socket")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            socket_path = args[i];
        } else if (util.eql(args[i], "--runtime-socket")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            runtime_socket = args[i];
        } else if (util.eql(args[i], "--allowed-uid")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            try allowed.append(try std.fmt.parseInt(u32, args[i], 10));
        } else if (util.eql(args[i], "--operator-user") or util.eql(args[i], "--authorized-operator")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            try operators.append(args[i]);
        } else if (util.eql(args[i], "--service-user")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            service_user = args[i];
        } else if (util.eql(args[i], "--strict-allowlist")) {
            strict_allowlist = true;
        } else if (util.eql(args[i], "--allow-open")) {
            if (!auth.allowOpenPermitted()) {
                std.debug.print("rill-xray-agent-agent: --allow-open requires {s}=1\n", .{auth.TEST_MODE_ENV});
                return error.BadUsage;
            }
            allow_open = true;
        } else return error.BadUsage;
    }
    if (allow_open) {
        const agent = try alloc.create(Agent);
        agent.* = .{
            .alloc = alloc,
            .runtime_socket = try alloc.dupe(u8, runtime_socket),
            .acl = ipc.AccessControl.init(null),
        };
        return ipc.serve(alloc, socket_path, 32, agent, handleConn);
    }
    const resolved = try auth.resolve(alloc, .{
        .explicit = allowed.items,
        .operators = operators.items,
        .service_user = service_user,
        .strict = auth.isAuthoritative(allowed.items.len, operators.items.len, strict_allowlist),
    });
    for (resolved.unresolved) |spec| {
        std.debug.print("rill-xray-agent-agent: unknown operator account {s} (ignored)\n", .{spec});
    }
    const agent = try alloc.create(Agent);
    agent.* = .{
        .alloc = alloc,
        .runtime_socket = try alloc.dupe(u8, runtime_socket),
        .acl = ipc.AccessControl.init(resolved.uids),
    };
    try ipc.serve(alloc, socket_path, 32, agent, handleConn);
}
