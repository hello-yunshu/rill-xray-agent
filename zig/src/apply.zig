//! Root-owned, constrained route mutation executor (native Zig).
//!
//! Byte/semantics-compatible port of the production path in
//! `python/rill_xray_agent/route_executor.py`:
//!
//!   spool safety -> request validation -> release gate -> request/root mode
//!   consistency -> root-authoritative policy gate -> managed config digest ->
//!   generation binding -> global recovery gate -> root intent proof (auto) ->
//!   RouteMutationCompiler -> official `xray run -test` on the CANDIDATE ->
//!   RootTransaction (backup / apply / restart / verify / commit | rollback).
//!
//! Nothing is trusted from the request: mode, stage, epoch, confirmation,
//! cooldown, rate, fuse, risk and the op allowlist are re-read from the
//! root-owned policy and the LIVE managed config. Every failure path settles
//! (or quarantines) the claim so no request is replayed forever.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const policy = @import("policy.zig");
const payload = @import("payload.zig");
const route = @import("route.zig");
const health = @import("health.zig");
const proc = @import("proc.zig");
const topology = @import("topology.zig");
const compiler = @import("route_compiler.zig");
const root_txn = @import("root_txn.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_REQUEST_BYTES: u64 = 256 * 1024;
pub const MAX_MANAGED_CONFIG_BYTES: usize = 256 * 1024 * 1024;

pub const Config = struct {
    alloc: Allocator,
    state_root: []const u8,
    txn_root: []const u8,
    spool_dir: []const u8,
    managed_config_path: []const u8,
    release_capabilities_path: ?[]const u8,
    root_dir: []const u8,
    root_policy_projection_path: []const u8,
    generation_path: []const u8,
    xray_bin: []const u8 = "/usr/local/bin/xray",
    xray_service: []const u8 = "xray",
    systemctl_bin: []const u8 = "/bin/systemctl",
    xray_timeout_ms: u64 = 30_000,
    rill_config_path: []const u8 = "/etc/rill-xray-agent/config.json",
    allowed_producer_uids: []const u32,
    euid: u32,
    /// Test-only restart override (production always drives systemctl).
    restart_fn: ?*const fn (ctx: ?*anyopaque) bool = null,
    restart_ctx: ?*anyopaque = null,
};

const route_stage_values = [_][]const u8{ "observe", "assist", "auto", "disabled" };

fn in(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (util.eql(x, v)) return true;
    return false;
}

// ------------------------------------------------------------------ results

fn blocked(alloc: Allocator, req: ?util.Value, reasons: []const []const u8, now: i64) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putStr(&o, "status", "blocked");
    if (req) |r| {
        try util.put(&o, "recommendationId", util.get(r, "recommendationId") orelse .null);
        try util.put(&o, "configurationGeneration", util.get(r, "configurationGeneration") orelse .null);
        try util.put(&o, "planSha256", util.get(r, "planSha256") orelse .null);
        try util.put(&o, "sourceConfigSha256", util.get(r, "sourceConfigSha256") orelse .null);
    }
    var arr = util.arrAlloc(alloc);
    for (reasons) |r| try util.append(&arr, .{ .string = r });
    try util.put(&o, "blockedBy", arr);
    try util.putInt(&o, "committedAtEpochSeconds", now);
    return o;
}

fn noPending(alloc: Allocator, now: i64) !util.Value {
    return blocked(alloc, null, &[_][]const u8{"no_pending_request"}, now);
}

fn rejected(alloc: Allocator, req: ?util.Value, message: []const u8, now: i64) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putStr(&o, "status", "rejected");
    if (req) |r| {
        try util.put(&o, "recommendationId", util.get(r, "recommendationId") orelse .null);
        try util.put(&o, "configurationGeneration", util.get(r, "configurationGeneration") orelse .null);
        try util.put(&o, "planSha256", util.get(r, "planSha256") orelse .null);
        try util.put(&o, "sourceConfigSha256", util.get(r, "sourceConfigSha256") orelse .null);
    } else {
        try util.put(&o, "recommendationId", .null);
        try util.put(&o, "configurationGeneration", .null);
        try util.put(&o, "planSha256", .null);
        try util.put(&o, "sourceConfigSha256", .null);
    }
    var arr = util.arrAlloc(alloc);
    try util.append(&arr, .{ .string = message[0..@min(message.len, 200)] });
    try util.put(&o, "blockedBy", arr);
    try util.putInt(&o, "committedAtEpochSeconds", now);
    return o;
}

// ------------------------------------------------------------- spool safety

fn quarantine(alloc: Allocator, cfg: Config, claim: []const u8, reason: []const u8, now: i64) void {
    const qdir = std.fmt.allocPrint(alloc, "{s}/quarantine", .{cfg.spool_dir}) catch return;
    fs.mkdirp(qdir) catch return;
    const dest = std.fmt.allocPrint(alloc, "{s}/{s}-{s}-{d}", .{ qdir, std.fs.path.basename(claim), reason, now }) catch return;
    fs.rename(claim, dest) catch {};
}

fn spoolCheck(alloc: Allocator, cfg: Config) ?[]const u8 {
    if (fs.isSymlink(cfg.spool_dir) or !fs.isDirNoFollow(cfg.spool_dir)) return "spool dir missing or symlink";
    const st = fs.statNoFollow(cfg.spool_dir) catch return "spool dir missing or symlink";
    if (st.uid != cfg.euid) return "spool dir owner not allowed";
    _ = alloc;
    return null;
}

