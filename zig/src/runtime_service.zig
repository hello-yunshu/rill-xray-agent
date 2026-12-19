//! Native Runtime service: protocol-compatible with the Python reference
//! (schema v3 envelopes), fail-closed ACL, WAL-backed state mutations,
//! audit chain, route capability/concrete policy, Doctor and RillML status.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const audit_mod = @import("audit.zig");
const state_mod = @import("state.zig");
const op_mod = @import("operation.zig");
const journal_mod = @import("journal.zig");
const health_mod = @import("health.zig");
const ipc = @import("ipc.zig");
const policy = @import("policy.zig");
const payload = @import("payload.zig");
const route = @import("route.zig");
const doctor_mod = @import("doctor.zig");
const rillml = @import("rillml.zig");

pub const Allocator = std.mem.Allocator;

pub const ALLOWED_METHODS = [_][]const u8{
    "health",       "metrics",      "mode",       "config",      "register",
    "rootResult",   "feedback",     "inspect",    "snapshot",    "timeline",
    "diagnose",     "routeStatus",  "routeStage", "routePlan",   "routeApprove",
    "routeReject",  "routeHistory", "autoStatus", "autoConfirm", "autoProduce",
    "rillmlStatus",
};
pub const ACCESS_LOG_BYTES: u64 = 8 * 1024 * 1024;
pub const OBSERVATION_FRESHNESS_SECONDS: i64 = 300;
pub const MAX_DIAGNOSE_TIMELINE_EVENTS: usize = 200;

pub const Config = struct {
    state_root: []const u8,
    txn_root: []const u8,
    socket_path: []const u8 = "/run/rill-xray-agent/runtime.sock",
    max_concurrency: u64 = 32,
    max_completed: i64 = 4096,
    /// Bound on unresolved registrations. Registration is bounded-admission:
    /// when the registry is full a NEW identity is rejected with
    /// `pendingCapacityExhausted`, while existing decisions can still complete
    /// and idempotent retries still succeed. Entries are never silently
    /// evicted: an evicted identity would let the same Decision ID with a
    /// different identity register again and would hide decisions whose host
    /// side effects are still outstanding (RX-E).
    max_pending: i64 = 4096,
    ledger_max_entries: i64 = 0,
    ledger_max_bytes: ?i64 = null,
    replay_protection_seconds: i64 = 21600,
    default_uid: ?u32 = null,
    allowed_uids: []const u32 = &.{},
    allow_open: bool = false,
    observation_path: ?[]const u8 = null,
    timeline_dir: ?[]const u8 = null,
    topology_path: ?[]const u8 = null,
    release_capabilities_path: ?[]const u8 = null,
    auto_policy_path: ?[]const u8 = null,
    route_history_path: ?[]const u8 = null,
    apply_spool_dir: ?[]const u8 = null,
    root_policy_projection_path: ?[]const u8 = null,
    rillml_root: ?[]const u8 = null,
};

const Diag = struct {
    code: []const u8 = "contractViolation",
    message: []const u8 = "",
};

fn fail(diag: *Diag, code: []const u8, message: []const u8) error{ServiceFailure} {
    diag.code = code;
    diag.message = message;
    return error.ServiceFailure;
}

fn joinPath(alloc: Allocator, a: []const u8, b: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ a, b });
}

