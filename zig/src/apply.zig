//! Root apply executor: spool claim/validation, current release/root gates,
//! independent root-intent proof, constrained candidate compilation and the
//! durable RootTransaction execution/recovery loop.
//!
//! No request-controlled path, argv or JSON patch reaches the host.  Process
//! execution is limited to the configured xray binary with fixed arguments and
//! `/bin/systemctl restart|is-active xray`.  Production release defaults stay
//! closed in policy.ReleaseCapabilities.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const policy = @import("policy.zig");
const route = @import("route.zig");
const route_compiler = @import("route_compiler.zig");
const root_txn = @import("root_txn.zig");
const observer = @import("observer.zig");
const process_util = @import("process_util.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_REQUEST_BYTES: u64 = 256 * 1024;
pub const DEFAULT_RILL_CONFIG_PATH = "/etc/rill-xray-agent/config.json";

pub const Process = struct {
    io: std.Io,
    xray_test: ?*const fn (ctx: ?*anyopaque, io: std.Io, xray_bin: []const u8, path: []const u8) bool = null,
    restart: ?*const fn (ctx: ?*anyopaque, io: std.Io, service: []const u8) bool = null,
    ctx: ?*anyopaque = null,
};

pub const Config = struct {
    state_root: []const u8,
    txn_root: []const u8,
    spool_dir: []const u8,
    /// Must be supplied by the host deployment / main; empty fails closed.
    managed_config_path: []const u8,
    release_capabilities_path: ?[]const u8,
    root_dir: []const u8,
    root_policy_projection_path: []const u8,
    generation_path: []const u8,
    xray_bin: []const u8,
    rill_config_path: []const u8 = DEFAULT_RILL_CONFIG_PATH,
    xray_service: []const u8 = "xray",
    allowed_producer_uids: []const u32,
    euid: u32,
    /// Null uses the real bounded xray/systemctl process boundary.  Tests can
    /// inject function pointers without touching release or policy gates.
    process: ?Process = null,
};

const Exec = struct {
    alloc: Allocator,
    cfg: Config,
    now: i64,
    root: policy.RootExecutionPolicy,
    txn: root_txn.Transaction,
    request: ?util.Value = null,
    request_parsed: ?util.Parsed = null,
    committed_sha: ?[64]u8 = null,
    candidate_bytes: ?[]const u8 = null,

    fn init(alloc: Allocator, cfg: Config) !Exec {
        return .{
            .alloc = alloc,
            .cfg = cfg,
            .now = util.nowSeconds(),
            .root = try policy.RootExecutionPolicy.load(alloc, cfg.root_dir, null, .{}),
            .txn = root_txn.Transaction.init(alloc, .{
                .root = cfg.txn_root,
                .delivery = try std.fmt.allocPrint(alloc, "{s}/delivery", .{cfg.state_root}),
                .generation_file = cfg.generation_path,
                .expected_managed_path = cfg.managed_config_path,
            }),
        };
    }

    fn deinit(self: *Exec) void {
        self.txn.deinit();
        if (self.request_parsed) |*p| p.deinit();
    }

    // ------------------------------------------------------------- results

    fn baseResult(self: *Exec, status: []const u8, req: ?util.Value) !util.Value {
        var o = util.objAlloc(self.alloc);
        try put(self.alloc, &o, "schemaVersion", 1);
        try put(self.alloc, &o, "status", status);
        if (req) |r| {
            // The claim parser is released by Exec.deinit before main emits
            // the returned JSON, so clone every referenced scalar/object.
            inline for (.{ "recommendationId", "configurationGeneration", "planSha256", "sourceConfigSha256" }) |key| {
                const value = util.get(r, key) orelse .null;
                const owned = try util.clone(self.alloc, value);
                try put(self.alloc, &o, key, owned);
            }
        } else {
            // Rejection without a claim still reports the request columns as
            // null, exactly like the Python oracle's _error_result.
            try put(self.alloc, &o, "recommendationId", .null);
            try put(self.alloc, &o, "configurationGeneration", .null);
            try put(self.alloc, &o, "planSha256", .null);
            try put(self.alloc, &o, "sourceConfigSha256", .null);
        }
        return o;
    }

    fn blocked(self: *Exec, req: ?util.Value, reasons: []const []const u8) !util.Value {
        var o = try self.baseResult("blocked", req);
        if (req == null) {
            // A no-request outcome in the Python oracle carries only
            // {schemaVersion, status, blockedBy, committedAtEpochSeconds};
            // blocked(with request) does carry the request columns.
            _ = o.object.orderedRemove("recommendationId");
            _ = o.object.orderedRemove("configurationGeneration");
            _ = o.object.orderedRemove("planSha256");
            _ = o.object.orderedRemove("sourceConfigSha256");
        }
        var arr = std.json.Array.init(self.alloc);
        for (reasons) |reason| try arr.append(.{ .string = reason });
        try put(self.alloc, &o, "blockedBy", util.Value{ .array = arr });
        try put(self.alloc, &o, "committedAtEpochSeconds", self.now);
        return o;
    }

    fn rejected(self: *Exec, req: ?util.Value, message: []const u8) !util.Value {
        var o = try self.baseResult("rejected", req);
        var arr = std.json.Array.init(self.alloc);
        const bounded = message[0..@min(message.len, 200)];
        try arr.append(.{ .string = bounded });
        try put(self.alloc, &o, "blockedBy", util.Value{ .array = arr });
        try put(self.alloc, &o, "committedAtEpochSeconds", self.now);
        return o;
    }

    fn noPending(self: *Exec) !util.Value {
        return self.blocked(null, &.{"no_pending_request"});
    }

    fn progressResult(self: *Exec, req: ?util.Value) !util.Value {
        return self.blocked(req, &.{"apply_in_progress"});
    }

    fn terminalResult(self: *Exec, req: util.Value, status: []const u8, next_gen: ?i64, result_sha: ?[]const u8, receipt_sha: ?[]const u8) !util.Value {
        var o = try self.baseResult(status, req);
        const empty = std.json.Array.init(self.alloc);
        try put(self.alloc, &o, "blockedBy", util.Value{ .array = empty });
        if (next_gen) |g| try put(self.alloc, &o, "nextConfigurationGeneration", g) else try put(self.alloc, &o, "nextConfigurationGeneration", .null);
        if (self.committed_sha) |*sha| {
            try put(self.alloc, &o, "committedConfigSha256", sha);
        } else try put(self.alloc, &o, "committedConfigSha256", .null);
        if (result_sha) |sha| try put(self.alloc, &o, "resultSha256", sha) else try put(self.alloc, &o, "resultSha256", .null);
        if (receipt_sha) |sha| try put(self.alloc, &o, "receiptSha256", sha) else try put(self.alloc, &o, "receiptSha256", .null);
        try put(self.alloc, &o, "committedAtEpochSeconds", self.now);
        return o;
    }

    // --------------------------------------------------------------- spool

    fn checkSpoolFile(self: *Exec, path: []const u8) ?[]const u8 {
        const st = fs.statNoFollow(path) catch return "spool unreadable";
        if (!fs.isRegularNoFollow(path) or fs.isSymlink(path)) return "spool entry must be a regular non-symlink file";
        if (st.nlink > 1) return "spool entry has multiple links";
        var owner_ok = false;
        for (self.cfg.allowed_producer_uids) |uid| if (uid == st.uid) {
            owner_ok = true;
        };
        if (self.cfg.euid == st.uid) owner_ok = true;
        if (!owner_ok) return "spool entry owner not allowed";
        if ((st.mode & 0o022) != 0) return "spool entry is group/world writable";
        if (st.size == 0 or st.size > MAX_REQUEST_BYTES) return "spool entry size out of bounds";
        return null;
    }

    fn spoolOkay(self: *Exec) ?[]const u8 {
        if (fs.isSymlink(self.cfg.spool_dir) or !fs.isDirNoFollow(self.cfg.spool_dir)) return "spool dir missing or symlink";
        const st = fs.statNoFollow(self.cfg.spool_dir) catch return "spool dir missing or symlink";
        if (st.uid != self.cfg.euid) return "spool dir owner not allowed";
        return null;
    }

    fn pathInSpool(self: *Exec, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.cfg.spool_dir, name });
    }

    fn quarantine(self: *Exec, claim: []const u8, reason: []const u8) void {
        const qdir = std.fmt.allocPrint(self.alloc, "{s}/quarantine", .{self.cfg.spool_dir}) catch return;
        fs.mkdirp(qdir) catch return;
        const basename = std.fs.path.basename(claim);
        const dest = std.fmt.allocPrint(self.alloc, "{s}/{s}-{s}-{d}", .{ qdir, basename, reason, self.now }) catch return;
        fs.rename(claim, dest) catch {};
    }

    fn settleClaim(self: *Exec, claim: []const u8) void {
        if (!fs.exists(claim)) return;
        const done = self.pathInSpool("apply.done") catch return;
        // os.replace semantics: rename over an existing done marker.
        if (fs.exists(done)) fs.unlinkStrict(done) catch {};
        fs.rename(claim, done) catch {};
    }

    fn readAndValidateRequest(self: *Exec, claim: []const u8) !util.Value {
        if (self.checkSpoolFile(claim)) |message| return errorWithMessage(message);
        const bytes = fs.readFileAlloc(self.alloc, claim, MAX_REQUEST_BYTES) catch return errorWithMessage("apply request unreadable");
        defer self.alloc.free(bytes);
        if (bytes.len == 0 or bytes.len > MAX_REQUEST_BYTES) return errorWithMessage("apply request size out of bounds");
        if (route_compiler.hasDuplicateKeys(self.alloc, bytes) catch return errorWithMessage("apply request duplicate key or invalid JSON"))
            return errorWithMessage("apply request contains duplicate keys");
        var parsed = util.parse(self.alloc, bytes) catch return errorWithMessage("apply request unreadable");
        errdefer parsed.deinit();
        if (!util.isObj(parsed.value)) return errorWithMessage("apply request must be an object");
        const canonical = util.canonicalAlloc(self.alloc, parsed.value) catch return errorWithMessage("apply request oversized");
        defer self.alloc.free(canonical);
        if (canonical.len > MAX_REQUEST_BYTES) return errorWithMessage("apply request oversized");
        if (route_compiler.validateRequest(self.alloc, parsed.value, self.now)) |message|
            return errorWithMessage(message);
        if (!route_compiler.checkRequestDigest(self.alloc, parsed.value))
            return errorWithMessage("apply request digest mismatch");
        self.request_parsed = parsed;
        self.request = parsed.value;
        return parsed.value;
    }

    // ---------------------------------------------------------- host reads

    fn readLiveConfig(self: *Exec) !struct { parsed: util.Parsed, sha: [64]u8 } {
        if (self.cfg.managed_config_path.len == 0) return error.ManagedConfigMissing;
        if (fs.isSymlink(self.cfg.managed_config_path) or !fs.isRegularNoFollow(self.cfg.managed_config_path))
            return error.ManagedConfigMissing;
        const bytes = fs.readFileAlloc(self.alloc, self.cfg.managed_config_path, 16 * 1024 * 1024) catch
            return error.ManagedConfigMissing;
        const sha = util.sha256Hex(bytes);
        const parsed = util.parse(self.alloc, bytes) catch {
            self.alloc.free(bytes);
            return error.ManagedConfigUnreadable;
        };
        self.alloc.free(bytes);
        if (!util.isObj(parsed.value)) {
            var p = parsed;
            p.deinit();
            return error.ManagedConfigUnreadable;
        }
        return .{ .parsed = parsed, .sha = sha };
    }

    // --------------------------------------------------------------- gates

    fn releaseBlocked(self: *Exec, req: util.Value, reasons: *std.array_list.Managed([]const u8)) !void {
        const release = try policy.ReleaseCapabilities.load(self.alloc, self.cfg.release_capabilities_path);
        const apply_type = util.getStr(req, "applyType").?;
        if (util.eql(apply_type, "manual")) {
            if (!release.isSupported("routeAssist")) try reasons.append("feature_not_supported") else if (!release.isReleased("routeAssist")) try reasons.append("feature_not_released");
        } else {
            inline for (.{ "routeAssist", "boundedAuto" }) |feature| {
                if (!release.isSupported(feature)) try reasons.append("feature_not_supported") else if (!release.isReleased(feature)) try reasons.append("feature_not_released");
            }
        }
    }

    fn rootBlocked(self: *Exec, req: util.Value, reasons: *std.array_list.Managed([]const u8), live: util.Value, rules: util.Value) !void {
        if (!self.root.integrity()) {
            try reasons.append("root_policy_corrupt");
            return;
        }
        if (!util.eql(self.root.mode(), "normal")) try reasons.append("root_mode_not_normal");
        const epoch = util.getInt(req, "executionEpoch") orelse 0;
        if (epoch != self.root.epoch()) try reasons.append("execution_epoch_mismatch");
        const apply_type = util.getStr(req, "applyType").?;
        if (util.eql(apply_type, "manual")) {
            if (!util.eql(self.root.routeStage(), "assist") and !util.eql(self.root.routeStage(), "auto"))
                try reasons.append("route_stage_not_assist");
        } else {
            if (!util.eql(self.root.routeStage(), "auto")) try reasons.append("route_stage_not_auto");
            const ops = util.get(req, "operations") orelse .null;
            const risk = route.overallRisk(ops, rules);
            const decision = self.root.evaluateAuto(self.alloc, util.getStr(req, "recommendationId").?, epoch, risk, ops) catch {
                try reasons.append("root_policy_corrupt");
                return;
            };
            for (decision.blocked.items) |reason| try reasons.append(reason);
            _ = live;
        }
    }

    fn globalRecoveryBlocked(self: *Exec) !bool {
        var scan = self.txn.scanRecoveryState() catch return true;
        var any_required = false;
        for (scan.entries) |entry| if (entry.recovery_required) {
            any_required = true;
            break;
        };
        if (!any_required) {
            scan.deinit(self.alloc);
            return false;
        }
        scan.deinit(self.alloc);
        const recovered = self.txn.recoverAll() catch return true;
        for (recovered) |name| self.alloc.free(name);
        self.alloc.free(recovered);
        self.reconcileLedger();
        scan = self.txn.scanRecoveryState() catch return true;
        defer scan.deinit(self.alloc);
        for (scan.entries) |entry| if (entry.recovery_required) return true;
        return false;
    }

    fn reconcileLedger(self: *Exec) void {
        const names = fs.listNamesStrict(self.alloc, self.cfg.txn_root) catch return;
        defer {
            for (names) |name| self.alloc.free(name);
            self.alloc.free(names);
        }
        for (names) |name| {
            const w = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.cfg.txn_root, name }) catch continue;
            defer self.alloc.free(w);
            const req_path = std.fmt.allocPrint(self.alloc, "{s}/request.json", .{w}) catch continue;
            defer self.alloc.free(req_path);
            var req_parsed = fs.readJson(self.alloc, req_path) catch continue;
            defer req_parsed.deinit();
            const req = req_parsed.value;
            if (!util.isObj(req) or !util.eql(util.getStr(req, "applyType") orelse "", "auto")) continue;
            const state_path = std.fmt.allocPrint(self.alloc, "{s}/state.json", .{w}) catch continue;
            defer self.alloc.free(state_path);
            var state_parsed = fs.readJson(self.alloc, state_path) catch continue;
            defer state_parsed.deinit();
            const state = util.getStr(state_parsed.value, "state") orelse continue;
            const rid = util.getStr(req, "recommendationId") orelse continue;
            const aoi = root_txn.autoOutcomeIdFor(self.alloc, req) catch null;
            if (util.eql(state, "committed")) {
                self.root.auto.recordApply(rid, if (aoi) |id| &id else null) catch {};
            } else if (util.eql(state, "rolledBack") or util.eql(state, "rollbackUnverified")) {
                const before = util.getBool(self.root.auto.state, "fuseOpen") orelse false;
                self.root.auto.recordRollback(if (aoi) |id| &id else null) catch {};
                const after = util.getBool(self.root.auto.state, "fuseOpen") orelse false;
                if (!before and after) self.bumpEpochForFuse();
            }
        }
    }

    fn bumpEpochForFuse(self: *Exec) void {
        // RootExecutionPolicy persists its policy object through private
        // fields only inside policy.zig.  Re-load after the auto ledger write
        // and use a stage-preserving transition to persist one epoch bump.
        // setRouteStage is idempotent for the same stage, so it cannot be used
        // as a bump.  Keep this explicit file update limited to executionEpoch
        // and preserve every other root field.
        const path = std.fmt.allocPrint(self.alloc, "{s}/execution-policy.json", .{self.cfg.root_dir}) catch return;
        defer self.alloc.free(path);
        var parsed = fs.readJson(self.alloc, path) catch return;
        defer parsed.deinit();
        if (!util.isObj(parsed.value)) return;
        const ptr = parsed.value.object.getPtr("executionEpoch") orelse return;
        const old = util.getInt(parsed.value, "executionEpoch") orelse return;
        ptr.* = .{ .integer = old + 1 };
        fs.writeJson(self.alloc, path, parsed.value, 0o600) catch {};
        self.root = policy.RootExecutionPolicy.load(self.alloc, self.cfg.root_dir, null, .{}) catch self.root;
    }

    fn rootIntentBlocked(self: *Exec, req: util.Value, live: util.Value, whole_sha: []const u8) !?[]const u8 {
        if (!util.eql(util.getStr(req, "applyType") orelse "", "auto")) return null;
        if (self.cfg.rill_config_path.len == 0 or fs.isSymlink(self.cfg.rill_config_path) or
            !fs.isRegularNoFollow(self.cfg.rill_config_path)) return "auto_intent_unavailable";
        var intent_parsed = fs.readJson(self.alloc, self.cfg.rill_config_path) catch return "auto_intent_unavailable";
        defer intent_parsed.deinit();
        const intent = util.get(intent_parsed.value, "managedRouteIntent") orelse return "auto_intent_unavailable";
        if (!util.isObj(intent)) return "auto_intent_unavailable";
        const routing = util.get(live, "routing") orelse return "auto_intent_live_config_unreadable";
        if (!util.isObj(routing)) return "auto_intent_live_config_unreadable";
        const generation = self.txn.generation() catch return "generation_unavailable";
        const topology = observer.projectTopology(self.alloc, routing, generation, whole_sha, self.now, intent) catch
            return "auto_intent_analysis_failed";
        const rec = route.analyze(self.alloc, topology, self.now) catch return "auto_intent_analysis_failed";
        var expected = util.arrAlloc(self.alloc);
        if (util.eql(util.getStr(rec, "recommendationType") orelse "", "managed-route-intent-restore")) {
            const rules = util.get(topology, "rules") orelse .null;
            const plan = route.operationsFromRecommendation(self.alloc, rec, rules) catch
                return "auto_intent_analysis_failed";
            if (plan.actionable) expected = plan.ops;
        }
        const expected_canon = route.canonicalizeOperations(self.alloc, expected) catch return "auto_intent_analysis_failed";
        const request_ops = util.get(req, "operations") orelse .null;
        const request_canon = route.canonicalizeOperations(self.alloc, request_ops) catch return "auto_intent_mismatch";
        const expected_sha = util.digestHex(self.alloc, expected_canon) catch return "auto_intent_analysis_failed";
        const request_sha = util.digestHex(self.alloc, request_canon) catch return "auto_intent_mismatch";
        if (!std.mem.eql(u8, &expected_sha, &request_sha)) return "auto_intent_mismatch";
        return null;
    }

    // -------------------------------------------------------- transaction

    fn xrayTest(ctx: ?*anyopaque, path: []const u8) bool {
        const exec: *Exec = @ptrCast(@alignCast(ctx.?));
        if (exec.cfg.process) |p| {
            if (p.xray_test) |f| return f(p.ctx, p.io, exec.cfg.xray_bin, path);
            return process_util.xrayTest(exec.alloc, p.io, exec.cfg.xray_bin, path);
        }
        return false;
    }

    fn applyManaged(ctx: ?*anyopaque) anyerror!void {
        const exec: *Exec = @ptrCast(@alignCast(ctx.?));
        const bytes = exec.candidate_bytes orelse return error.CandidateMissing;
        // root_txn already created/preserved the private backup.  The live
        // candidate write is atomic, fsync'd and group-readable (0640).
        try fs.writeAtomic(exec.cfg.managed_config_path, bytes, 0o640);
    }

    fn verifyManaged(ctx: ?*anyopaque) bool {
        const exec: *Exec = @ptrCast(@alignCast(ctx.?));
        const want = exec.committed_sha orelse return false;
        const got = fs.fileSha256NoFollow(exec.cfg.managed_config_path) catch return false;
        return std.mem.eql(u8, &got, &want);
    }

    fn restartXray(ctx: ?*anyopaque) bool {
        const exec: *Exec = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, exec.cfg.xray_service, "xray")) return false;
        if (exec.cfg.process) |p| {
            if (p.restart) |f| return f(p.ctx, p.io, exec.cfg.xray_service);
            return process_util.restartXray(exec.alloc, p.io, exec.cfg.xray_service);
        }
        // A process-capable main must supply std.Io.  No silent success when it
        // is absent; this forces the caller wiring to be explicit.
        return false;
    }

    fn commitHook(ctx: ?*anyopaque) anyerror!void {
        const exec: *Exec = @ptrCast(@alignCast(ctx.?));
        const req = exec.request orelse return error.InvalidRequest;
        const rid = util.getStr(req, "recommendationId") orelse return error.InvalidRequest;
        const aoi = try root_txn.autoOutcomeIdFor(exec.alloc, req);
        try exec.root.auto.recordApply(rid, if (aoi) |id| &id else null);
    }

    fn rollbackHook(ctx: ?*anyopaque) anyerror!void {
        const exec: *Exec = @ptrCast(@alignCast(ctx.?));
        const req = exec.request orelse return;
        const aoi = try root_txn.autoOutcomeIdFor(exec.alloc, req);
        const before = util.getBool(exec.root.auto.state, "fuseOpen") orelse false;
        try exec.root.auto.recordRollback(if (aoi) |id| &id else null);
        const after = util.getBool(exec.root.auto.state, "fuseOpen") orelse false;
        if (!before and after) exec.bumpEpochForFuse();
    }

    fn runTransaction(self: *Exec, req: util.Value, live: util.Value) !util.Value {
        const operations = util.get(req, "operations") orelse return self.rejected(req, "apply request has no operations");
        const candidate_value = route_compiler.compile(self.alloc, live, operations) catch
            return self.rejected(req, "candidate compilation failed");
        const candidate = util.canonicalAlloc(self.alloc, candidate_value) catch
            return self.rejected(req, "candidate serialization failed");
        self.candidate_bytes = candidate;
        self.committed_sha = util.sha256Hex(candidate);
        const is_auto = util.eql(util.getStr(req, "applyType") orelse "", "auto");
        const callbacks = root_txn.Callbacks{
            .apply = applyManaged,
            .apply_ctx = self,
            .verify = verifyManaged,
            .verify_ctx = self,
            .restart = restartXray,
            .restart_ctx = self,
            .pre_verify = xrayTest,
            .pre_verify_ctx = self,
            .commit_hook = if (is_auto) commitHook else null,
            .commit_hook_ctx = self,
            .rollback_hook = if (is_auto) rollbackHook else null,
            .rollback_hook_ctx = self,
        };
        var outcome = self.txn.apply(req, self.cfg.managed_config_path, candidate, callbacks) catch |err| {
            // Keep the legacy public rejection reason for a candidate that
            // fails xray -test before any live mutation.
            if (err == error.PreVerifyFailed)
                return self.rejected(req, "candidate pre-validation failed");
            return self.rejected(req, @errorName(err));
        };
        defer outcome.deinit();
        self.root.writeProjection(self.cfg.root_policy_projection_path) catch {};
        const next = util.getInt(outcome.result, "nextConfigurationGeneration");
        const result_sha = util.getStr(outcome.result, "resultSha256");
        const receipt_sha = util.getStr(outcome.receipt, "resultSha256");
        return self.terminalResult(req, outcome.status, next, result_sha, receipt_sha);
    }

    // --------------------------------------------------------- claim flow

    fn recoverClaim(self: *Exec, claim: []const u8) !?util.Value {
        const recovered = self.txn.recoverAll() catch null;
        if (recovered) |names| {
            for (names) |name| self.alloc.free(name);
            self.alloc.free(names);
        }
        self.reconcileLedger();
        const req = self.readAndValidateRequest(claim) catch return null;
        const rid = util.getStr(req, "recommendationId") orelse return null;
        const w = self.txn.workDir(rid) catch return null;
        defer self.alloc.free(w);
        var parsed = self.txn.readValidBundle(w) catch return null;
        defer parsed.deinit();
        const bundle = parsed.value;
        const terminal = util.getStr(bundle, "terminalState") orelse return null;
        const status = if (util.eql(terminal, "committed")) "committed" else if (util.eql(terminal, "rollbackUnverified")) "rollbackUnverified" else "rolledBack";
        const result = util.get(bundle, "result") orelse return null;
        const receipt = util.get(bundle, "receipt") orelse return null;
        const next = util.getInt(result, "nextConfigurationGeneration");
        return try self.terminalResult(req, status, next, util.getStr(result, "resultSha256"), util.getStr(receipt, "resultSha256"));
    }

    fn runClaimed(self: *Exec, claim: []const u8) !util.Value {
        const req = try self.readAndValidateRequest(claim);
        var reasons = std.array_list.Managed([]const u8).init(self.alloc);
        defer reasons.deinit();
        try self.releaseBlocked(req, &reasons);
        if (!util.eql(util.getStr(req, "mode") orelse "", "normal")) try reasons.append("mode_not_normal");
        const apply_type = util.getStr(req, "applyType").?;
        const effective = util.getStr(req, "effectiveStage") orelse "";
        if (util.eql(apply_type, "auto")) {
            if (!util.eql(effective, "auto")) try reasons.append("effective_stage_not_auto");
        } else if (!util.eql(effective, "assist") and !util.eql(effective, "auto")) {
            try reasons.append("effective_stage_not_assist");
        }

        var live_parsed: ?util.Parsed = null;
        defer if (live_parsed) |*p| p.deinit();
        var live_sha: ?[64]u8 = null;
        if (reasons.items.len == 0) {
            if (self.readLiveConfig()) |live| {
                live_parsed = live.parsed;
                live_sha = live.sha;
                const routing = util.get(live_parsed.?.value, "routing") orelse .null;
                const rules = util.get(routing, "rules") orelse .null;
                self.rootBlocked(req, &reasons, live_parsed.?.value, rules) catch {
                    try reasons.append("root_policy_unavailable");
                };
            } else |_| try reasons.append("managed_config_missing");
        }
        if (live_sha) |sha| {
            const want = util.getStr(req, "sourceConfigSha256") orelse "";
            if (!std.mem.eql(u8, &sha, want)) try reasons.append("config_hash_mismatch");
        }
        const generation = self.txn.generation() catch {
            try reasons.append("generation_unavailable");
            return self.blocked(req, reasons.items);
        };
        if (generation != (util.getInt(req, "configurationGeneration") orelse -1))
            try reasons.append("generation_mismatch");
        if (reasons.items.len > 0) return self.blocked(req, reasons.items);
        if (try self.globalRecoveryBlocked()) return self.blocked(req, &.{"recovery_required"});
        if (try self.rootIntentBlocked(req, live_parsed.?.value, &live_sha.?)) |reason|
            return self.blocked(req, &.{reason});
        return self.runTransaction(req, live_parsed.?.value);
    }
};