fn checkSpoolFile(path: []const u8, allowed: []const u32, euid: u32) ?[]const u8 {
    const st = fs.statNoFollow(path) catch return "spool unreadable";
    if (!fs.isRegularNoFollow(path) or fs.isSymlink(path)) return "spool entry must be a regular non-symlink file";
    if (st.nlink > 1) return "spool entry has multiple links";
    var owner_ok = false;
    for (allowed) |u| if (u == st.uid) {
        owner_ok = true;
    };
    if (euid == st.uid) owner_ok = true;
    if (!owner_ok) return "spool entry owner not allowed";
    if ((st.mode & 0o022) != 0) return "spool entry is group/world writable";
    if (st.size == 0 or st.size > MAX_REQUEST_BYTES) return "spool entry size out of bounds";
    return null;
}

// --------------------------------------------------------------- validation

fn isSha(v: ?util.Value) bool {
    if (v == null or v.? != .string) return false;
    const s = v.?.string;
    if (s.len != 64) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isId(v: ?util.Value) bool {
    if (v == null or v.? != .string) return false;
    const s = v.?.string;
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

fn validateRequest(alloc: Allocator, req: util.Value, now: i64) ?[]const u8 {
    if (!util.isObj(req)) return "apply request must be an object";
    if ((util.getInt(req, "schemaVersion") orelse -1) != 2) return "apply request schemaVersion != 2";
    const rid = util.get(req, "recommendationId");
    if (!isId(rid)) return "invalid recommendationId";
    const created = util.get(req, "createdAtEpochSeconds");
    const expires = util.get(req, "expiresAtEpochSeconds");
    if (!util.isInt(created orelse .null) or !util.isInt(expires orelse .null)) return "apply request missing timestamps";
    if (now > (util.parseI64(expires.?) orelse 0)) return "apply request expired";
    const gen = util.getInt(req, "configurationGeneration") orelse return "invalid configurationGeneration";
    if (gen < 0) return "invalid configurationGeneration";
    const epoch = util.getInt(req, "executionEpoch") orelse return "invalid executionEpoch";
    if (epoch < 0) return "invalid executionEpoch";
    const rtype = util.getStr(req, "recommendationType") orelse return "invalid recommendationType";
    if (!in(&route.RECOMMENDATION_TYPES, rtype)) return "invalid recommendationType";
    if (!isId(util.get(req, "semanticFingerprint"))) return "invalid semanticFingerprint";
    if (!isSha(util.get(req, "policySnapshotDigest"))) return "invalid policySnapshotDigest";
    inline for (.{ "sourceConfigSha256", "planSha256", "requestSha256" }) |key| {
        if (!isSha(util.get(req, key))) return "invalid " ++ key;
    }
    const apply_type = util.getStr(req, "applyType") orelse return "invalid applyType";
    if (!util.eql(apply_type, "manual") and !util.eql(apply_type, "auto")) return "invalid applyType";
    const mode = util.getStr(req, "mode") orelse return "invalid mode";
    if (!policy.inList(&policy.MODES, mode)) return "invalid mode";
    const stage = util.getStr(req, "effectiveStage") orelse return "invalid effectiveStage";
    if (!in(&route_stage_values, stage)) return "invalid effectiveStage";
    const snapshot = util.get(req, "releaseSnapshot") orelse return "invalid releaseSnapshot";
    if (!util.isObj(snapshot)) return "invalid releaseSnapshot";
    inline for (.{ "routeAssist", "boundedAuto" }) |feature| {
        const entry = util.get(snapshot, feature) orelse return "invalid releaseSnapshot";
        if (!util.isObj(entry) or !util.isBool(util.get(entry, "supported") orelse .null) or !util.isBool(util.get(entry, "released") orelse .null))
            return "invalid releaseSnapshot";
    }
    const ops = util.get(req, "operations") orelse return "apply request has no operations";
    if (!util.isArr(ops) or ops.array.items.len == 0) return "apply request has no operations";
    if (ops.array.items.len > compiler.MAX_OPERATIONS) return "apply request has too many operations";
    for (ops.array.items) |op| {
        if (!util.isObj(op)) return "operation must be an object";
        const name = util.getStr(op, "op") orelse return "unsupported operation";
        if (!in(&route.ALLOWED_OPS, name)) return "unsupported operation";
        if ((util.getBool(op, "managedScope") orelse false) != true) return "operation must be managedScope";
        if (!util.isObj(util.get(op, "params") orelse .null)) return "operation params must be an object";
    }
    const digest = payload.requestDigest(alloc, req) catch return "apply request digest mismatch";
    const want = util.getStr(req, "requestSha256") orelse return "apply request digest mismatch";
    if (!util.eql(digest, want)) return "apply request digest mismatch";
    return null;
}

// ---------------------------------------------------------------- root gates

fn currentRules(alloc: Allocator, cfg: Config) util.Value {
    if (fs.isSymlink(cfg.managed_config_path) or !fs.isFileNoFollow(cfg.managed_config_path)) return util.arrAlloc(alloc);
    var parsed = fs.readJson(alloc, cfg.managed_config_path) catch return util.arrAlloc(alloc);
    defer parsed.deinit();
    const routing = util.get(parsed.value, "routing") orelse return util.arrAlloc(alloc);
    if (!util.isObj(routing)) return util.arrAlloc(alloc);
    const rules = util.get(routing, "rules") orelse return util.arrAlloc(alloc);
    if (!util.isArr(rules)) return util.arrAlloc(alloc);
    return util.clone(alloc, rules) catch util.arrAlloc(alloc);
}

fn rootGate(
    alloc: Allocator,
    cfg: Config,
    req: util.Value,
    root: *policy.RootExecutionPolicy,
    reasons: *std.array_list.Managed([]const u8),
) !void {
    if (!root.integrity()) try reasons.append("root_policy_corrupt");
    if (!util.eql(root.mode(), "normal")) try reasons.append("root_mode_not_normal");
    if ((util.getInt(req, "executionEpoch") orelse 0) != root.epoch()) try reasons.append("execution_epoch_mismatch");
    const apply_type = util.getStr(req, "applyType") orelse "";
    const stage = root.routeStage();
    if (util.eql(apply_type, "manual")) {
        if (!util.eql(stage, "assist") and !util.eql(stage, "auto")) try reasons.append("route_stage_not_assist");
    } else {
        if (!util.eql(stage, "auto")) try reasons.append("route_stage_not_auto");
        const rules = currentRules(alloc, cfg);
        const ops = util.get(req, "operations") orelse util.arrAlloc(alloc);
        const risk = route.overallRisk(ops, rules);
        const d = root.evaluateAuto(alloc, util.getStr(req, "recommendationId") orelse "", util.getInt(req, "executionEpoch") orelse 0, risk, ops) catch {
            try reasons.append("root_policy_unavailable");
            return;
        };
        for (d.blocked.items) |b| try reasons.append(b);
    }
}

fn globalRecoveryGate(alloc: Allocator, cfg: Config, txn: *root_txn.RootTransaction, root: *policy.RootExecutionPolicy) !bool {
    if (!txnNeedsRecovery(alloc, txn)) return true;
    _ = txn.recoverAll(util.nowSeconds()) catch {};
    reconcileLedger(alloc, cfg, root);
    return !txnNeedsRecovery(alloc, txn);
}

fn txnNeedsRecovery(alloc: Allocator, txn: *root_txn.RootTransaction) bool {
    const reports = txn.scanRecoveryState() catch return true;
    for (reports) |r| {
        if (r.recovery_required) return true;
    }
    _ = alloc;
    return false;
}

fn reconcileLedger(alloc: Allocator, cfg: Config, root: *policy.RootExecutionPolicy) void {
    const names = fs.listNames(alloc, cfg.txn_root) catch return;
    for (names) |name| {
        if (util.startsWith(name, ".upgrade-")) continue;
        const w = std.fmt.allocPrint(alloc, "{s}/{s}", .{ cfg.txn_root, name }) catch continue;
        if (fs.isSymlink(w) or !fs.isDirNoFollow(w)) continue;
        const rp = std.fmt.allocPrint(alloc, "{s}/request.json", .{w}) catch continue;
        var parsed = fs.readJson(alloc, rp) catch continue;
        defer parsed.deinit();
        const request = parsed.value;
        if (!util.isObj(request)) continue;
        if (!util.eql(util.getStr(request, "applyType") orelse "", "auto")) continue;
        const sp = std.fmt.allocPrint(alloc, "{s}/state.json", .{w}) catch continue;
        var state_parsed = fs.readJson(alloc, sp) catch continue;
        defer state_parsed.deinit();
        const state = util.getStr(state_parsed.value, "state") orelse continue;
        const rid = util.getStr(request, "recommendationId") orelse continue;
        const aoi = root_txn.autoOutcomeId(alloc, request) catch null;
        if (util.eql(state, "committed")) {
            root.auto.recordApply(rid, if (aoi) |x| x else null) catch {};
        } else if (util.eql(state, "rolledBack") or util.eql(state, "rollbackUnverified")) {
            root.auto.recordRollback(if (aoi) |x| x else null) catch {};
        }
    }
}

fn recoverAndReport(alloc: Allocator, cfg: Config, txn: *root_txn.RootTransaction, root: *policy.RootExecutionPolicy, claim_path: []const u8, now: i64) !?util.Value {
    _ = txn.recoverAll(now) catch {};
    reconcileLedger(alloc, cfg, root);
    if (!fs.isRegularNoFollow(claim_path) or fs.isSymlink(claim_path)) return null;
    var parsed = fs.readJson(alloc, claim_path) catch return null;
    defer parsed.deinit();
    if (!util.isObj(parsed.value)) return null;
    const request = try util.clone(alloc, parsed.value);
    if (validateRequest(alloc, request, now) != null) return null;
    const rid = util.getStr(request, "recommendationId").?;
    const hex = try util.digestHex(alloc, .{ .string = rid });
    const w = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cfg.txn_root, hex });
    const bundle_path = try std.fmt.allocPrint(alloc, "{s}/commit-bundle.json", .{w});
    if (!fs.isRegularNoFollow(bundle_path)) return null;
    var bundle_parsed = fs.readJson(alloc, bundle_path) catch return null;
    defer bundle_parsed.deinit();
    const bundle = bundle_parsed.value;
    const terminal = util.getStr(bundle, "terminalState") orelse return null;
    const result = util.get(bundle, "result") orelse util.nul();
    const receipt = util.get(bundle, "receipt") orelse util.nul();
    const status = if (util.eql(terminal, "committed")) "committed" else if (util.eql(terminal, "rollbackUnverified")) "rollbackUnverified" else "rolledBack";
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putStr(&o, "recommendationId", rid);
    try util.putStr(&o, "status", status);
    const none = util.arrAlloc(alloc);
    try util.put(&o, "blockedBy", none);
    try util.put(&o, "configurationGeneration", util.get(request, "configurationGeneration") orelse .null);
    try util.put(&o, "nextConfigurationGeneration", util.get(result, "nextConfigurationGeneration") orelse .null);
    try util.put(&o, "planSha256", util.get(request, "planSha256") orelse .null);
    try util.put(&o, "sourceConfigSha256", util.get(request, "sourceConfigSha256") orelse .null);
    try util.put(&o, "resultSha256", util.get(result, "resultSha256") orelse .null);
    try util.put(&o, "receiptSha256", util.get(receipt, "resultSha256") orelse .null);
    try util.putInt(&o, "committedAtEpochSeconds", now);
    return o;
}

