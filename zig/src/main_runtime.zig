//! rill-xray-agent-runtime (native Zig)
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const fs = lib.fsutil;
const ipc = lib.ipc;
const auth = lib.auth;
const svc = lib.runtime_service;

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    ipc.requestStop();
}

fn sendError(fd: std.posix.socket_t, rid: []const u8, code: []const u8, message: []const u8, alloc: std.mem.Allocator, deadline: ipc.Deadline) void {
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
    _ = ipc.writeFrameDeadline(fd, with_nl, deadline);
}

/// Request arenas are recycled instead of created and destroyed per connection:
/// a fresh arena per request made the backing allocator commit (and keep)
/// several kB for every call, which showed up as an unbounded RSS slope.
///
/// The pool is bounded twice (RX-H): at most MAX_IDLE arenas are kept, and an
/// arena that grew past MAX_RETAINED_BYTES is fully released instead of being
/// parked with its high-water mark. Limiting only the pool count let a single
/// oversized request pin its peak forever.
const ArenaPool = struct {
    const MAX_IDLE = 8;
    const MAX_RETAINED_BYTES = 256 * 1024;
    var lock: util.SpinLock = .{};
    var idle: [MAX_IDLE]?*std.heap.ArenaAllocator = @splat(null);
    var idle_len: usize = 0;

    fn acquire() ?*std.heap.ArenaAllocator {
        lock.lock();
        defer lock.unlock();
        if (idle_len > 0) {
            idle_len -= 1;
            const a = idle[idle_len];
            idle[idle_len] = null;
            return a;
        }
        const a = std.heap.page_allocator.create(std.heap.ArenaAllocator) catch return null;
        a.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        return a;
    }

    fn release(a: *std.heap.ArenaAllocator) void {
        if (a.queryCapacity() > MAX_RETAINED_BYTES) {
            // Drop the oversized backing buffers; the (small) arena header is
            // still reusable for the next request.
            _ = a.reset(.free_all);
        } else {
            _ = a.reset(.retain_capacity);
        }
        lock.lock();
        defer lock.unlock();
        if (idle_len < MAX_IDLE) {
            idle[idle_len] = a;
            idle_len += 1;
            return;
        }
        a.deinit();
        std.heap.page_allocator.destroy(a);
    }
};