pub const RuntimeService = struct {
    alloc: Allocator,
    cfg: Config,
    state: state_mod.RuntimeState,
    audit: *audit_mod.AuditLog,
    ops: op_mod.OperationLog,
    events: journal_mod.EventJournal,
    release: policy.ReleaseCapabilities,
    auto: policy.AutoPolicy,
    history: route.RouteHistory,
    acl: ipc.AccessControl,
    queue: *ipc.BoundedQueue,
    access_log: []const u8,
    observation_path: []const u8,
    timeline_dir: []const u8,
    topology_path: []const u8,
    apply_spool_dir: []const u8,
    root_projection_path: []const u8,
    rillml_root: []const u8,
    delivery_file: []const u8,
    ops_report: op_mod.RecoverReport,
    recovery_required: bool,
    last_code: []const u8 = "",

    /// Allocator for anything owned by the request currently being served
    /// (the worker's arena), falling back to the process allocator outside a
    /// request. See util.scratch.
    fn reqAlloc(self: *RuntimeService) Allocator {
        _ = self;
        return util.scratch();
    }

    /// The service object itself is the owner of every long-lived reference
    /// (audit log, operation WAL, closed ledger). It is allocated first and
    /// never copied, so `&self.state.ledger` stays valid for the whole process
    /// lifetime (a copy of a stack-local RuntimeState left the WAL pointing at
    /// a dead frame).
    pub fn init(alloc: Allocator, cfg: Config) !*RuntimeService {
        // Parameter bounds are validated once, at the trust boundary: a
        // negative or overflowing limit would otherwise disable a safety
        // bound silently (RX-E).
        if (cfg.max_pending < 0) return error.BadConfig;
        if (cfg.max_completed < 0 or cfg.max_concurrency == 0 or cfg.max_concurrency > ipc.MAX_WORKERS) return error.BadConfig;
        if (cfg.replay_protection_seconds < 0) return error.BadConfig;
        if (cfg.ledger_max_entries < 0 or (cfg.ledger_max_bytes orelse 0) < 0) return error.BadConfig;
        try fs.mkdirp(cfg.state_root);
        const self = try alloc.create(RuntimeService);
        const state_path = try joinPath(alloc, cfg.state_root, "runtime-state.json");
        const ledger_dir = try joinPath(alloc, cfg.state_root, "closed-ledger");
        const audit_dir = try joinPath(alloc, cfg.state_root, "audit");
        const ops_dir = try joinPath(alloc, cfg.state_root, "operations");
        self.alloc = alloc;
        self.cfg = cfg;
        self.state = try state_mod.RuntimeState.init(
            alloc,
            state_path,
            cfg.max_completed,
            ledger_dir,
            cfg.ledger_max_entries,
            cfg.ledger_max_bytes orelse 0,
            cfg.replay_protection_seconds,
        );
        self.state.max_pending = cfg.max_pending;
        self.audit = try audit_mod.AuditLog.initLazy(alloc, audit_dir);
        self.ops = try op_mod.OperationLog.init(alloc, ops_dir, self.audit, &self.state.ledger);
        const ops_report = try self.ops.recover();
        const observation_path = cfg.observation_path orelse (util.getenv("RILL_OBSERVATION_PATH") orelse "/var/lib/rill-xray-agent-xray/status/xray-observation.json");
        const timeline_dir = cfg.timeline_dir orelse (util.getenv("RILL_TIMELINE_DIR") orelse "/var/lib/rill-xray-agent-xray/history");
        const topology_path = cfg.topology_path orelse (util.getenv("RILL_TOPOLOGY_PATH") orelse "/var/lib/rill-xray-agent-xray/status/route-topology.json");
        const projection_path = cfg.root_policy_projection_path orelse (util.getenv("RILL_ROOT_POLICY_PROJECTION") orelse policy.DEFAULT_PROJECTION_PATH);
        const rillml_root = cfg.rillml_root orelse (util.getenv("RILLML_ROOT") orelse "/var/lib/rill-xray-agent-rillml");
        const auto_path = cfg.auto_policy_path orelse try joinPath(alloc, cfg.state_root, "auto-policy.json");
        const history_path = cfg.route_history_path orelse try joinPath(alloc, cfg.state_root, "route-history.jsonl");
        const spool = cfg.apply_spool_dir orelse (util.getenv("RILL_APPLY_SPOOL_DIR") orelse "/var/spool/rill-xray-agent-apply");

        var allowed_list = std.array_list.Managed(u32).init(alloc);
        try allowed_list.appendSlice(cfg.allowed_uids);
        if (cfg.default_uid) |u| try allowed_list.append(u);
        const acl = ipc.AccessControl.init(if (cfg.allow_open) null else try allowed_list.toOwnedSlice());

        // An unreadable root transaction tree is NOT an empty tree. The
        // unprivileged Runtime must fail closed at startup if it cannot even
        // classify privileged host recovery state.
        const tx_scan = health_mod.scanTransactions(alloc, cfg.txn_root, null) catch null;
        const recovery_required = if (tx_scan) |t|
            (util.getInt(t, "incomplete") orelse 0) != 0 or (util.getInt(t, "unsafe") orelse 0) != 0
        else
            true;
        const queue = try alloc.create(ipc.BoundedQueue);
        queue.* = ipc.BoundedQueue.init(cfg.max_concurrency);

        self.events = journal_mod.EventJournal.init(alloc, timeline_dir);
        self.release = try policy.ReleaseCapabilities.load(alloc, cfg.release_capabilities_path);
        self.auto = try policy.AutoPolicy.load(alloc, auto_path, .{}, null);
        self.history = try route.RouteHistory.init(alloc, history_path);
        self.acl = acl;
        self.queue = queue;
        self.access_log = try joinPath(alloc, cfg.state_root, "access-log.jsonl");
        self.observation_path = try alloc.dupe(u8, observation_path);
        self.timeline_dir = try alloc.dupe(u8, timeline_dir);
        self.topology_path = try alloc.dupe(u8, topology_path);
        self.apply_spool_dir = try alloc.dupe(u8, spool);
        self.root_projection_path = try alloc.dupe(u8, projection_path);
        self.rillml_root = try alloc.dupe(u8, rillml_root);
        self.delivery_file = try std.fmt.allocPrint(alloc, "{s}/delivery/route-delivery.json", .{cfg.state_root});
        self.ops_report = ops_report;
        self.recovery_required = recovery_required;
        self.last_code = "";
        return self;
    }

    // ------------------------------------------------------------ envelopes

    fn envelopeOk(self: *RuntimeService, rid: []const u8, result: util.Value) !util.Value {
        var o = util.objAlloc(self.reqAlloc());
        try util.putInt(&o, "schemaVersion", 3);
        try util.putStr(&o, "requestId", rid);
        try util.putBool(&o, "ok", true);
        try util.put(&o, "result", result);
        return o;
    }

    fn envelopeErr(self: *RuntimeService, rid: []const u8, diag: Diag) !util.Value {
        var o = util.objAlloc(self.reqAlloc());
        try util.putInt(&o, "schemaVersion", 3);
        try util.putStr(&o, "requestId", rid);
        try util.putBool(&o, "ok", false);
        var e = util.objAlloc(self.reqAlloc());
        try util.putStr(&e, "code", diag.code);
        try util.putStr(&e, "message", truncate(diag.message, 512));
        try util.put(&o, "error", e);
        return o;
    }

    /// `arena` is owned by the caller and MUST outlive serialization of the
    /// returned envelope: result values legitimately reference request-scoped
    /// slices (mode strings, decision ids, parsed route inputs). Freeing it
    /// inside handle() leaves the response pointing at freed memory.
    pub fn handle(self: *RuntimeService, arena: *std.heap.ArenaAllocator, envelope: util.Value, peer_uid: ?u32) !util.Value {
        const previous = util.setScratch(arena.allocator());
        defer _ = util.setScratch(previous);
        var diag = Diag{};
        const rid = blk: {
            if (util.getStr(envelope, "requestId")) |r| {
                if (r.len > 0) break :blk r;
            }
            break :blk try uuid4(self.reqAlloc());
        };
        const result = self.dispatch(envelope, peer_uid, &diag, arena) catch |err| {
            if (err != error.ServiceFailure and diag.message.len == 0) {
                diag = self.mapError(err, &diag);
            }
            return self.envelopeErr(rid, diag);
        };
        return self.envelopeOk(rid, result);
    }

    fn mapError(self: *RuntimeService, err: anyerror, diag: *Diag) Diag {
        _ = self;
        if (diag.message.len > 0) return diag.*;
        return switch (err) {
            error.OutOfMemory => .{ .code = "contractViolation", .message = "out of memory" },
            error.RecoveryRequired => .{ .code = "recoveryRequired", .message = "unfinished operation(s) pending; state mutation fenced until recovery completes" },
            error.OperationError => .{ .code = "operationError", .message = "operation failed" },
            error.MigrationError => .{ .code = "migrationError", .message = "state migration failed" },
            error.ContractViolation => .{ .code = "contractViolation", .message = "state contract violation" },
            error.DecisionIdentityConflict => .{ .code = "contractViolation", .message = "decision ID different identity" },
            error.LedgerFull => .{ .code = "contractViolation", .message = "closed ledger corrupt" },
            error.InvalidTopology => .{ .code = "contractViolation", .message = "route topology invalid" },
            else => .{ .code = "contractViolation", .message = "request failed" },
        };
    }

    fn dispatch(self: *RuntimeService, e: util.Value, uid: ?u32, diag: *Diag, arena: *std.heap.ArenaAllocator) !util.Value {
        const a = arena.allocator();
        const m = util.getStr(e, "method") orelse return fail(diag, "contractViolation", "invalid envelope/method");
        const sv = util.getInt(e, "schemaVersion") orelse -1;
        if (sv != 3 or !inList(&ALLOWED_METHODS, m)) return fail(diag, "contractViolation", "invalid envelope/method");
        const body = util.get(e, "body") orelse util.objAlloc(a);
        if (!util.isObj(body)) return fail(diag, "contractViolation", "invalid envelope/method");

        if (util.eql(m, "health")) return self.healthStatus();
        if (util.eql(m, "metrics")) return self.metrics();
        if (util.eql(m, "mode")) return self.methodMode(body, uid, diag);
        if (util.eql(m, "config")) return self.methodConfig();
        if (util.eql(m, "register")) return self.methodRegister(body, uid, diag);
        if (util.eql(m, "rootResult")) return self.methodRootResult(body, diag);
        if (util.eql(m, "feedback")) return self.methodFeedback(body, diag);
        if (util.eql(m, "inspect")) return self.methodInspect(body);
        if (util.eql(m, "snapshot")) return self.snapshot(null);
        if (util.eql(m, "timeline")) return self.methodTimeline(body);
        if (util.eql(m, "diagnose")) return self.methodDiagnose(uid, diag, arena);
        if (util.eql(m, "routeStatus")) return self.routeStatus();
        if (util.eql(m, "routeStage")) return self.methodRouteStage(body, uid, diag);
        if (util.eql(m, "routePlan")) return self.methodRoutePlan(body, diag, arena);
        if (util.eql(m, "routeApprove")) return self.methodRouteApprove(body, uid, diag, arena);
        if (util.eql(m, "routeReject")) return self.methodRouteReject(body, uid, diag, arena);
        if (util.eql(m, "routeHistory")) return self.methodRouteHistory(body);
        if (util.eql(m, "autoStatus")) return self.autoStatus();
        if (util.eql(m, "autoConfirm")) return self.methodAutoConfirm(uid, diag);
        if (util.eql(m, "autoProduce")) return self.methodAutoProduce(uid, diag, arena);
        if (util.eql(m, "rillmlStatus")) return self.rillmlStatus();
        return self.state.load();
    }

    // ------------------------------------------------------------ operations

    fn execValue(self: *RuntimeService, r: op_mod.ExecResult) !util.Value {
        var o = util.objAlloc(self.reqAlloc());
        if (r.operation_id) |id| try util.putStr(&o, "operationId", id) else try util.put(&o, "operationId", .null);
        try util.put(&o, "result", r.result);
        if (r.audit_event_hash) |h| try util.putStr(&o, "auditEventHash", h) else try util.put(&o, "auditEventHash", .null);
        return o;
    }

    fn execute(self: *RuntimeService, kind: []const u8, cb: op_mod.Callback, ctx: ?*anyopaque, event_type: []const u8, details: util.Value, actor: []const u8) !op_mod.ExecResult {
        return self.ops.execute(kind, self.state.path, try self.state.empty(), cb, ctx, event_type, details, "system", actor, util.nowSeconds());
    }

    const RegisterCtx = struct {
        svc: *RuntimeService,
        decision_id: []const u8,
        capability: []const u8,
        generation: i64,
        created: i64,
        diag: *Diag,
    };

    fn txRegister(c: ?*anyopaque, s: *util.Value) anyerror!op_mod.TxOutcome {
        const ctx: *RegisterCtx = @ptrCast(@alignCast(c.?));
        const svc = ctx.svc;
        const ident = try state_mod.identityObject(svc.reqAlloc(), ctx.capability, ctx.decision_id, ctx.generation, ctx.created);
        const pending = state_mod.RuntimeState.pendingMap(s);
        const completed = state_mod.RuntimeState.completedMap(s);
        var existing: ?util.Value = null;
        if (pending.get(ctx.decision_id)) |v| existing = util.get(v, "identity");
        if (existing == null) {
            if (completed.get(ctx.decision_id)) |v| existing = util.get(v, "identity");
        }
        if (existing) |ex| {
            if (state_mod.valueEqual(svc.alloc, ex, ident)) {
                return txResult(svc, .{ .string = "idempotent" });
            }
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "decision ID different identity";
            return error.TxAbort;
        }
        const tomb = svc.state.ledger.get(ctx.decision_id) catch {
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "closed ledger corrupt";
            return error.TxAbort;
        };
        if (tomb) |t| {
            if (util.getBool(t, "corrupt") orelse false) {
                ctx.diag.code = "contractViolation";
                ctx.diag.message = "closed ledger corrupt";
                return error.TxAbort;
            }
            const ih = util.getStr(t, "identityHash") orelse "";
            const want = try util.digestHex(svc.reqAlloc(), ident);
            if (util.eql(ih, &want)) return txResult(svc, .{ .string = "idempotent" });
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "decision ID different identity";
            return error.TxAbort;
        }
        var entry = util.objAlloc(svc.reqAlloc());
        try util.put(&entry, "identity", ident);
        try util.put(&entry, "rootResult", .null);
        try util.putInt(&entry, "registeredAtEpochSeconds", util.nowSeconds());
        // Bounded admission (RX-E): a full registry rejects NEW identities with
        // a diagnosable error instead of evicting an unresolved decision. The
        // idempotency checks above run first, so retrying an already-registered
        // identity still succeeds at capacity, and root results/feedback for
        // existing decisions keep working.
        if (svc.state.max_pending > 0 and pending.count() >= @as(usize, @intCast(svc.state.max_pending))) {
            ctx.diag.code = "pendingCapacityExhausted";
            ctx.diag.message = "pending decision registry is full";
            return error.TxAbort;
        }
        // The pending map itself lives in the request arena, so its key must
        // too: a process-allocated key here was never freed (one per register).
        try pending.put(svc.reqAlloc(), try svc.reqAlloc().dupe(u8, ctx.decision_id), entry);
        return txResult(svc, .{ .string = "registered" });
    }

    fn txResult(svc: *RuntimeService, status: util.Value) op_mod.TxOutcome {
        var r = util.objAlloc(svc.reqAlloc());
        util.put(&r, "status", status) catch {};
        return .{ .result = r, .idempotent = status == .string and util.eql(status.string, "idempotent") };
    }

    fn registerDecision(self: *RuntimeService, decision_id: []const u8, capability: []const u8, generation: i64, created: i64, actor: []const u8, diag: *Diag) !util.Value {
        var ctx = RegisterCtx{ .svc = self, .decision_id = decision_id, .capability = capability, .generation = generation, .created = created, .diag = diag };
        var details = util.objAlloc(self.reqAlloc());
        try util.putStr(&details, "decisionId", try self.reqAlloc().dupe(u8, decision_id));
        const r = self.execute("register", txRegister, &ctx, "decision.registered", details, actor) catch |err| {
            if (err == error.OperationError and diag.message.len > 0) return error.ServiceFailure;
            return err;
        };
        return self.execValue(r);
    }

    fn methodRegister(self: *RuntimeService, body: util.Value, uid: ?u32, diag: *Diag) !util.Value {
        const did = util.getStr(body, "decisionId") orelse return fail(diag, "contractViolation", "missing decisionId");
        const cap = util.getStr(body, "capability") orelse return fail(diag, "contractViolation", "missing capability");
        const gen = util.getInt(body, "modelGeneration") orelse return fail(diag, "contractViolation", "missing modelGeneration");
        const created = util.getInt(body, "createdAtEpochSeconds") orelse return fail(diag, "contractViolation", "missing createdAtEpochSeconds");
        return self.registerDecision(did, cap, gen, created, try actorId(self.reqAlloc(), uid), diag);
    }

    const RootResultCtx = struct {
        svc: *RuntimeService,
        did: []const u8,
        projection: util.Value,
        diag: *Diag,
    };

    fn txRootResult(c: ?*anyopaque, s: *util.Value) anyerror!op_mod.TxOutcome {
        const ctx: *RootResultCtx = @ptrCast(@alignCast(c.?));
        const svc = ctx.svc;
        const pending = state_mod.RuntimeState.pendingMap(s);
        const p = pending.getPtr(ctx.did) orelse {
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "unknown pending decision";
            return error.TxAbort;
        };
        if (util.get(p.*, "rootResult")) |old| {
            if (old != .null) {
                if (state_mod.valueEqual(svc.alloc, old, ctx.projection)) return txResult(svc, .{ .string = "idempotent" });
                ctx.diag.code = "contractViolation";
                ctx.diag.message = "conflicting result";
                return error.TxAbort;
            }
        }
        try p.object.put(util.scratch(), "rootResult", ctx.projection);
        return txResult(svc, .{ .string = "committed" });
    }

    fn methodRootResult(self: *RuntimeService, body: util.Value, diag: *Diag) !util.Value {
        const did = util.getStr(body, "decisionId") orelse return fail(diag, "contractViolation", "missing decisionId");
        const raw = util.get(body, "result") orelse return fail(diag, "rootResultViolation", "missing result");
        const projection = payload.sanitizeRootResult(self.reqAlloc(), raw) catch |err| {
            return fail(diag, "rootResultViolation", rootResultMessage(err));
        };
        var ctx = RootResultCtx{ .svc = self, .did = did, .projection = projection, .diag = diag };
        var details = util.objAlloc(self.reqAlloc());
        try util.putStr(&details, "decisionId", try self.reqAlloc().dupe(u8, did));
        const r = self.execute("rootResult", txRootResult, &ctx, "decision.root_result", details, "runtime") catch |err| {
            if (err == error.OperationError and diag.message.len > 0) return error.ServiceFailure;
            return err;
        };
        return self.execValue(r);
    }

    const FeedbackCtx = struct {
        svc: *RuntimeService,
        body: util.Value,
        diag: *Diag,
    };

    fn txFeedback(c: ?*anyopaque, s: *util.Value) anyerror!op_mod.TxOutcome {
        const ctx: *FeedbackCtx = @ptrCast(@alignCast(c.?));
        const svc = ctx.svc;
        // The transaction state and returned result live only for this
        // request (operation.execute serializes them before the arena is
        // released). Allocating them from the process allocator leaked the
        // whole sanitized payload on every feedback call.
        const ra = svc.reqAlloc();
        const did = util.getStr(ctx.body, "decisionId") orelse {
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "missing decisionId";
            return error.TxAbort;
        };
        const pending = state_mod.RuntimeState.pendingMap(s);
        const completed = state_mod.RuntimeState.completedMap(s);
        const p = pending.get(did);
        const comp = completed.get(did);
        const tomb = svc.state.ledger.get(did) catch {
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "closed ledger corrupt";
            return error.TxAbort;
        };
        if (p == null and comp == null and tomb == null) {
            ctx.diag.code = "unknownDecision";
            ctx.diag.message = "feedback unknown decision";
            return error.TxAbort;
        }
        var capability: []const u8 = "";
        var generation: i64 = 0;
        if (p) |pv| {
            if (util.get(pv, "identity")) |ident| {
                capability = util.getStr(ident, "capability") orelse "";
                generation = util.getInt(ident, "modelGeneration") orelse 0;
            }
        } else if (comp) |cv| {
            if (util.get(cv, "identity")) |ident| {
                capability = util.getStr(ident, "capability") orelse "";
                generation = util.getInt(ident, "modelGeneration") orelse 0;
            }
        } else if (tomb) |tv| {
            capability = util.getStr(tv, "capability") orelse util.getStr(ctx.body, "capability") orelse "";
            generation = util.getInt(tv, "modelGeneration") orelse util.getInt(ctx.body, "modelGeneration") orelse 0;
        }
        var canonical = util.objAlloc(ra);
        var bit = ctx.body.object.iterator();
        while (bit.next()) |be| try canonical.object.put(util.scratch(), be.key_ptr.*, be.value_ptr.*);
        try canonical.object.put(util.scratch(), "capability", .{ .string = capability });
        try canonical.object.put(util.scratch(), "modelGeneration", .{ .integer = generation });
        const psha = try util.digestHex(ra, canonical);
        if (comp) |cv| {
            const existing = util.getStr(cv, "payloadSha256") orelse "";
            if (util.eql(existing, &psha)) {
                var r = util.objAlloc(ra);
                try util.putStr(&r, "status", "idempotent");
                try util.putBool(&r, "accepted", true);
                return .{ .result = r, .idempotent = true };
            }
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "conflicting completed feedback";
            return error.TxAbort;
        }
        if (tomb) |tv| {
            if (util.getBool(tv, "corrupt") orelse false) {
                ctx.diag.code = "contractViolation";
                ctx.diag.message = "closed ledger corrupt";
                return error.TxAbort;
            }
            if (util.eql(util.getStr(tv, "payloadHash") orelse "", &psha)) {
                var r = util.objAlloc(ra);
                try util.putStr(&r, "status", "idempotent");
                try util.putBool(&r, "accepted", true);
                return .{ .result = r, .idempotent = true };
            }
            ctx.diag.code = "contractViolation";
            ctx.diag.message = "conflicting closed feedback";
            return error.TxAbort;
        }
        const pv = p.?;
        if (util.eql(capability, "route")) {
            const rr = util.get(pv, "rootResult");
            if (rr == null or rr.? == .null) {
                ctx.diag.code = "contractViolation";
                ctx.diag.message = "feedback before root result";
                return error.TxAbort;
            }
        }
        const payload_meta = if (util.eql(capability, "doctor"))
            payload.sanitizeDoctorFeedback(ra, canonical) catch {
                ctx.diag.code = "contractViolation";
                ctx.diag.message = "invalid doctor feedback payload";
                return error.TxAbort;
            }
        else
            payload.sanitizePayload(ra, canonical) catch {
                ctx.diag.code = "contractViolation";
                ctx.diag.message = "invalid feedback payload";
                return error.TxAbort;
            };
        var entry = util.objAlloc(ra);
        if (util.get(pv, "identity")) |ident| try util.put(&entry, "identity", ident);
        try util.put(&entry, "payloadMeta", payload_meta);
        try util.putStr(&entry, "payloadSha256", try ra.dupe(u8, &psha));
        try util.putInt(&entry, "acceptedAtEpochSeconds", util.nowSeconds());
        try completed.put(ra, try ra.dupe(u8, did), entry);
        _ = pending.orderedRemove(did);
        var mutations = util.arrAlloc(ra);
        while (completed.count() > @as(usize, @intCast(svc.state.max_completed))) {
            var keys = std.array_list.Managed([]const u8).init(ra);
            var kit = completed.iterator();
            while (kit.next()) |ke| try keys.append(ke.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);
            const evicted = keys.items[0];
            const ev = completed.get(evicted).?;
            _ = completed.orderedRemove(evicted);
            var m = util.objAlloc(ra);
            try util.putStr(&m, "type", "putClosedDecision");
            const did_hash = try util.digestHex(ra, .{ .string = try ra.dupe(u8, evicted) });
            try util.putStr(&m, "decisionIdHash", try ra.dupe(u8, &did_hash));
            if (util.get(ev, "identity")) |ident| {
                const ih = try util.digestHex(ra, ident);
                try util.putStr(&m, "identityHash", try ra.dupe(u8, &ih));
                if (util.get(ident, "capability")) |capv| try util.put(&m, "capability", capv);
                if (util.get(ident, "modelGeneration")) |g| try util.put(&m, "modelGeneration", g);
            }
            try util.put(&m, "payloadHash", util.get(ev, "payloadSha256") orelse .null);
            try util.put(&m, "closedAtEpochSeconds", util.get(ev, "acceptedAtEpochSeconds") orelse .null);
            try util.append(&mutations, m);
        }
        var r = util.objAlloc(ra);
        try util.putStr(&r, "status", "accepted");
        try util.putBool(&r, "accepted", true);
        try util.put(&r, "pendingLedgerMutations", mutations);
        return .{ .result = r, .pending_ledger = mutations };
    }

    fn methodFeedback(self: *RuntimeService, body: util.Value, diag: *Diag) !util.Value {
        const did = util.getStr(body, "decisionId") orelse return fail(diag, "contractViolation", "missing decisionId");
        var ctx = FeedbackCtx{ .svc = self, .body = body, .diag = diag };
        var details = util.objAlloc(self.reqAlloc());
        try util.putStr(&details, "decisionId", try self.reqAlloc().dupe(u8, did));
        const r = self.execute("feedback", txFeedback, &ctx, "decision.feedback", details, "runtime") catch |err| {
            if (err == error.OperationError and diag.message.len > 0) return error.ServiceFailure;
            return err;
        };
        return self.execValue(r);
    }

    // ------------------------------------------------------------- requests

    fn methodMode(self: *RuntimeService, body: util.Value, uid: ?u32, diag: *Diag) !util.Value {
        const mode = util.getStr(body, "mode") orelse return fail(diag, "contractViolation", "invalid mode");
        if (!inList(&[_][]const u8{ "normal", "observe-only", "safe-disabled" }, mode)) return fail(diag, "contractViolation", "invalid mode");
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "mode requires privileged peer");
        const ModeCtx = struct {
            svc: *RuntimeService,
            mode: []const u8,
        };
        const txMode = struct {
            fn tx(c: ?*anyopaque, s: *util.Value) anyerror!op_mod.TxOutcome {
                const ctx: *ModeCtx = @ptrCast(@alignCast(c.?));
                try s.object.put(util.scratch(), "mode", .{ .string = ctx.mode });
                try s.object.put(util.scratch(), "routeAssistEnabled", .{ .bool = false });
                try s.object.put(util.scratch(), "boundedAutoAllowed", .{ .bool = false });
                var r = util.objAlloc(ctx.svc.reqAlloc());
                try util.putStr(&r, "mode", ctx.mode);
                try util.put(&r, "routeStage", util.get(s.*, "routeStage") orelse .{ .string = "observe" });
                return .{ .result = r };
            }
        }.tx;
        var ctx = ModeCtx{ .svc = self, .mode = mode };
        var details = util.objAlloc(self.reqAlloc());
        try util.putStr(&details, "mode", mode);
        const r = try self.execute("mode", txMode, &ctx, "runtime.mode.changed", details, try actorId(self.reqAlloc(), uid));
        return self.execValue(r);
    }

    fn methodConfig(self: *RuntimeService) !util.Value {
        const s = try self.state.load();
        const status = try self.routeStatusWith(s);
        const effective = try self.effectiveRoute(status);
        var o = util.objAlloc(self.reqAlloc());
        try util.put(&o, "mode", util.get(s, "mode") orelse .null);
        try util.put(&o, "routeStage", util.get(s, "routeStage") orelse .{ .string = "observe" });
        try util.put(&o, "routeAssistEnabled", effective.object.get("routeAssistEnabled").?);
        try util.put(&o, "boundedAutoAllowed", effective.object.get("boundedAutoAllowed").?);
        try util.put(&o, "routeStatus", status);
        return o;
    }

    fn methodInspect(self: *RuntimeService, body: util.Value) !util.Value {
        var s = try self.state.load();
        var o = util.objAlloc(self.reqAlloc());
        const did = util.getStr(body, "decisionId");
        if (did == null) {
            // Python: s['pending'].get(None) -> None for every projection.
            try util.put(&o, "pending", .null);
            try util.put(&o, "completed", .null);
            try util.put(&o, "closed", .null);
            return o;
        }
        const pending = state_mod.RuntimeState.pendingMap(&s);
        const completed = state_mod.RuntimeState.completedMap(&s);
        if (pending.get(did.?)) |v| try util.put(&o, "pending", v) else try util.put(&o, "pending", .null);
        if (completed.get(did.?)) |v| try util.put(&o, "completed", v) else try util.put(&o, "completed", .null);
        const closed = try self.state.ledger.get(did.?);
        if (closed) |v| try util.put(&o, "closed", v) else try util.put(&o, "closed", .null);
        return o;
    }

    fn methodTimeline(self: *RuntimeService, body: util.Value) !util.Value {
        var limit = util.getInt(body, "limit") orelse 50;
        if (limit < 1) limit = 1;
        if (limit > 200) limit = 200;
        var o = util.objAlloc(self.reqAlloc());
        if (!fs.isDirNoFollow(self.timeline_dir)) {
            try util.putBool(&o, "available", false);
            try util.putStr(&o, "integrity", "missing");
            try util.put(&o, "events", util.arrAlloc(self.reqAlloc()));
            return o;
        }
        const events = self.events.read(@intCast(limit)) catch {
            try util.putBool(&o, "available", false);
            try util.putStr(&o, "integrity", "corrupt");
            try util.put(&o, "events", util.arrAlloc(self.reqAlloc()));
            return o;
        };
        var projected = util.arrAlloc(self.reqAlloc());
        for (events) |ev| try util.append(&projected, try self.projectEvent(ev));
        try util.putBool(&o, "available", true);
        try util.putStr(&o, "integrity", "valid");
        try util.put(&o, "events", projected);
        return o;
    }

    fn projectEvent(self: *RuntimeService, e: util.Value) !util.Value {
        var o = util.objAlloc(self.reqAlloc());
        try util.put(&o, "sequence", util.get(e, "sequence") orelse .null);
        try util.put(&o, "eventId", util.get(e, "eventId") orelse .null);
        try util.put(&o, "eventType", util.get(e, "eventType") orelse .null);
        try util.put(&o, "component", util.get(e, "component") orelse .null);
        try util.put(&o, "capturedAtEpochSeconds", util.get(e, "capturedAtEpochSeconds") orelse .null);
        const facts = util.get(e, "facts") orelse util.objAlloc(self.reqAlloc());
        try util.put(&o, "facts", facts);
        return o;
    }

    fn methodDiagnose(self: *RuntimeService, uid: ?u32, diag: *Diag, arena: *std.heap.ArenaAllocator) !util.Value {
        _ = arena;
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "diagnose requires privileged peer");
        const obs = try self.readObservation();
        var recent = util.arrAlloc(self.reqAlloc());
        var timeline_status: []const u8 = "missing";
        if (fs.isDirNoFollow(self.timeline_dir)) {
            const evs = self.events.read(MAX_DIAGNOSE_TIMELINE_EVENTS) catch {
                timeline_status = "corrupt";
                return self.diagnoseWith(obs, recent, timeline_status, uid, diag);
            };
            timeline_status = "available";
            for (evs) |ev| try util.append(&recent, ev);
        }
        return self.diagnoseWith(obs, recent, timeline_status, uid, diag);
    }

    fn diagnoseWith(self: *RuntimeService, obs: ?util.Value, recent: util.Value, timeline_status: []const u8, uid: ?u32, diag: *Diag) !util.Value {
        const health_v = try self.healthStatus();
        var doc = doctor_mod.Doctor.init(self.reqAlloc(), obs, recent, health_v, util.nowSeconds(), timeline_status);
        const result = try doc.diagnose();
        const did = util.getStr(result, "diagnosisId") orelse return fail(diag, "doctorError", "diagnosis id missing");
        const gen = util.getInt(result, "engineGeneration") orelse 0;
        var evidence_epoch: i64 = 0;
        if (util.get(result, "evidence")) |ev| {
            evidence_epoch = util.getInt(ev, "observationCapturedAtEpochSeconds") orelse 0;
        }
        _ = self.registerDecision(did, "doctor", gen, evidence_epoch, try actorId(self.reqAlloc(), uid), diag) catch |err| {
            return err;
        };
        return result;
    }

    fn methodRouteStage(self: *RuntimeService, body: util.Value, uid: ?u32, diag: *Diag) !util.Value {
        const stage = util.getStr(body, "stage") orelse return fail(diag, "contractViolation", "invalid route stage");
        if (!inList(&[_][]const u8{ "observe", "assist", "auto" }, stage)) return fail(diag, "contractViolation", "invalid route stage");
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "routeStage requires privileged peer");
        const Ctx = struct {
            svc: *RuntimeService,
            stage: []const u8,
        };
        const tx = struct {
            fn run(c: ?*anyopaque, s: *util.Value) anyerror!op_mod.TxOutcome {
                const ctx: *Ctx = @ptrCast(@alignCast(c.?));
                try s.object.put(util.scratch(), "routeStage", .{ .string = ctx.stage });
                if (util.eql(ctx.stage, "auto")) try s.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .null);
                var r = util.objAlloc(ctx.svc.reqAlloc());
                try util.putStr(&r, "routeStage", ctx.stage);
                return .{ .result = r };
            }
        }.run;
        var ctx = Ctx{ .svc = self, .stage = stage };
        var details = util.objAlloc(self.reqAlloc());
        try util.putStr(&details, "stage", stage);
        const r = try self.execute("routeStage", tx, &ctx, "route.stage.changed", details, try actorId(self.reqAlloc(), uid));
        var out = try self.execValue(r);
        const status = try self.routeStatus();
        try out.object.put(util.scratch(), "effective", util.get(status, "effectiveStage") orelse .{ .string = "observe" });
        return out;
    }

    // ----------------------------------------------------------- route status

    fn observationStatus(self: *RuntimeService) !util.Value {
        const obs = try self.readObservation();
        var o = util.objAlloc(self.reqAlloc());
        if (obs == null or !util.isObj(obs.?)) {
            try util.putBool(&o, "present", false);
            try util.putBool(&o, "fresh", false);
            try util.putBool(&o, "integrityValid", false);
            return o;
        }
        const captured = util.getInt(obs.?, "capturedAtEpochSeconds");
        const delta = if (captured) |c| util.nowSeconds() - c else -1;
        try util.putBool(&o, "present", true);
        try util.putBool(&o, "fresh", captured != null and delta >= 0 and delta <= OBSERVATION_FRESHNESS_SECONDS);
        try util.putBool(&o, "integrityValid", true);
        return o;
    }

    fn timelineStatus(self: *RuntimeService) !util.Value {
        var o = util.objAlloc(self.reqAlloc());
        if (!fs.isDirNoFollow(self.timeline_dir)) {
            try util.putBool(&o, "integrityValid", false);
            try util.putStr(&o, "status", "missing");
            return o;
        }
        _ = self.events.read(1) catch {
            try util.putBool(&o, "integrityValid", false);
            try util.putStr(&o, "status", "corrupt");
            return o;
        };
        try util.putBool(&o, "integrityValid", true);
        try util.putStr(&o, "status", "valid");
        return o;
    }

    fn routeStatus(self: *RuntimeService) !util.Value {
        const s = try self.state.load();
        return self.routeStatusWith(s);
    }

    fn routeStatusWith(self: *RuntimeService, s: util.Value) !util.Value {
        const obs = try self.observationStatus();
        const tl = try self.timelineStatus();
        var mode: []const u8 = util.getStr(s, "mode") orelse "observe-only";
        var configured: []const u8 = util.getStr(s, "routeStage") orelse "observe";
        if (try self.rootPolicyGates(false)) |g| {
            mode = g.mode;
            configured = g.route_stage;
        }
        const h = try self.healthStatus();
        const inputs = policy.RouteInputs{
            .mode = mode,
            .configured_stage = configured,
            .health_ready = util.eql(util.getStr(h, "status") orelse "", "ready"),
            .recovery_required = self.recovery_required,
            .observation_fresh = util.getBool(obs, "fresh") orelse false,
            .observation_integrity_valid = util.getBool(obs, "integrityValid") orelse false,
            .timeline_integrity_valid = util.getBool(tl, "integrityValid") orelse false,
        };
        const d = try policy.evaluateRoute(self.reqAlloc(), &self.release, inputs);
        var o = util.objAlloc(self.reqAlloc());
        try util.putBool(&o, "supported", self.release.isSupported("routeAssist") or self.release.isSupported("boundedAuto"));
        try util.putBool(&o, "released", self.release.isReleased("routeAssist") or self.release.isReleased("boundedAuto"));
        var ra = util.objAlloc(self.reqAlloc());
        try util.putBool(&ra, "supported", self.release.isSupported("routeAssist"));
        try util.putBool(&ra, "released", self.release.isReleased("routeAssist"));
        var ba = util.objAlloc(self.reqAlloc());
        try util.putBool(&ba, "supported", self.release.isSupported("boundedAuto"));
        try util.putBool(&ba, "released", self.release.isReleased("boundedAuto"));
        try util.put(&o, "routeAssist", ra);
        try util.put(&o, "boundedAuto", ba);
        try util.putStr(&o, "configuredStage", configured);
        inline for (.{ "effectiveStage", "canPlan", "canManualApprove", "canManualApply", "canAutoApply", "shadowWouldApply", "blockedBy" }) |key| {
            try o.object.put(util.scratch(), key, d.object.get(key).?);
        }
        try util.putBool(&o, "shadowEnabled", true);
        try util.putStr(&o, "mode", mode);
        return o;
    }

    fn effectiveRoute(self: *RuntimeService, status: util.Value) !util.Value {
        const stage = util.getStr(status, "effectiveStage") orelse "observe";
        const ra = util.get(status, "routeAssist") orelse util.objAlloc(self.reqAlloc());
        const ba = util.get(status, "boundedAuto") orelse util.objAlloc(self.reqAlloc());
        const ra_released = util.getBool(ra, "released") orelse false;
        const ba_released = util.getBool(ba, "released") orelse false;
        var o = util.objAlloc(self.reqAlloc());
        try util.putBool(&o, "routeAssistEnabled", (util.eql(stage, "assist") or util.eql(stage, "auto")) and ra_released);
        try util.putBool(&o, "boundedAutoAllowed", util.eql(stage, "auto") and ba_released);
        return o;
    }

    // --------------------------------------------------------- root policy

    const Gates = struct {
        mode: []const u8,
        route_stage: []const u8,
        epoch: i64,
        auto_confirmed: bool = false,
        fusible_open: bool = false,
        fuse_open: bool = false,
        fuse_ack: bool = false,
        rate_limit_ok: bool = false,
        cooldown_ok: bool = false,
        mutations: i64 = 0,
        max_per_hour: i64 = 0,
        cooldown: i64 = 0,
        consec: i64 = 0,
        fuse_limit: i64 = 0,
        last_auto: i64 = 0,
    };

    fn readRootPolicy(self: *RuntimeService) !?util.Value {
        if (fs.isSymlink(self.root_projection_path)) return null;
        if (!fs.isRegularNoFollow(self.root_projection_path)) return null;
        var parsed = fs.readJson(self.reqAlloc(), self.root_projection_path) catch return null;
        defer parsed.deinit();
        if (!util.isObj(parsed.value)) return null;
        const pol = util.get(parsed.value, "policy") orelse return null;
        if (!util.isObj(pol)) return null;
        return try util.clone(self.reqAlloc(), parsed.value);
    }

    fn rootPolicyGates(self: *RuntimeService, need_auto: bool) !?Gates {
        const data = (try self.readRootPolicy()) orelse return null;
        const pol = util.get(data, "policy").?;
        const mode = util.getStr(pol, "mode") orelse return null;
        const stage = util.getStr(pol, "routeStage") orelse return null;
        if (!inList(&policy.MODES, mode) or !inList(&policy.ROUTE_STAGES, stage)) return null;
        const epoch = util.getInt(pol, "executionEpoch") orelse return null;
        if (epoch < 0) return null;
        var g = Gates{ .mode = try self.reqAlloc().dupe(u8, mode), .route_stage = try self.reqAlloc().dupe(u8, stage), .epoch = epoch };
        if (need_auto) {
            g.auto_confirmed = util.getBool(pol, "autoConfirmed") orelse false;
            g.fuse_open = util.getBool(pol, "fuseOpen") orelse false;
            g.fuse_ack = util.getBool(pol, "fuseAcknowledged") orelse false;
            g.max_per_hour = util.getInt(pol, "maxAutoMutationsPerHour") orelse 0;
            g.mutations = util.getInt(pol, "autoMutationsLastHour") orelse 0;
            g.cooldown = util.getInt(pol, "globalCooldownRemainingSeconds") orelse 0;
            g.consec = util.getInt(pol, "consecutiveRollbacks") orelse 0;
            g.fuse_limit = util.getInt(pol, "consecutiveRollbackFuseLimit") orelse 0;
            g.last_auto = util.getInt(pol, "lastAutoAtEpochSeconds") orelse 0;
            g.fusible_open = fusibleOpen(g.fuse_open, g.fuse_ack, g.consec, g.fuse_limit);
            g.rate_limit_ok = g.mutations < g.max_per_hour;
            g.cooldown_ok = g.cooldown <= 0;
        }
        return g;
    }

    fn concreteEval(self: *RuntimeService, plan: util.Value, operations: util.Value) !util.Value {
        const obs = try self.observationStatus();
        const tl = try self.timelineStatus();
        const gates = (try self.rootPolicyGates(true)) orelse {
            var o = util.objAlloc(self.reqAlloc());
            try util.putBool(&o, "canPlan", false);
            try util.putBool(&o, "canManualApprove", false);
            try util.putBool(&o, "canManualApply", false);
            try util.putBool(&o, "canAutoApply", false);
            try util.putBool(&o, "shadowWouldApply", false);
            try util.putStr(&o, "effectiveStage", "observe");
            var b = util.arrAlloc(self.reqAlloc());
            try util.append(&b, .{ .string = "root_policy_unavailable" });
            try util.put(&o, "blockedBy", b);
            return o;
        };
        var current_sha: []const u8 = "";
        var current_gen: i64 = 0;
        var rules = util.arrAlloc(self.reqAlloc());
        if (try self.readTopology()) |proj| {
            current_sha = blk: {
                if (util.getStr(proj, "wholeConfigSha256")) |x| {
                    if (x.len > 0) break :blk x;
                }
                break :blk util.getStr(proj, "wholeConfigSafeDigest") orelse "";
            };
            current_gen = util.getInt(proj, "configurationGeneration") orelse 0;
            rules = util.get(proj, "rules") orelse util.arrAlloc(self.reqAlloc());
        }
        const risk_low = util.eql(route.overallRisk(operations, rules), "low");
        var allowlisted = false;
        if (util.isArr(operations) and operations.array.items.len > 0) {
            allowlisted = true;
            for (operations.array.items) |op| {
                if (!util.isObj(op) or !inList(&route.AUTO_ROUTE_OPS, util.getStr(op, "op") orelse "")) {
                    allowlisted = false;
                    break;
                }
            }
        }
        const now = util.nowSeconds();
        const facts = policy.planFacts(plan, now, current_gen, current_sha, gates.epoch);
        const h = try self.healthStatus();
        const inputs = policy.RouteInputs{
            .mode = gates.mode,
            .configured_stage = gates.route_stage,
            .health_ready = util.eql(util.getStr(h, "status") orelse "", "ready"),
            .recovery_required = self.recovery_required,
            .observation_fresh = util.getBool(obs, "fresh") orelse false,
            .observation_integrity_valid = util.getBool(obs, "integrityValid") orelse false,
            .timeline_integrity_valid = util.getBool(tl, "integrityValid") orelse false,
            .plan_valid = facts.plan_valid,
            .plan_not_expired = facts.plan_not_expired,
            .generation_match = facts.generation_match,
            .config_hash_match = facts.config_hash_match,
            .execution_epoch_match = facts.execution_epoch_valid,
            .fusible_open = gates.fusible_open,
            .rate_limit_ok = gates.rate_limit_ok,
            .cooldown_ok = gates.cooldown_ok,
            .auto_confirmed = gates.auto_confirmed,
            .risk_auto_eligible = risk_low,
            .auto_allowlisted_op = allowlisted,
        };
        return policy.evaluateRoute(self.reqAlloc(), &self.release, inputs);
    }

    fn readTopology(self: *RuntimeService) !?util.Value {
        if (fs.isSymlink(self.topology_path)) return null;
        if (!fs.isRegularNoFollow(self.topology_path)) return null;
        var parsed = fs.readJson(self.reqAlloc(), self.topology_path) catch return null;
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v) or util.get(v, "rules") == null or !util.isArr(util.get(v, "rules").?)) return null;
        return try util.clone(self.reqAlloc(), v);
    }

    fn currentTopology(self: *RuntimeService) !util.Value {
        if (try self.readTopology()) |p| return p;
        var o = util.objAlloc(self.reqAlloc());
        try util.putInt(&o, "schemaVersion", 2);
        try util.putInt(&o, "capturedAtEpochSeconds", util.nowSeconds());
        try util.putInt(&o, "configurationGeneration", 0);
        try util.putStr(&o, "wholeConfigSha256", "");
        try util.putStr(&o, "wholeConfigSafeDigest", "");
        try util.putInt(&o, "routingRulesCount", 0);
        try util.put(&o, "rules", util.arrAlloc(self.reqAlloc()));
        return o;
    }

    fn routingRules(self: *RuntimeService) !util.Value {
        var o = util.objAlloc(self.reqAlloc());
        if (try self.readTopology()) |p| {
            try util.put(&o, "rules", util.get(p, "rules") orelse util.arrAlloc(self.reqAlloc()));
        } else {
            try util.put(&o, "rules", util.arrAlloc(self.reqAlloc()));
        }
        return o;
    }

    // ---------------------------------------------------------- route plans

    fn methodRoutePlan(self: *RuntimeService, body: util.Value, diag: *Diag, arena: *std.heap.ArenaAllocator) !util.Value {
        _ = arena;
        const status = try self.routeStatus();
        if (!(util.getBool(status, "canPlan") orelse false)) return fail(diag, "contractViolation", "route planning not available");
        const topology = try self.currentTopology();
        const sha = util.getStr(topology, "wholeConfigSha256") orelse "";
        if (sha.len == 0) return fail(diag, "topology_unavailable", "route topology projection unavailable (fail closed)");
        const operations = util.get(body, "operations") orelse util.arrAlloc(self.reqAlloc());
        const rules_v = try self.routingRules();
        const plan = route.buildPlan(self.reqAlloc(), topology, util.get(rules_v, "rules").?, operations, util.nowSeconds(), 300, null, null) catch {
            return fail(diag, "contractViolation", "invalid operations");
        };
        const meta = payload.sanitizeRoutePlanMeta(self.reqAlloc(), plan) catch {
            return fail(diag, "contractViolation", "invalid plan metadata");
        };
        var hist = util.objAlloc(self.reqAlloc());
        try util.putStr(&hist, "id", try std.fmt.allocPrint(self.reqAlloc(), "plan:{s}", .{util.getStr(plan, "recommendationId").?}));
        try util.putStr(&hist, "eventType", "plan");
        try util.put(&hist, "createdAtEpochSeconds", util.get(plan, "createdAtEpochSeconds").?);
        try util.put(&hist, "expiresAtEpochSeconds", util.get(plan, "expiresAtEpochSeconds").?);
        var mit = meta.object.iterator();
        while (mit.next()) |me| {
            try hist.object.put(util.scratch(), me.key_ptr.*, me.value_ptr.*);
        }
        _ = self.history.append(hist) catch {};
        const decision = try self.concreteEval(plan, util.get(plan, "operations").?);
        var o = util.objAlloc(self.reqAlloc());
        try util.put(&o, "plan", plan);
        try util.put(&o, "canApply", util.get(decision, "canManualApply").?);
        try util.put(&o, "canAutoApply", util.get(decision, "canAutoApply").?);
        try util.put(&o, "shadowWouldApply", util.get(decision, "shadowWouldApply").?);
        try util.put(&o, "blockedBy", util.get(decision, "blockedBy").?);
        try util.put(&o, "released", util.get(status, "released").?);
        try util.put(&o, "effectiveStage", util.get(decision, "effectiveStage").?);
        return o;
    }

    fn historyPlan(self: *RuntimeService, rid: []const u8) !?util.Value {
        if (rid.len == 0) return null;
        const id = try std.fmt.allocPrint(self.reqAlloc(), "plan:{s}", .{rid});
        return self.history.get(id);
    }

    fn methodRouteApprove(self: *RuntimeService, body: util.Value, uid: ?u32, diag: *Diag, arena: *std.heap.ArenaAllocator) !util.Value {
        _ = arena;
        const rid = util.getStr(body, "recommendationId") orelse return fail(diag, "contractViolation", "invalid recommendationId");
        if (rid.len == 0) return fail(diag, "contractViolation", "invalid recommendationId");
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "routeApprove requires privileged peer");
        const plan = (try self.historyPlan(rid)) orelse return fail(diag, "contractViolation", "unknown recommendation");
        const operations = util.get(body, "operations") orelse util.arrAlloc(self.reqAlloc());
        const now = util.nowSeconds();
        const canonical_ops = route.canonicalizeOperations(self.reqAlloc(), operations) catch {
            return self.recordApproval(rid, now, false, &[_][]const u8{"operations_digest_mismatch"});
        };
        var ops_obj = util.objAlloc(self.reqAlloc());
        try util.put(&ops_obj, "operations", canonical_ops);
        const ops_digest = try util.digestHex(self.reqAlloc(), ops_obj);
        const plan_digest = util.getStr(plan, "operationsDigest") orelse "";
        if (!util.eql(&ops_digest, plan_digest)) {
            return self.recordApproval(rid, now, false, &[_][]const u8{"operations_digest_mismatch"});
        }
        if (util.getInt(plan, "expiresAtEpochSeconds")) |exp| {
            if (now > exp) return self.recordApproval(rid, now, false, &[_][]const u8{"plan_expired"});
        }
        var plan_body = util.objAlloc(self.reqAlloc());
        try plan_body.object.put(util.scratch(), "schemaVersion", .{ .integer = 1 });
        try plan_body.object.put(util.scratch(), "planSha256", util.get(plan, "planSha256") orelse .{ .string = "" });
        try plan_body.object.put(util.scratch(), "expiresAtEpochSeconds", util.get(plan, "expiresAtEpochSeconds") orelse .null);
        try plan_body.object.put(util.scratch(), "configurationGeneration", util.get(plan, "configurationGeneration") orelse .{ .integer = 0 });
        try plan_body.object.put(util.scratch(), "sourceConfigSha256", util.get(plan, "sourceConfigSha256") orelse .{ .string = "" });
        const decision = try self.concreteEval(plan_body, canonical_ops);
        if (!(util.getBool(decision, "canManualApply") orelse false)) {
            return self.recordApprovalValue(rid, now, false, util.get(decision, "blockedBy").?);
        }
        const root_policy = (try self.readRootPolicy()) orelse return self.recordApproval(rid, now, false, &[_][]const u8{"root_policy_unavailable"});
        const epoch = util.getInt(util.get(root_policy, "policy").?, "executionEpoch") orelse
            return self.recordApproval(rid, now, false, &[_][]const u8{"root_policy_unavailable"});
        const snap = util.getStr(root_policy, "policySnapshotDigest") orelse "";
        if (snap.len == 0) return self.recordApproval(rid, now, false, &[_][]const u8{"root_policy_unavailable"});
        const status = try self.routeStatus();
        self.spoolApplyRequest(rid, plan, canonical_ops, "manual", decision, status, epoch, snap) catch {
            return self.recordApproval(rid, now, false, &[_][]const u8{"spool_unavailable"});
        };
        return self.recordApproval(rid, now, true, &[_][]const u8{});
    }

    fn recordApproval(self: *RuntimeService, rid: []const u8, now: i64, applied: bool, blocked: []const []const u8) !util.Value {
        var arr = util.arrAlloc(self.reqAlloc());
        for (blocked) |b| try util.append(&arr, .{ .string = b });
        return self.recordApprovalValue(rid, now, applied, arr);
    }

    fn recordApprovalValue(self: *RuntimeService, rid: []const u8, now: i64, applied: bool, blocked: util.Value) !util.Value {
        const s = try self.state.load();
        var entry = util.objAlloc(self.reqAlloc());
        try util.putStr(&entry, "id", try std.fmt.allocPrint(self.reqAlloc(), "approve:{s}:{s}", .{ rid, try shortUuid(self.reqAlloc()) }));
        try util.putStr(&entry, "eventType", "approve");
        try util.putStr(&entry, "recommendationId", try self.reqAlloc().dupe(u8, rid));
        try util.putInt(&entry, "createdAtEpochSeconds", now);
        try util.putBool(&entry, "applied", applied);
        try util.putBool(&entry, "wouldReject", !applied);
        try util.put(&entry, "blockedBy", blocked);
        try util.putStr(&entry, "mode", util.getStr(s, "mode") orelse "observe-only");
        try util.putBool(&entry, "releaseReleased", self.release.isReleased("routeAssist"));
        _ = self.history.append(entry) catch {};
        var o = util.objAlloc(self.reqAlloc());
        try util.putStr(&o, "recommendationId", rid);
        try util.putBool(&o, "applied", applied);
        try util.putBool(&o, "wouldReject", !applied);
        try util.put(&o, "blockedBy", blocked);
        try util.putBool(&o, "releaseGateOpen", applied);
        return o;
    }

    fn spoolApplyRequest(self: *RuntimeService, rid: []const u8, plan: util.Value, canonical_ops: util.Value, apply_type: []const u8, decision: util.Value, status: util.Value, epoch: i64, snap: []const u8) !void {
        const now = util.nowSeconds();
        var req = util.objAlloc(self.reqAlloc());
        try util.putInt(&req, "schemaVersion", 2);
        try util.putStr(&req, "recommendationId", rid);
        try util.putInt(&req, "createdAtEpochSeconds", now);
        try util.putInt(&req, "expiresAtEpochSeconds", now + 300);
        try util.put(&req, "configurationGeneration", util.get(plan, "configurationGeneration") orelse .{ .integer = 0 });
        try util.putInt(&req, "executionEpoch", epoch);
        try util.putStr(&req, "sourceConfigSha256", util.getStr(plan, "sourceConfigSha256") orelse "");
        try util.putStr(&req, "planSha256", util.getStr(plan, "planSha256") orelse "");
        try util.putStr(&req, "recommendationType", util.getStr(plan, "recommendationType") orelse "no-recommendation");
        const fp = util.getStr(plan, "semanticFingerprint") orelse util.getStr(plan, "recommendationId") orelse rid;
        try util.putStr(&req, "semanticFingerprint", fp);
        try util.putStr(&req, "policySnapshotDigest", snap);
        try util.putStr(&req, "applyType", apply_type);
        try util.putStr(&req, "mode", "normal");
        try util.put(&req, "effectiveStage", util.get(decision, "effectiveStage") orelse .{ .string = "observe" });
        var rel = util.objAlloc(self.reqAlloc());
        const ra = util.get(status, "routeAssist").?;
        const ba = util.get(status, "boundedAuto").?;
        var rao = util.objAlloc(self.reqAlloc());
        try util.put(&rao, "supported", util.get(ra, "supported").?);
        try util.put(&rao, "released", util.get(ra, "released").?);
        var bao = util.objAlloc(self.reqAlloc());
        try util.put(&bao, "supported", util.get(ba, "supported").?);
        try util.put(&bao, "released", util.get(ba, "released").?);
        try util.put(&rel, "routeAssist", rao);
        try util.put(&rel, "boundedAuto", bao);
        try util.put(&req, "releaseSnapshot", rel);
        try util.put(&req, "operations", canonical_ops);
        try util.putStr(&req, "requestSha256", "");
        const sha = try payload.requestDigest(self.reqAlloc(), req);
        try req.object.put(util.scratch(), "requestSha256", .{ .string = sha });
        try fs.mkdirp(self.apply_spool_dir);
        const p = try joinPath(self.reqAlloc(), self.apply_spool_dir, "apply.json");
        fs.writeJson(self.reqAlloc(), p, req, 0o640) catch return error.Io;
    }

    fn methodRouteReject(self: *RuntimeService, body: util.Value, uid: ?u32, diag: *Diag, arena: *std.heap.ArenaAllocator) !util.Value {
        _ = arena;
        const rid = util.getStr(body, "recommendationId") orelse return fail(diag, "contractViolation", "invalid recommendationId");
        if (rid.len == 0) return fail(diag, "contractViolation", "invalid recommendationId");
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "routeReject requires privileged peer");
        _ = (try self.historyPlan(rid)) orelse return fail(diag, "contractViolation", "unknown recommendation");
        const s = try self.state.load();
        var entry = util.objAlloc(self.reqAlloc());
        try util.putStr(&entry, "id", try std.fmt.allocPrint(self.reqAlloc(), "reject:{s}:{s}", .{ rid, try shortUuid(self.reqAlloc()) }));
        try util.putStr(&entry, "eventType", "reject");
        try util.putStr(&entry, "recommendationId", rid);
        try util.putInt(&entry, "createdAtEpochSeconds", util.nowSeconds());
        try util.putStr(&entry, "rejectReasonCode", util.getStr(body, "reasonCode") orelse "operator-rejected");
        try util.putStr(&entry, "mode", util.getStr(s, "mode") orelse "observe-only");
        try util.putBool(&entry, "releaseReleased", self.release.isReleased("routeAssist"));
        _ = self.history.append(entry) catch {};
        var o = util.objAlloc(self.reqAlloc());
        try util.putStr(&o, "recommendationId", rid);
        try util.putBool(&o, "rejected", true);
        return o;
    }

    fn methodRouteHistory(self: *RuntimeService, body: util.Value) !util.Value {
        var limit = util.getInt(body, "limit") orelse 50;
        if (limit < 1) limit = 1;
        if (limit > 200) limit = 200;
        const entries = try self.history.read(@intCast(limit));
        var arr = util.arrAlloc(self.reqAlloc());
        for (entries) |x| try util.append(&arr, x);
        var o = util.objAlloc(self.reqAlloc());
        try util.put(&o, "entries", arr);
        return o;
    }

    // -------------------------------------------------------------- metrics

    fn metrics(self: *RuntimeService) !util.Value {
        var s = try self.state.load();
        const pending = state_mod.RuntimeState.pendingMap(&s);
        const completed = state_mod.RuntimeState.completedMap(&s);
        var o = util.objAlloc(self.reqAlloc());
        try util.putInt(&o, "pending", @intCast(pending.count()));
        try util.putInt(&o, "completed", @intCast(completed.count()));
        const closed = self.state.ledger.count();
        try util.putInt(&o, "closed", closed);
        try util.putInt(&o, "closedLedger", closed);
        try util.putInt(&o, "activeOperations", self.ops.pendingCount(self.reqAlloc()) catch -1);
        try util.put(&o, "acl", try self.acl.describe(self.reqAlloc()));
        try util.put(&o, "queue", try self.queue.metrics(self.reqAlloc()));
        try util.putBool(&o, "recoveryRequired", self.recovery_required);
        try util.putInt(&o, "rootTransactionsUnresolved", if (self.recovery_required) 1 else 0);
        return o;
    }

    // ------------------------------------------------------------- snapshot

    fn snapshot(self: *RuntimeService, maybe_state: ?util.Value) !util.Value {
        var s = if (maybe_state) |x| x else try self.state.load();
        const pending = state_mod.RuntimeState.pendingMap(&s);
        const completed = state_mod.RuntimeState.completedMap(&s);
        var pend = util.objAlloc(self.reqAlloc());
        var pit = pending.iterator();
        while (pit.next()) |e| {
            var item = util.objAlloc(self.reqAlloc());
            const ih = util.digestHex(self.reqAlloc(), util.get(e.value_ptr.*, "identity") orelse .null) catch continue;
            try util.putStr(&item, "identityHash", try self.reqAlloc().dupe(u8, &ih));
            const rr = util.get(e.value_ptr.*, "rootResult");
            try util.putBool(&item, "rootResultPresent", rr != null and rr.? != .null);
            try util.put(&item, "registeredAtEpochSeconds", util.get(e.value_ptr.*, "registeredAtEpochSeconds") orelse .null);
            try pend.object.put(util.scratch(), e.key_ptr.*, item);
        }
        var comp = util.objAlloc(self.reqAlloc());
        var cit = completed.iterator();
        while (cit.next()) |e| {
            var item = util.objAlloc(self.reqAlloc());
            const ih = util.digestHex(self.reqAlloc(), util.get(e.value_ptr.*, "identity") orelse .null) catch continue;
            try util.putStr(&item, "identityHash", try self.reqAlloc().dupe(u8, &ih));
            try util.put(&item, "payloadSha256", util.get(e.value_ptr.*, "payloadSha256") orelse .null);
            try util.put(&item, "acceptedAtEpochSeconds", util.get(e.value_ptr.*, "acceptedAtEpochSeconds") orelse .null);
            try comp.object.put(util.scratch(), e.key_ptr.*, item);
        }
        const closed = try self.state.ledger.entries();
        const status = try self.routeStatusWith(s);
        const effective = try self.effectiveRoute(status);
        var o = util.objAlloc(self.reqAlloc());
        try util.put(&o, "mode", util.get(s, "mode") orelse .null);
        try util.put(&o, "routeStage", util.get(s, "routeStage") orelse .{ .string = "observe" });
        try util.put(&o, "routeAssistEnabled", effective.object.get("routeAssistEnabled").?);
        try util.put(&o, "boundedAutoAllowed", effective.object.get("boundedAutoAllowed").?);
        try util.put(&o, "routeStatus", status);
        try util.put(&o, "schemaVersion", util.get(s, "schemaVersion") orelse .{ .integer = 4 });
        try util.put(&o, "restartCount", util.get(s, "restartCount") orelse .{ .integer = 0 });
        try util.putInt(&o, "pendingCount", @intCast(pending.count()));
        try util.putInt(&o, "completedCount", @intCast(completed.count()));
        try util.putInt(&o, "closedCount", @intCast(closed.object.count()));
        try util.put(&o, "pending", pend);
        try util.put(&o, "completed", comp);
        try util.put(&o, "closed", closed);
        try util.put(&o, "health", try self.healthStatus());
        return o;
    }

    // -------------------------------------------------------------- health

    fn healthStatus(self: *RuntimeService) !util.Value {
        // Recovery is dynamic: a root oneshot may finish or reconcile a
        // transaction while this long-lived Runtime stays running.
        const tx_now = health_mod.scanTransactions(self.reqAlloc(), self.cfg.txn_root, null) catch null;
        self.recovery_required = if (tx_now) |t|
            (util.getInt(t, "incomplete") orelse 0) != 0 or (util.getInt(t, "unsafe") orelse 0) != 0
        else
            true;
        var h = health_mod.health(self.reqAlloc(), self.cfg.state_root, self.cfg.txn_root, self.audit, &self.ops, self.delivery_file) catch blk: {
            var o = util.objAlloc(self.reqAlloc());
            try util.putStr(&o, "status", "recovery-required");
            var r = util.arrAlloc(self.reqAlloc());
            try util.append(&r, .{ .string = "health_unavailable" });
            try util.put(&o, "reasons", r);
            try util.putBool(&o, "canObserve", true);
            try util.putBool(&o, "canRecommend", false);
            try util.putBool(&o, "canApply", false);
            try util.put(&o, "rootTransactions", util.objAlloc(self.reqAlloc()));
            break :blk o;
        };
        if (self.recovery_required and !util.eql(util.getStr(h, "status") orelse "", "recovery-required")) {
            try h.object.put(util.scratch(), "status", .{ .string = "recovery-required" });
            if (h.object.getPtr("reasons")) |r| {
                try r.array.append(.{ .string = "privileged_host_recovery_required" });
            }
            try h.object.put(util.scratch(), "canRecommend", .{ .bool = false });
            try h.object.put(util.scratch(), "canApply", .{ .bool = false });
        } else if (util.eql(util.getStr(h, "status") orelse "", "recovery-required")) {
            try h.object.put(util.scratch(), "canRecommend", .{ .bool = false });
            try h.object.put(util.scratch(), "canApply", .{ .bool = false });
        }
        return h;
    }

    // --------------------------------------------------------------- auto

    fn autoStatus(self: *RuntimeService) !util.Value {
        const status = try self.routeStatus();
        const gates = try self.rootPolicyGates(true);
        var auto_confirmed = false;
        var snapshot_v: util.Value = undefined;
        if (gates) |g| {
            auto_confirmed = g.auto_confirmed;
            var o = util.objAlloc(self.reqAlloc());
            try util.putStr(&o, "integrity", "valid");
            try util.put(&o, "corruptReason", .null);
            try util.putBool(&o, "fuseOpen", g.fuse_open);
            try util.putBool(&o, "fuseAcknowledged", g.fuse_ack);
            try util.putInt(&o, "consecutiveRollbacks", g.consec);
            try util.putInt(&o, "consecutiveRollbackFuseLimit", g.fuse_limit);
            try util.putInt(&o, "autoMutationsLastHour", g.mutations);
            try util.putInt(&o, "maxAutoMutationsPerHour", g.max_per_hour);
            try util.putInt(&o, "globalCooldownRemainingSeconds", g.cooldown);
            snapshot_v = o;
        } else {
            const s = try self.state.load();
            auto_confirmed = util.get(s, "autoConfirmedAtEpochSeconds") != null and util.get(s, "autoConfirmedAtEpochSeconds").? != .null;
            snapshot_v = try self.auto.snapshot(self.reqAlloc());
        }
        const ba = util.get(status, "boundedAuto").?;
        const auto_reachable = (util.getBool(ba, "released") orelse false) and
            util.eql(util.getStr(status, "configuredStage") orelse "", "auto") and auto_confirmed;
        var would = false;
        var shadow_blocked: util.Value = undefined;
        if (auto_reachable and (util.getBool(status, "canPlan") orelse false)) {
            const d = try self.auto.evaluate(self.reqAlloc(), "shadow");
            would = d.allowed;
            var arr = util.arrAlloc(self.reqAlloc());
            for (d.blocked.items) |b| try util.append(&arr, .{ .string = b });
            shadow_blocked = arr;
        } else {
            would = false;
            shadow_blocked = util.get(status, "blockedBy") orelse util.arrAlloc(self.reqAlloc());
        }
        var o = util.objAlloc(self.reqAlloc());
        try util.put(&o, "boundedAuto", ba);
        try util.put(&o, "configuredStage", util.get(status, "configuredStage") orelse .{ .string = "observe" });
        try util.put(&o, "effectiveStage", util.get(status, "effectiveStage") orelse .{ .string = "observe" });
        try util.putBool(&o, "autoConfirmed", auto_confirmed);
        try util.putBool(&o, "autoReachable", auto_reachable);
        try util.putBool(&o, "wouldAutoApply", would);
        try util.put(&o, "shadowBlockedBy", shadow_blocked);
        try util.put(&o, "policyIntegrity", snapshot_v.object.get("integrity").?);
        try util.put(&o, "policyCorruptReason", snapshot_v.object.get("corruptReason").?);
        inline for (.{ "fuseOpen", "fuseAcknowledged", "consecutiveRollbacks", "consecutiveRollbackFuseLimit", "autoMutationsLastHour", "maxAutoMutationsPerHour", "globalCooldownRemainingSeconds" }) |key| {
            try o.object.put(util.scratch(), key, snapshot_v.object.get(key).?);
        }
        return o;
    }

    fn methodAutoConfirm(self: *RuntimeService, uid: ?u32, diag: *Diag) !util.Value {
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "autoConfirm requires privileged peer");
        const s = try self.state.load();
        const stage = util.getStr(s, "routeStage") orelse "observe";
        if (!util.eql(stage, "auto")) return fail(diag, "contractViolation", "auto confirm requires routeStage=auto");
        const Ctx = struct { svc: *RuntimeService };
        const tx = struct {
            fn run(c: ?*anyopaque, st: *util.Value) anyerror!op_mod.TxOutcome {
                const ctx: *Ctx = @ptrCast(@alignCast(c.?));
                const now = util.nowSeconds();
                try st.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .{ .integer = now });
                var r = util.objAlloc(ctx.svc.reqAlloc());
                try util.putInt(&r, "autoConfirmedAtEpochSeconds", now);
                return .{ .result = r };
            }
        }.run;
        var ctx = Ctx{ .svc = self };
        var details = util.objAlloc(self.reqAlloc());
        try util.putStr(&details, "stage", stage);
        const r = try self.execute("autoConfirm", tx, &ctx, "auto.confirmed", details, try actorId(self.reqAlloc(), uid));
        var out = try self.execValue(r);
        if (util.getBool(try self.auto.snapshot(self.reqAlloc()), "fuseOpen") orelse false) {
            self.auto.acknowledgeFuse(true) catch {};
        }
        const snap = try self.auto.snapshot(self.reqAlloc());
        try out.object.put(util.scratch(), "fuseAcknowledged", util.get(snap, "fuseAcknowledged").?);
        return out;
    }

    fn methodAutoProduce(self: *RuntimeService, uid: ?u32, diag: *Diag, arena: *std.heap.ArenaAllocator) !util.Value {
        _ = arena;
        if (!self.acl.writePermitted(uid)) return fail(diag, "contractViolation", "autoProduce requires privileged peer");
        const now = util.nowSeconds();
        const topology = try self.currentTopology();
        const sha = util.getStr(topology, "wholeConfigSha256") orelse "";
        if (sha.len == 0) return fail(diag, "topology_unavailable", "route topology projection unavailable (fail closed)");
        const rec = route.analyze(self.reqAlloc(), topology, now) catch {
            return fail(diag, "contractViolation", "invalid topology");
        };
        const rid = util.getStr(rec, "recommendationId") orelse "";
        if (!route.autoEligible(rec)) {
            var o = util.objAlloc(self.reqAlloc());
            try util.putStr(&o, "recommendationId", rid);
            try util.putBool(&o, "produced", false);
            try util.put(&o, "applyType", .null);
            var b = util.arrAlloc(self.reqAlloc());
            try util.append(&b, .{ .string = "auto_not_eligible" });
            try util.put(&o, "blockedBy", b);
            try util.put(&o, "recommendationType", util.get(rec, "recommendationType") orelse .null);
            try util.put(&o, "reasonCode", util.get(rec, "reasonCode") orelse .null);
            return o;
        }
        const rules_v = try self.routingRules();
        const outcome = route.operationsFromRecommendation(self.reqAlloc(), rec, util.get(rules_v, "rules").?) catch {
            return fail(diag, "contractViolation", "invalid recommendation");
        };
        if (!outcome.actionable) {
            var o = util.objAlloc(self.reqAlloc());
            try util.putStr(&o, "recommendationId", rid);
            try util.putBool(&o, "produced", false);
            try util.put(&o, "applyType", .null);
            var b = util.arrAlloc(self.reqAlloc());
            try util.append(&b, .{ .string = "insufficient-safe-intent" });
            try util.put(&o, "blockedBy", b);
            try util.put(&o, "recommendationType", util.get(rec, "recommendationType") orelse .null);
            try util.putStr(&o, "reasonCode", outcome.reason);
            return o;
        }
        const plan = route.buildPlan(self.reqAlloc(), topology, util.get(rules_v, "rules").?, outcome.ops, now, 300, rec, null) catch {
            return fail(diag, "contractViolation", "invalid plan");
        };
        const plan_rid = util.getStr(plan, "recommendationId") orelse rid;
        const meta = payload.sanitizeRoutePlanMeta(self.reqAlloc(), plan) catch {
            return fail(diag, "contractViolation", "invalid plan metadata");
        };
        var hist = util.objAlloc(self.reqAlloc());
        try util.putStr(&hist, "id", try std.fmt.allocPrint(self.reqAlloc(), "plan:{s}", .{plan_rid}));
        try util.putStr(&hist, "eventType", "plan");
        try util.put(&hist, "createdAtEpochSeconds", util.get(plan, "createdAtEpochSeconds").?);
        try util.put(&hist, "expiresAtEpochSeconds", util.get(plan, "expiresAtEpochSeconds").?);
        var mit = meta.object.iterator();
        while (mit.next()) |me| {
            try hist.object.put(util.scratch(), me.key_ptr.*, me.value_ptr.*);
        }
        _ = self.history.append(hist) catch {};
        const decision = try self.concreteEval(plan, outcome.ops);
        if (!(util.getBool(decision, "canAutoApply") orelse false)) {
            return self.recordApprovalValue(plan_rid, now, false, util.get(decision, "blockedBy").?);
        }
        const root_policy = (try self.readRootPolicy()) orelse return self.recordApproval(plan_rid, now, false, &[_][]const u8{"root_policy_unavailable"});
        const epoch = util.getInt(util.get(root_policy, "policy").?, "executionEpoch") orelse
            return self.recordApproval(plan_rid, now, false, &[_][]const u8{"root_policy_unavailable"});
        const snap = util.getStr(root_policy, "policySnapshotDigest") orelse "";
        if (snap.len == 0) return self.recordApproval(plan_rid, now, false, &[_][]const u8{"root_policy_unavailable"});
        const status = try self.routeStatus();
        self.spoolApplyRequest(plan_rid, plan, outcome.ops, "auto", decision, status, epoch, snap) catch {
            return self.recordApproval(plan_rid, now, false, &[_][]const u8{"spool_unavailable"});
        };
        return self.recordApproval(plan_rid, now, true, &[_][]const u8{});
    }

    // -------------------------------------------------------------- rillml

    fn rillmlStatus(self: *RuntimeService) !util.Value {
        const platform = rillml.detectPlatform();
        const info = try rillml.inspect(self.reqAlloc(), self.rillml_root);
        var native = util.objAlloc(self.reqAlloc());
        try util.putStr(&native, "status", if (info.available) "active" else "unavailable");
        if (info.version) |v| {
            try util.putStr(&native, "version", v);
        } else {
            try util.put(&native, "version", .null);
        }
        try util.putStr(&native, "targetOs", info.target_os orelse platform.os);
        try util.putStr(&native, "targetArch", info.target_arch orelse platform.arch);
        try util.putStr(&native, "targetLibc", info.target_libc orelse platform.libc);
        try util.putInt(&native, "runtimeApiVersion", info.api_version);
        try util.putStr(&native, "source", "rill-ml-stable-index");
        try util.putBool(&native, "verified", info.available);
        if (!info.available) try util.put(&native, "unavailableReason", if (info.reason) |r| .{ .string = r } else .null);
        var o = util.objAlloc(self.reqAlloc());
        try util.putInt(&o, "schemaVersion", 1);
        try util.put(&o, "nativeRuntime", native);
        try util.put(&o, "fallback", .null);
        return o;
    }

    fn readObservation(self: *RuntimeService) !?util.Value {
        if (fs.isSymlink(self.observation_path)) return null;
        if (!fs.isRegularNoFollow(self.observation_path)) return null;
        var parsed = fs.readJson(self.reqAlloc(), self.observation_path) catch return null;
        defer parsed.deinit();
        return try util.clone(self.reqAlloc(), parsed.value);
    }

    // ------------------------------------------------------------ access log

    /// Access log line. `alloc` must be the connection arena: this runs outside
    /// `handle()`, so the request allocator is not installed and a process
    /// allocator here would leak one tree per request.
    pub fn logAccess(self: *RuntimeService, alloc: Allocator, creds: ipc.Creds, method: ?[]const u8, ok: bool) void {
        if (fs.fileSize(self.access_log) catch 0 > ACCESS_LOG_BYTES) {
            const old = std.fmt.allocPrint(alloc, "{s}.old", .{self.access_log}) catch return;
            fs.rename(self.access_log, old) catch {};
        }
        var line = util.objAlloc(alloc);
        util.putInt(&line, "ts", util.nowSeconds()) catch return;
        if (creds.available) {
            util.putInt(&line, "pid", creds.pid) catch {};
            util.putInt(&line, "uid", @intCast(creds.uid)) catch {};
            util.putInt(&line, "gid", @intCast(creds.gid)) catch {};
        } else {
            util.put(&line, "pid", .null) catch {};
            util.put(&line, "uid", .null) catch {};
            util.put(&line, "gid", .null) catch {};
        }
        if (method) |m| util.putStr(&line, "method", m) catch {} else util.put(&line, "method", .null) catch {};
        util.putBool(&line, "ok", ok) catch {};
        const body = util.pyJsonDumps(alloc, line) catch return;
        const data = std.fmt.allocPrint(alloc, "{s}\n", .{body}) catch return;
        const f = fs.openAppendNoFollow(self.access_log, 0o600) catch return;
        defer f.close();
        f.writeAll(data) catch return;
        f.sync() catch {};
    }
};