/// §P0-4: independently prove an auto operation set came from the ROOT-owned
/// managed route intent. Any missing/unreadable intent or live config blocks.
fn rootIntentProof(alloc: Allocator, cfg: Config, txn: *root_txn.RootTransaction, request: util.Value, now: i64) !?[]const u8 {
    if (!util.eql(util.getStr(request, "applyType") orelse "", "auto")) return null;
    if (fs.isSymlink(cfg.rill_config_path) or !fs.isFileNoFollow(cfg.rill_config_path)) return "auto_intent_unavailable";
    var cfg_parsed = fs.readJson(alloc, cfg.rill_config_path) catch return "auto_intent_unavailable";
    defer cfg_parsed.deinit();
    if (!util.isObj(cfg_parsed.value)) return "auto_intent_unavailable";
    const intent = util.get(cfg_parsed.value, "managedRouteIntent") orelse return "auto_intent_unavailable";
    if (!util.isObj(intent)) return "auto_intent_unavailable";

    if (fs.isSymlink(cfg.managed_config_path) or !fs.isFileNoFollow(cfg.managed_config_path)) return "auto_intent_live_config_unreadable";
    var live_parsed = fs.readJson(alloc, cfg.managed_config_path) catch return "auto_intent_live_config_unreadable";
    defer live_parsed.deinit();
    const routing = util.get(live_parsed.value, "routing") orelse return "auto_intent_live_config_unreadable";
    if (!util.isObj(routing)) return "auto_intent_live_config_unreadable";

    const digest = fs.fileSha256NoFollow(cfg.managed_config_path) catch return "auto_intent_live_config_unreadable";
    const projection = topology.project(alloc, routing, txn.generation(), &digest, now, intent) catch return "auto_intent_analysis_failed";
    const rec = route.analyze(alloc, projection, now) catch return "auto_intent_analysis_failed";
    var expected = util.arrAlloc(alloc);
    if (util.eql(util.getStr(rec, "recommendationType") orelse "", "managed-route-intent-restore")) {
        const rules = util.get(routing, "rules") orelse util.arrAlloc(alloc);
        const plan = route.operationsFromRecommendation(alloc, rec, rules) catch {
            return "auto_intent_analysis_failed";
        };
        if (plan.actionable) expected = plan.ops;
    }
    const expected_digest = util.digestHex(alloc, try route.canonicalizeOperations(alloc, expected)) catch return "auto_intent_mismatch";
    const requested = util.get(request, "operations") orelse util.arrAlloc(alloc);
    const request_digest = util.digestHex(alloc, try route.canonicalizeOperations(alloc, requested)) catch return "auto_intent_mismatch";
    if (std.mem.eql(u8, &expected_digest, &request_digest)) return null;
    return "auto_intent_mismatch";
}