fn handleConn(ctx: *anyopaque, fd: std.posix.socket_t, creds: ipc.Creds) void {
    const service: *svc.RuntimeService = @ptrCast(@alignCast(ctx));
    defer {
        _ = std.os.linux.close(fd);
    }
    // Absolute request budget: every blocking socket operation below is bounded
    // by what is left of it, so a slow-drip peer cannot extend a request (and
    // its concurrency slot) indefinitely.
    const deadline = ipc.Deadline.in(ipc.REQUEST_DEADLINE_MS);
    const arena = ArenaPool.acquire() orelse {
        sendError(fd, "unknown", "transportError", "out of memory", std.heap.page_allocator, deadline);
        return;
    };
    defer ArenaPool.release(arena);
    const a = arena.allocator();
    // Everything on the connection — the response envelope, the access-log
    // record and any error envelope — must allocate from the request arena.
    // `util.put*` routes ObjectMap inserts through the thread-local request
    // scope; without this the access log (built *after* `handle()` restored
    // the scope) allocated its map nodes from the process allocator and never
    // freed them, which showed up as a steady ~1.25kB per request in RSS.
    const prev_scope = util.setScratch(a);
    defer _ = util.setScratch(prev_scope);
    var rid: []const u8 = "unknown";
    const frame = ipc.readFrameDeadline(a, fd, deadline) catch {
        service.logAccess(a, creds, null, false);
        sendError(fd, rid, "transportError", "read failed", a, deadline);
        return;
    };
    // Peer authorization is decided before any JSON parsing: an unauthorized
    // local user must not be able to spend the server's parse budget. The
    // connect-time credentials are authoritative, and a missing SO_PEERCRED
    // answer denies (see AccessControl.authorize).
    if (!service.acl.authorize(creds)) {
        service.logAccess(a, creds, null, false);
        sendError(fd, rid, "forbiddenPeer", "peer uid not allowed", a, deadline);
        return;
    }
    const parsed = util.parse(a, frame) catch {
        service.logAccess(a, creds, null, false);
        sendError(fd, rid, "transportError", "invalid JSON frame", a, deadline);
        return;
    };
    const envelope = parsed.value;
    if (util.getStr(envelope, "requestId")) |r| {
        if (r.len > 0) rid = r;
    }
    const method = util.getStr(envelope, "method");
    const out = service.handle(arena, envelope, if (creds.available) creds.uid else null) catch {
        service.logAccess(a, creds, method, false);
        sendError(fd, rid, "transportError", "internal error", a, deadline);
        return;
    };
    service.logAccess(a, creds, method, util.getBool(out, "ok") orelse false);
    const body = util.canonicalAlloc(a, out) catch {
        sendError(fd, rid, "transportError", "encode failed", a, deadline);
        return;
    };
    const with_nl = std.fmt.allocPrint(a, "{s}\n", .{body}) catch return;
    _ = ipc.writeFrameDeadline(fd, with_nl, deadline);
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
        \\  --allowed-uid UID (repeatable; adds to the production allowlist)
        \\  --operator-user NAME|UID (repeatable; extra authorized operator)
        \\  --service-user NAME (default rill-xray-agent)
        \\  --strict-allowlist (use only the configured uids; empty denies all)
        \\  --allow-open (tests only; requires RILL_ALLOW_OPEN_TESTS=1)
        \\  --observation-path PATH --timeline-dir DIR --topology-path PATH
        \\  --release-capabilities PATH --apply-spool-dir DIR
        \\  --root-policy-projection PATH --rillml-root DIR
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var cfg = svc.Config{ .state_root = "/var/lib/rill-xray-agent-runtime", .txn_root = "/var/lib/rill-xray-agent-root/transactions" };
    var allowed = std.array_list.Managed(u32).init(alloc);
    var operators = std.array_list.Managed([]const u8).init(alloc);
    var service_user: []const u8 = auth.DEFAULT_SERVICE_USER;
    var strict_allowlist = false;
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
        if (util.eql(k, "--state-root")) cfg.state_root = try need(args, &i)
        else if (util.eql(k, "--txn-root")) cfg.txn_root = try need(args, &i)
        else if (util.eql(k, "--socket")) cfg.socket_path = try need(args, &i)
        else if (util.eql(k, "--max-concurrency")) cfg.max_concurrency = try std.fmt.parseInt(u64, try need(args, &i), 10)
        else if (util.eql(k, "--max-completed")) cfg.max_completed = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--max-pending")) cfg.max_pending = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--pending-ttl-seconds")) cfg.pending_ttl_seconds = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--ledger-max-entries")) cfg.ledger_max_entries = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--ledger-max-bytes")) cfg.ledger_max_bytes = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--replay-protection-seconds")) cfg.replay_protection_seconds = try std.fmt.parseInt(i64, try need(args, &i), 10)
        else if (util.eql(k, "--default-uid")) cfg.default_uid = try std.fmt.parseInt(u32, try need(args, &i), 10)
        else if (util.eql(k, "--allowed-uid")) try allowed.append(try std.fmt.parseInt(u32, try need(args, &i), 10))
        else if (util.eql(k, "--operator-user") or util.eql(k, "--authorized-operator")) try operators.append(try need(args, &i))
        else if (util.eql(k, "--service-user")) service_user = try need(args, &i)
        else if (util.eql(k, "--strict-allowlist")) strict_allowlist = true
        else if (util.eql(k, "--allow-open")) {
            // Never a production fix for a broken allowlist: an explicit
            // test-mode environment is required, otherwise the daemon refuses
            // to start rather than silently serving every local user.
            if (!auth.allowOpenPermitted()) {
                std.debug.print("rill-xray-agent-runtime: --allow-open requires {s}=1\n", .{auth.TEST_MODE_ENV});
                return error.BadUsage;
            }
            cfg.allow_open = true;
        }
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
    // Bounds are checked before anything is created: a negative or overflowing
    // limit must be a usage error, never a silently disabled safety bound.
    if (cfg.max_pending < 0 or cfg.pending_ttl_seconds < 0 or cfg.max_completed < 0) {
        std.debug.print("rill-xray-agent-runtime: negative limits are not permitted\n", .{});
        return error.BadUsage;
    }
    // Production ACL: dynamic identities (root, daemon account, service
    // account) plus explicitly authorized operators. `--strict-allowlist`
    // makes the configured set authoritative, including an empty set that
    // denies every peer.
    const resolved = try auth.resolve(alloc, .{
        .explicit = allowed.items,
        .operators = operators.items,
        .service_user = service_user,
        .strict = auth.isAuthoritative(allowed.items.len, operators.items.len, strict_allowlist),
    });
    for (resolved.unresolved) |spec| {
        std.debug.print("rill-xray-agent-runtime: unknown operator account {s} (ignored)\n", .{spec});
    }
    cfg.allowed_uids = resolved.uids;
    if (cfg.default_uid) |u| {
        // The configured default uid is an authorized operator too; resolve()
        // already merged explicit uids, so only append a distinct default.
        var extra = std.array_list.Managed(u32).init(alloc);
        try extra.appendSlice(resolved.uids);
        var seen = false;
        for (resolved.uids) |x| if (x == u) {
            seen = true;
        };
        if (!seen) {
            try extra.append(u);
            cfg.allowed_uids = try extra.toOwnedSlice();
        }
    }
    std.debug.print("rill-xray-agent-runtime: peer allowlist={any}{s}\n", .{ cfg.allowed_uids, if (resolved.strict) " (authoritative)" else " (production)" });
    const service = try svc.RuntimeService.init(alloc, cfg);

    var act = std.posix.Sigaction{
        .handler = .{ .handler = onSignal },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    try ipc.serveWithQueue(alloc, cfg.socket_path, service.queue, service, handleConn);
}