/// Mirror AutoPolicy.evaluate's fuse semantics: an open fuse blocks only
/// until acknowledged, and the consecutive-rollback limit blocks regardless.
fn fusibleOpen(fuse_open: bool, fuse_ack: bool, consecutive: i64, limit: i64) bool {
    return (!fuse_open or fuse_ack) and consecutive < limit;
}

fn inList(list: []const []const u8, value: []const u8) bool {
    for (list) |x| if (util.eql(x, value)) return true;
    return false;
}

fn truncate(s: []const u8, n: usize) []const u8 {
    return if (s.len <= n) s else s[0..n];
}

fn actorId(alloc: Allocator, uid: ?u32) ![]const u8 {
    if (uid) |u| return std.fmt.allocPrint(alloc, "{d}", .{u});
    return alloc.dupe(u8, "None");
}

fn rootResultMessage(err: anyerror) []const u8 {
    return switch (err) {
        payload.PayloadError.Invalid => "invalid root result",
        payload.PayloadError.ForbiddenMaterial => "root result contains forbidden material",
        payload.PayloadError.ConfigProhibited => "root result contains Xray configuration material",
        payload.PayloadError.TransportProhibited => "root result contains transport identifiers",
        else => "invalid root result",
    };
}

pub fn uuid4(alloc: Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    util.randomBytes(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var oi: usize = 0;
    for (bytes, 0..) |b, idx| {
        if (idx == 4 or idx == 6 or idx == 8 or idx == 10) {
            out[oi] = '-';
            oi += 1;
        }
        out[oi] = hex[(b >> 4) & 0xf];
        out[oi + 1] = hex[b & 0xf];
        oi += 2;
    }
    return alloc.dupe(u8, &out);
}

fn shortUuid(alloc: Allocator) ![]u8 {
    const u = try uuid4(alloc);
    return alloc.dupe(u8, u[0..8]);
}

test "acknowledged fuse reopens root-policy auto gating" {
    try std.testing.expect(fusibleOpen(false, false, 0, 2));
    try std.testing.expect(!fusibleOpen(true, false, 0, 2));
    try std.testing.expect(fusibleOpen(true, true, 0, 2));
    try std.testing.expect(!fusibleOpen(false, false, 2, 2));
}