// ---------------------------------------------------------------- transaction

const HookCtx = struct {
    cfg: *const Config,
    managed_path: []const u8,
    candidate: []const u8,
    committed_sha: [64]u8,
    root: *policy.RootExecutionPolicy,
    rid: []const u8,
    aoi: ?[]const u8,
    is_auto: bool,
};

fn preVerifyHook(ctx: ?*anyopaque, candidate_path: []const u8) bool {
    const c: *HookCtx = @ptrCast(@alignCast(ctx.?));
    if (c.cfg.xray_bin.len == 0) return false;
    return proc.succeeds(c.cfg.alloc, &.{ c.cfg.xray_bin, "run", "-test", "-config", candidate_path }, c.cfg.xray_timeout_ms);
}

fn applyHook(ctx: ?*anyopaque) anyerror!void {
    const c: *HookCtx = @ptrCast(@alignCast(ctx.?));
    try fs.writeAtomic(c.managed_path, c.candidate, 0o640);
}

fn restartHook(ctx: ?*anyopaque) bool {
    const c: *HookCtx = @ptrCast(@alignCast(ctx.?));
    if (c.cfg.restart_fn) |f| return f(c.cfg.restart_ctx);
    if (!proc.succeeds(c.cfg.alloc, &.{ c.cfg.systemctl_bin, "restart", c.cfg.xray_service }, 30_000)) return false;
    return proc.succeeds(c.cfg.alloc, &.{ c.cfg.systemctl_bin, "is-active", "--quiet", c.cfg.xray_service }, 30_000);
}

fn verifyHook(ctx: ?*anyopaque) bool {
    const c: *HookCtx = @ptrCast(@alignCast(ctx.?));
    const got = fs.fileSha256NoFollow(c.managed_path) catch return false;
    return std.mem.eql(u8, &got, &c.committed_sha);
}

fn commitHook(ctx: ?*anyopaque) anyerror!void {
    const c: *HookCtx = @ptrCast(@alignCast(ctx.?));
    if (!c.is_auto) return;
    c.root.auto.recordApply(c.rid, c.aoi) catch return error.Ledger;
}

fn rollbackHook(ctx: ?*anyopaque) anyerror!void {
    const c: *HookCtx = @ptrCast(@alignCast(ctx.?));
    if (!c.is_auto) return;
    c.root.auto.recordRollback(c.aoi) catch return error.Ledger;
}