const ErrorWithMessage = error{ContractMessage};
threadlocal var last_message: []const u8 = "apply request rejected";
fn errorWithMessage(message: []const u8) ErrorWithMessage {
    last_message = message;
    return error.ContractMessage;
}

fn put(alloc: Allocator, obj: *util.Value, key: []const u8, value: anytype) !void {
    const T = @TypeOf(value);
    if (T == util.Value) {
        try obj.object.put(alloc, key, value);
    } else if (@typeInfo(T) == .enum_literal) {
        const v: util.Value = value;
        try obj.object.put(alloc, key, v);
    } else if (T == []const u8 or T == *const [64]u8 or T == *[64]u8) {
        const copy = try alloc.dupe(u8, value);
        try obj.object.put(alloc, key, .{ .string = copy });
    } else if (T == ?[]const u8) {
        if (value) |s| {
            const copy = try alloc.dupe(u8, s);
            try obj.object.put(alloc, key, .{ .string = copy });
        } else try obj.object.put(alloc, key, .null);
    } else if (T == ?i64) {
        if (value) |i| try obj.object.put(alloc, key, .{ .integer = i }) else try obj.object.put(alloc, key, .null);
    } else if (T == i64) {
        try obj.object.put(alloc, key, .{ .integer = value });
    } else if (@typeInfo(T) == .int or @typeInfo(T) == .comptime_int) {
        try obj.object.put(alloc, key, .{ .integer = @intCast(value) });
    } else @compileError("unsupported apply result value");
}