fn compileFailureName(err: anyerror) []const u8 {
    return switch (err) {
        compiler.CompileError.NotAnObject => "config must be an object",
        compiler.CompileError.InvalidOperation => "invalid operation",
        compiler.CompileError.UnsupportedOperation => "unsupported operation",
        compiler.CompileError.MissingManagedRuleId => "missing valid managedRuleId",
        compiler.CompileError.UnsafeCharacters => "unsafe characters in parameter",
        compiler.CompileError.ParameterTooLong => "parameter too long",
        compiler.CompileError.AbsolutePath => "parameter must not be an absolute path",
        compiler.CompileError.EmptyParameter => "parameter must be a non-empty string",
        compiler.CompileError.TooManyParams => "operation has too many params",
        compiler.CompileError.UnsafeParams => "unsafe operation params",
        compiler.CompileError.IndexOutOfRange => "rule index out of range",
        compiler.CompileError.RuleNotManaged => "rule is not Rill-managed",
        compiler.CompileError.IdentityMismatch => "rule identity != managedRuleId",
        compiler.CompileError.UnsupportedSelector => "unsupported selectorType",
        compiler.CompileError.NoRouting => "config has no routing object",
        compiler.CompileError.RulesNotList => "config routing.rules is not a list",
        compiler.CompileError.TooManyRules => "config has too many routing rules",
        compiler.CompileError.InsertPositionOutOfRange => "insert position out of range",
        compiler.CompileError.MoveTargetOutOfRange => "move toIndex out of range",
        compiler.CompileError.OutOfMemory => "out of memory",
        else => "managed config compile error",
    };
}

fn txnFailureName(err: anyerror) []const u8 {
    return switch (err) {
        root_txn.TxError.GenerationMismatch => "generation mismatch",
        root_txn.TxError.CandidatePreValidation => "candidate_pre_validation_failed",
        root_txn.TxError.LiveRestartFailed => "live_restart_failed",
        root_txn.TxError.VerifyFailed => "verify_failed",
        root_txn.TxError.RestoreVerification => "restore_verification_failed",
        root_txn.TxError.RestoreRestartFailed => "restore_restart_failed",
        root_txn.TxError.RollbackUnverified => "rollbackUnverified",
        root_txn.TxError.CommitDigest => "commit_digest_mismatch",
        root_txn.TxError.InvalidRecommendationId => "invalid recommendationId",
        root_txn.TxError.FaultInjected => "fault_injected",
        else => @errorName(err),
    };
}

fn runTransaction(
    alloc: Allocator,
    cfg: Config,
    root: *policy.RootExecutionPolicy,
    txn: *root_txn.RootTransaction,
    request: util.Value,
    now: i64,
) !util.Value {
    const rid = util.getStr(request, "recommendationId") orelse return error.InvalidRecommendationId;
    const text = fs.readFileAlloc(alloc, cfg.managed_config_path, MAX_MANAGED_CONFIG_BYTES) catch
        return rejected(alloc, request, "managed config unreadable", now);
    const ops = util.get(request, "operations") orelse util.arrAlloc(alloc);
    if (!util.isArr(ops)) return rejected(alloc, request, "apply request has no operations", now);
    const compiled = compiler.compileText(alloc, text, ops.array.items) catch |err| {
        return rejected(alloc, request, compileFailureName(err), now);
    };
    const candidate = try util.canonicalAlloc(alloc, compiled);
    const committed_sha = util.sha256Hex(candidate);
    const is_auto = util.eql(util.getStr(request, "applyType") orelse "", "auto");
    const aoi = try root_txn.autoOutcomeId(alloc, request);

    var hctx = HookCtx{
        .cfg = &cfg,
        .managed_path = cfg.managed_config_path,
        .candidate = candidate,
        .committed_sha = committed_sha,
        .root = root,
        .rid = rid,
        .aoi = aoi,
        .is_auto = is_auto,
    };
    const hooks = root_txn.Hooks{
        .ctx = &hctx,
        .apply_fn = applyHook,
        .verify_fn = verifyHook,
        .pre_verify_fn = preVerifyHook,
        .restart_fn = restartHook,
        .commit_hook = if (is_auto) commitHook else null,
        .rollback_hook = if (is_auto) rollbackHook else null,
    };
    const outcome = txn.apply(request, cfg.managed_config_path, hooks, candidate, now) catch |err| {
        return rejected(alloc, request, txnFailureName(err), now);
    };
    root.writeProjection(cfg.root_policy_projection_path) catch {};

    const status = if (util.eql(outcome.terminal, "committed")) "committed" else if (util.eql(outcome.terminal, "rollbackUnverified")) "rollbackUnverified" else "rolledBack";
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putStr(&o, "recommendationId", rid);
    try util.putStr(&o, "status", status);
    const none = util.arrAlloc(alloc);
    try util.put(&o, "blockedBy", none);
    try util.put(&o, "configurationGeneration", util.get(request, "configurationGeneration") orelse .null);
    try util.put(&o, "nextConfigurationGeneration", util.get(outcome.result, "nextConfigurationGeneration") orelse .null);
    try util.put(&o, "planSha256", util.get(request, "planSha256") orelse .null);
    try util.put(&o, "sourceConfigSha256", util.get(request, "sourceConfigSha256") orelse .null);
    try util.putStr(&o, "committedConfigSha256", try alloc.dupe(u8, &committed_sha));
    try util.put(&o, "resultSha256", util.get(outcome.result, "resultSha256") orelse .null);
    try util.put(&o, "receiptSha256", util.get(outcome.receipt, "resultSha256") orelse .null);
    try util.putInt(&o, "committedAtEpochSeconds", now);
    return o;
}

// ------------------------------------------------------------------- driver

fn settleClaim(alloc: Allocator, cfg: Config, claim_path: []const u8) void {
    const done = std.fmt.allocPrint(alloc, "{s}/apply.done", .{cfg.spool_dir}) catch return;
    if (fs.exists(claim_path)) fs.rename(claim_path, done) catch {};
}

pub fn run(alloc: Allocator, cfg: Config) !util.Value {
    const now = util.nowSeconds();
    if (spoolCheck(alloc, cfg)) |msg| return rejected(alloc, null, msg, now);
    const request_path = try std.fmt.allocPrint(alloc, "{s}/apply.json", .{cfg.spool_dir});
    const claim_path = try std.fmt.allocPrint(alloc, "{s}/apply.claim", .{cfg.spool_dir});

    var changed = root_txn.RootTransaction.init(alloc, cfg.txn_root, try std.fmt.allocPrint(alloc, "{s}/delivery", .{cfg.state_root}), cfg.generation_path);
    var root = policy.RootExecutionPolicy.load(alloc, cfg.root_dir, null, .{}) catch null;

    var recovered: ?util.Value = null;
    // Phase 1: settle an interrupted claim FIRST (crash/reboot left it).
    if (fs.exists(claim_path)) {
        if (fs.isSymlink(claim_path)) {
            quarantine(alloc, cfg, claim_path, "claim-symlink", now);
        } else if (root) |*r| {
            recovered = (try recoverAndReport(alloc, cfg, &changed, r, claim_path, now)) orelse blk: {
                quarantine(alloc, cfg, claim_path, "claim-unrecoverable", now);
                break :blk try blocked(alloc, null, &[_][]const u8{"apply_in_progress"}, now);
            };
            settleClaim(alloc, cfg, claim_path);
        } else {
            quarantine(alloc, cfg, claim_path, "claim-unrecoverable", now);
        }
    }

    // Phase 2: claim and process a pending request.
    if (!fs.exists(request_path)) {
        if (recovered) |r| return r;
        return noPending(alloc, now);
    }
    if (!fs.isRegularNoFollow(request_path) or fs.isSymlink(request_path)) {
        return rejected(alloc, null, "apply request is not a regular file", now);
    }
    if (checkSpoolFile(request_path, cfg.allowed_producer_uids, cfg.euid)) |msg| {
        return rejected(alloc, null, msg, now);
    }
    fs.rename(request_path, claim_path) catch return rejected(alloc, null, "apply request already claimed", now);
    defer settleClaim(alloc, cfg, claim_path);

    var req: ?util.Value = null;
    const parsed = fs.readJson(alloc, claim_path) catch {
        quarantine(alloc, cfg, claim_path, "rejected", now);
        return rejected(alloc, null, "apply request unreadable", now);
    };
    if (!util.isObj(parsed.value)) {
        quarantine(alloc, cfg, claim_path, "rejected", now);
        return rejected(alloc, null, "apply request must be an object", now);
    }
    req = try util.clone(alloc, parsed.value);
    if (validateRequest(alloc, req.?, now)) |msg| {
        quarantine(alloc, cfg, claim_path, "rejected", now);
        return rejected(alloc, req, msg, now);
    }
    const request = req.?;

    // Release gate (hard feature manifest).
    const release = try policy.ReleaseCapabilities.load(alloc, cfg.release_capabilities_path);
    var reasons = std.array_list.Managed([]const u8).init(alloc);
    const apply_type = util.getStr(request, "applyType").?;
    if (util.eql(apply_type, "manual")) {
        if (!release.isSupported("routeAssist")) try reasons.append("feature_not_supported") else if (!release.isReleased("routeAssist")) try reasons.append("feature_not_released");
    } else {
        inline for (.{ "routeAssist", "boundedAuto" }) |feature| {
            if (!release.isSupported(feature)) try reasons.append("feature_not_supported") else if (!release.isReleased(feature)) try reasons.append("feature_not_released");
        }
    }
    if (reasons.items.len > 0) return blocked(alloc, req, reasons.items, now);

    // A compromised Runtime must not smuggle a gate through the request body.
    if (!util.eql(util.getStr(request, "mode") orelse "", "normal")) return blocked(alloc, req, &[_][]const u8{"mode_not_normal"}, now);
    if (util.eql(apply_type, "auto")) {
        if (!util.eql(util.getStr(request, "effectiveStage") orelse "", "auto"))
            return blocked(alloc, req, &[_][]const u8{"effective_stage_not_auto"}, now);
    } else if (!util.eql(util.getStr(request, "effectiveStage") orelse "", "assist") and
        !util.eql(util.getStr(request, "effectiveStage") orelse "", "auto"))
    {
        return blocked(alloc, req, &[_][]const u8{"effective_stage_not_assist"}, now);
    }

    // Root-authoritative authorization gate.
    const root_ptr: *policy.RootExecutionPolicy = if (root) |*r| r else {
        return blocked(alloc, req, &[_][]const u8{"root_policy_unavailable"}, now);
    };
    if (!root_ptr.integrity()) return blocked(alloc, req, &[_][]const u8{"root_policy_corrupt"}, now);
    reasons.clearRetainingCapacity();
    try rootGate(alloc, cfg, request, root_ptr, &reasons);
    if (reasons.items.len > 0) return blocked(alloc, req, reasons.items, now);

    // Managed config digest / generation binding against the CURRENT file.
    if (!fs.isFileNoFollow(cfg.managed_config_path) or fs.isSymlink(cfg.managed_config_path))
        return blocked(alloc, req, &[_][]const u8{"managed_config_missing"}, now);
    const current_sha = fs.fileSha256NoFollow(cfg.managed_config_path) catch
        return blocked(alloc, req, &[_][]const u8{"managed_config_missing"}, now);
    if (!util.eql(&current_sha, util.getStr(request, "sourceConfigSha256") orelse ""))
        return blocked(alloc, req, &[_][]const u8{"config_hash_mismatch"}, now);
    const generation = changed.generation();
    if (generation != (util.getInt(request, "configurationGeneration") orelse 0))
        return blocked(alloc, req, &[_][]const u8{"generation_mismatch"}, now);

    // Global recovery gate: final authority before any new mutation.
    if (!try globalRecoveryGate(alloc, cfg, &changed, root_ptr))
        return blocked(alloc, req, &[_][]const u8{"recovery_required"}, now);

    // Root intent proof for auto operations.
    if (try rootIntentProof(alloc, cfg, &changed, request, now)) |reason|
        return blocked(alloc, req, &[_][]const u8{reason}, now);

    return runTransaction(alloc, cfg, root_ptr, &changed, request, now);
}