/// Main entry point.  The caller owns `cfg` strings and `alloc` values for the
/// process lifetime; returned JSON uses `alloc`.
pub fn run(alloc: Allocator, cfg: Config) !util.Value {
    var exec = try Exec.init(alloc, cfg);
    defer exec.deinit();
    // Bind crash recovery to the real service restart only after `exec` has a
    // stable address: recovery rewrites the managed config from the backup and
    // must drive the same privileged restart/verify boundary as a live apply,
    // otherwise a crash mid-apply would leave the daemon running the new
    // configuration while the disk was rolled back.
    exec.txn.setRecoveryRestart(Exec.restartXray, &exec);
    if (exec.spoolOkay()) |message| return exec.rejected(null, message);

    const claim = try exec.pathInSpool("apply.claim");
    defer alloc.free(claim);
    if (fs.exists(claim)) {
        if (fs.isSymlink(claim)) {
            exec.quarantine(claim, "claim-symlink");
        } else if (try exec.recoverClaim(claim)) |result| {
            exec.settleClaim(claim);
            // Continue to drain a newly pending request, matching Python.
            const request_path = try exec.pathInSpool("apply.json");
            if (fs.exists(request_path)) {
                const claimed = try claimPending(&exec, request_path, claim);
                if (claimed) return processFreshClaim(&exec, claim);
            }
            return result;
        } else {
            exec.quarantine(claim, "claim-unrecoverable");
            return exec.progressResult(null);
        }
    }

    const request_path = try exec.pathInSpool("apply.json");
    defer alloc.free(request_path);
    if (!fs.exists(request_path)) return exec.noPending();
    if (fs.exists(claim)) return exec.progressResult(null);
    if (exec.checkSpoolFile(request_path)) |message| return exec.rejected(null, message);
    fs.rename(request_path, claim) catch return exec.rejected(null, "apply request already claimed");
    return processFreshClaim(&exec, claim);
}