// The root transaction work dir is `sha256(canonical JSON string did)`; kept
// here for the crash-recovery report and tests (same derivation as root_txn).
pub fn workDirFor(alloc: Allocator, txn_root: []const u8, decision_id: []const u8) ![]const u8 {
    const hex = try util.digestHex(alloc, .{ .string = decision_id });
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ txn_root, hex });
}

// --------------------------------------------------------------------- tests

const TestEnv = struct {
    tmp: util.TestTmp,
    base: []u8,

    fn deinit(self: *TestEnv) void {
        std.heap.smp_allocator.free(self.base);
        self.tmp.deinit();
    }
};

fn testEnv(alloc: Allocator, tag: []const u8) !TestEnv {
    var tmp = try util.TestTmp.init(tag);
    const base = try alloc.dupe(u8, tmp.pathBuf());
    return .{ .tmp = tmp, .base = base };
}

fn join(alloc: Allocator, a: []const u8, b: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ a, b });
}

fn write(path: []const u8, bytes: []const u8) !void {
    fs.mkdirp(fs.dirname(path)) catch {};
    try fs.writeAtomic(path, bytes, 0o644);
}

fn buildRequest(alloc: Allocator, source_sha: []const u8, generation: i64, epoch: i64, apply_type: []const u8, ops_json: []const u8) !util.Value {
    var req = util.objAlloc(alloc);
    try util.putInt(&req, "schemaVersion", 2);
    try util.putStr(&req, "recommendationId", "rec-native-1");
    const now = util.nowSeconds();
    try util.putInt(&req, "createdAtEpochSeconds", now - 10);
    try util.putInt(&req, "expiresAtEpochSeconds", now + 600);
    try util.putInt(&req, "configurationGeneration", generation);
    try util.putInt(&req, "executionEpoch", epoch);
    try util.putStr(&req, "recommendationType", "managed-route-intent-restore");
    try util.putStr(&req, "semanticFingerprint", "fp-1");
    try util.putStr(&req, "policySnapshotDigest", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try util.putStr(&req, "sourceConfigSha256", source_sha);
    try util.putStr(&req, "planSha256", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    try util.putStr(&req, "applyType", apply_type);
    try util.putStr(&req, "mode", "normal");
    try util.putStr(&req, "effectiveStage", if (util.eql(apply_type, "auto")) "auto" else "assist");
    var snapshot = util.objAlloc(alloc);
    inline for (.{ "routeAssist", "boundedAuto" }) |feature| {
        var e = util.objAlloc(alloc);
        try util.putBool(&e, "supported", true);
        try util.putBool(&e, "released", true);
        try util.put(&snapshot, feature, e);
    }
    try util.put(&req, "releaseSnapshot", snapshot);
    const ops = try util.parse(alloc, ops_json);
    try util.put(&req, "operations", ops.value);
    const digest = try payload.requestDigest(alloc, req);
    try util.putStr(&req, "requestSha256", digest);
    return req;
}

fn setup(alloc: Allocator, env: *TestEnv, apply_type: []const u8) !struct { cfg: Config, request: util.Value } {
    const base = env.base;
    const state_root = try join(alloc, base, "state");
    const txn_root = try join(alloc, base, "txn");
    const spool = try join(alloc, base, "spool");
    const managed = try join(alloc, base, "xray/config.json");
    const release = try join(alloc, base, "release.json");
    const root_dir = try join(alloc, base, "root");
    const generation = try join(alloc, base, "root/generation");
    const projection = try join(alloc, base, "root/projection.json");
    const xray = try join(alloc, base, "fake-xray");
    fs.mkdirp(spool) catch {};
    fs.mkdirp(root_dir) catch {};
    fs.mkdirp(txn_root) catch {};

    const managed_json =
        \\{"routing":{"rules":[{"type":"field","domain":["user.example"],"outboundTag":"proxy"}]},"inbounds":[]}
    ;
    try write(managed, managed_json);
    try write(release,
        \\{"schemaVersion":1,"features":{"routeAssist":{"supported":true,"released":true},"boundedAuto":{"supported":true,"released":true}}}
    );
    try write(generation, "0\n");
    var pol = util.objAlloc(alloc);
    try util.putInt(&pol, "schemaVersion", 1);
    try util.putInt(&pol, "executionEpoch", 5);
    try util.putBool(&pol, "autoConfirmed", true);
    try util.put(&pol, "autoConfirmedAtEpochSeconds", .null);
    try util.putStr(&pol, "mode", "normal");
    try util.putStr(&pol, "routeStage", "auto");
    try fs.writeJson(alloc, try join(alloc, root_dir, "execution-policy.json"), pol, 0o600);
    // Fake xray: exit 0 for `run -test`.
    try write(xray, "#!/bin/sh\nexit 0\n");
    fs.chmod(xray, 0o755);

    const sha_raw = try fs.fileSha256NoFollow(managed);
    const sha = try alloc.dupe(u8, &sha_raw);
    const ops =
        \\[{"op":"routingRule.insert","managedScope":true,"params":{"managedRuleId":"rule-1","selectorType":"domain","selectorValue":["a.example"],"outboundTag":"direct"}}]
    ;
    const request = try buildRequest(alloc, sha, 0, 5, apply_type, ops);
    try fs.writeJson(alloc, try join(alloc, spool, "apply.json"), request, 0o644);

    return .{
        .cfg = .{
            .alloc = alloc,
            .state_root = state_root,
            .txn_root = txn_root,
            .spool_dir = spool,
            .managed_config_path = managed,
            .release_capabilities_path = release,
            .root_dir = root_dir,
            .root_policy_projection_path = projection,
            .generation_path = generation,
            .xray_bin = xray,
            .xray_service = "xray",
            .rill_config_path = try join(alloc, base, "rill-config.json"),
            .allowed_producer_uids = &.{},
            .euid = std.os.linux.geteuid(),
            .restart_fn = struct {
                fn ok(_: ?*anyopaque) bool {
                    return true;
                }
            }.ok,
        },
        .request = request,
    };
}

test "manual apply commits, bumps generation and rewrites only the managed rule" {
    const alloc = std.heap.smp_allocator;
    var env = testEnv(alloc, "apply-commit") catch return error.SkipZigTest;
    defer env.deinit();
    const s = try setup(alloc, &env, "manual");
    const out = try run(alloc, s.cfg);
    try std.testing.expectEqualStrings("committed", util.getStr(out, "status").?);
    const gen = try fs.readFileAlloc(alloc, s.cfg.generation_path, 64);
    try std.testing.expectEqualStrings("1\n", gen);
    const live = try fs.readFileAlloc(alloc, s.cfg.managed_config_path, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, live, "rill-managed-") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "user.example") != null);
    // Terminal transaction state and delivery artifact exist for the Runtime.
    const w = try workDirFor(alloc, s.cfg.txn_root, "rec-native-1");
    const state = try fs.readFileAlloc(alloc, try join(alloc, w, "state.json"), 4096);
    try std.testing.expect(std.mem.indexOf(u8, state, "committed") != null);
    try std.testing.expect(fs.isRegularNoFollow(try join(alloc, w, "commit-bundle.json")));
    try std.testing.expect(fs.exists(try join(alloc, s.cfg.state_root, "delivery/route-delivery.json")));
}

test "candidate pre-validation failure leaves the host untouched" {
    const alloc = std.heap.smp_allocator;
    var env = testEnv(alloc, "apply-preverify") catch return error.SkipZigTest;
    defer env.deinit();
    const s = try setup(alloc, &env, "manual");
    // Make the official pre-test fail.
    try write(s.cfg.xray_bin, "#!/bin/sh\nexit 1\n");
    fs.chmod(s.cfg.xray_bin, 0o755);
    const before = try fs.fileSha256NoFollow(s.cfg.managed_config_path);
    const out = try run(alloc, s.cfg);
    try std.testing.expectEqualStrings("rejected", util.getStr(out, "status").?);
    const reasons = util.get(out, "blockedBy").?;
    try std.testing.expectEqualStrings("candidate_pre_validation_failed", reasons.array.items[0].string);
    const after = try fs.fileSha256NoFollow(s.cfg.managed_config_path);
    try std.testing.expectEqualStrings(&before, &after);
    const gen = try fs.readFileAlloc(alloc, s.cfg.generation_path, 64);
    try std.testing.expectEqualStrings("0\n", gen);
}

test "config digest mismatch is blocked before any mutation" {
    const alloc = std.heap.smp_allocator;
    var env = testEnv(alloc, "apply-sha") catch return error.SkipZigTest;
    defer env.deinit();
    const s = try setup(alloc, &env, "manual");
    try write(s.cfg.managed_config_path,
        \\{"routing":{"rules":[{"type":"field","domain":["other.example"],"outboundTag":"proxy"}]}}
    );
    const before = try fs.fileSha256NoFollow(s.cfg.managed_config_path);
    const out = try run(alloc, s.cfg);
    try std.testing.expectEqualStrings("blocked", util.getStr(out, "status").?);
    try std.testing.expectEqualStrings("config_hash_mismatch", util.get(out, "blockedBy").?.array.items[0].string);
    const after = try fs.fileSha256NoFollow(s.cfg.managed_config_path);
    try std.testing.expectEqualStrings(&before, &after);
}

test "release gate blocks a non-released feature" {
    const alloc = std.heap.smp_allocator;
    var env = testEnv(alloc, "apply-release") catch return error.SkipZigTest;
    defer env.deinit();
    const s = try setup(alloc, &env, "manual");
    try write(s.cfg.release_capabilities_path.?,
        \\{"schemaVersion":1,"features":{"routeAssist":{"supported":true,"released":false},"boundedAuto":{"supported":true,"released":false}}}
    );
    const out = try run(alloc, s.cfg);
    try std.testing.expectEqualStrings("blocked", util.getStr(out, "status").?);
    try std.testing.expectEqualStrings("feature_not_released", util.get(out, "blockedBy").?.array.items[0].string);
}

test "no pending request reports the stable blocked contract" {
    const alloc = std.heap.smp_allocator;
    var env = testEnv(alloc, "apply-none") catch return error.SkipZigTest;
    defer env.deinit();
    const s = try setup(alloc, &env, "manual");
    fs.unlinkStrict(try join(alloc, s.cfg.spool_dir, "apply.json")) catch {};
    const out = try run(alloc, s.cfg);
    try std.testing.expectEqualStrings("blocked", util.getStr(out, "status").?);
    try std.testing.expectEqualStrings("no_pending_request", util.get(out, "blockedBy").?.array.items[0].string);
}