fn claimPending(exec: *Exec, request_path: []const u8, claim: []const u8) !bool {
    if (exec.checkSpoolFile(request_path)) |message| {
        _ = message;
        return false;
    }
    fs.rename(request_path, claim) catch return false;
    return true;
}

fn processFreshClaim(exec: *Exec, claim: []const u8) !util.Value {
    return processFreshClaimImpl(exec, claim) catch |err| {
        const message = if (err == error.ContractMessage) last_message else @errorName(err);
        exec.quarantine(claim, "rejected");
        return exec.rejected(exec.request, message);
    };
}

fn processFreshClaimImpl(exec: *Exec, claim: []const u8) !util.Value {
    // Do NOT defer settle here: on error a deferred rename would consume the
    // claim before processFreshClaim can quarantine the preserved evidence.
    const result = try exec.runClaimed(claim);
    // Gate-blocked valid claims are consumed to apply.done exactly like the
    // Python executor; errors propagate to processFreshClaim and quarantine.
    exec.settleClaim(claim);
    return result;
}

test "apply request duplicate scanner rejects nested duplicate keys" {
    const a = std.testing.allocator;
    try std.testing.expect(try route_compiler.hasDuplicateKeys(a, "{\"a\":1,\"a\":2}"));
    try std.testing.expect(try route_compiler.hasDuplicateKeys(a, "{\"a\":{\"b\":1,\"b\":2}}"));
    try std.testing.expect(!(try route_compiler.hasDuplicateKeys(a, "{\"a\":[{\"b\":1},{\"b\":2}]}")));
}
