//! Root host transaction engine for managed-config mutation.
//!
//! Byte/semantics-compatible port of `python/rill_xray_agent/root_txn.py`:
//! durable state machine (prepared -> applying -> applied -> verified ->
//! commit-intent -> committed | rollback-intent -> rolledBack |
//! rollbackUnverified), managed-file backup, root-owned generation authority,
//! crash recovery from a durable commit bundle, and the read-only recovery scan
//! the unprivileged Runtime uses through `health`.
//!
//! This is a DIFFERENT security domain from the Runtime OperationLog/WAL: the
//! work dirs, generation file and delivery channel are root-owned host state.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;

pub const TERMINAL_STATES = [_][]const u8{ "committed", "rolledBack", "rollbackUnverified" };
pub const RECOVERABLE_STATES = [_][]const u8{ "prepared", "applying", "applied", "verified", "commit-intent", "rollback-intent" };
pub const UNVERIFIED_STATE = "rollbackUnverified";

pub const WORKDIR_MODE: u32 = 0o750;
pub const ARTIFACT_MODE: u32 = 0o640;
pub const RILL_GROUP = "rill-xray-agent";

pub const TxError = error{
    InvalidRecommendationId,
    GenerationMismatch,
    CandidatePreValidation,
    LiveRestartFailed,
    VerifyFailed,
    RestoreVerification,
    RestoreRestartFailed,
    RollbackUnverified,
    CommitDigest,
    FaultInjected,
    Io,
    OutOfMemory,
};

fn in(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (util.eql(x, v)) return true;
    return false;
}

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    apply_fn: ?*const fn (ctx: ?*anyopaque) anyerror!void = null,
    verify_fn: ?*const fn (ctx: ?*anyopaque) bool = null,
    pre_verify_fn: ?*const fn (ctx: ?*anyopaque, candidate_path: []const u8) bool = null,
    restart_fn: ?*const fn (ctx: ?*anyopaque) bool = null,
    commit_hook: ?*const fn (ctx: ?*anyopaque) anyerror!void = null,
    rollback_hook: ?*const fn (ctx: ?*anyopaque) anyerror!void = null,
};

pub const Outcome = struct {
    terminal: []const u8,
    result: util.Value,
    receipt: util.Value,
};

pub const Report = struct {
    work_dir: []const u8,
    state: ?[]const u8,
    commit_bundle: bool,
    result: bool,
    receipt: bool,
    safe: bool,
    unsafe: bool,
    recovery_required: bool,
};

/// Test-only crash injection at the real durable boundaries (same env contract
/// as the reference implementation). Never a way to bypass a check: it only
/// aborts the transaction at a persistence point.
fn fault(comptime point: []const u8) TxError!void {
    const name = "RILL_FAULT_" ++ point;
    if (util.getenv(name)) |v| {
        if (util.eql(v, "1")) return TxError.FaultInjected;
    }
}

fn groupId(alloc: Allocator, name: []const u8) ?u32 {
    const data = fs.readFileAlloc(alloc, "/etc/group", 1024 * 1024) catch return null;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const gname = fields.next() orelse continue;
        if (!util.eql(gname, name)) continue;
        _ = fields.next() orelse continue;
        const gid = fields.next() orelse continue;
        return std.fmt.parseInt(u32, gid, 10) catch null;
    }
    return null;
}

fn chownGroup(path: []const u8, gid: ?u32) void {
    const g = gid orelse return;
    if (std.os.linux.geteuid() != 0) return;
    const z = std.heap.page_allocator.allocSentinel(u8, path.len, 0) catch return;
    defer std.heap.page_allocator.free(z);
    @memcpy(z[0..path.len], path);
    _ = std.os.linux.fchownat(std.os.linux.AT.FDCWD, z, 0, g, std.os.linux.AT.SYMLINK_NOFOLLOW);
}

pub fn autoOutcomeId(alloc: Allocator, request: util.Value) !?[]const u8 {
    if (!util.isObj(request)) return null;
    const apply_type = util.getStr(request, "applyType") orelse return null;
    if (!util.eql(apply_type, "auto")) return null;
    var o = util.objAlloc(alloc);
    try util.put(&o, "recommendationId", util.get(request, "recommendationId") orelse util.nul());
    try util.put(&o, "configurationGeneration", util.get(request, "configurationGeneration") orelse util.nul());
    try util.put(&o, "requestSha256", util.get(request, "requestSha256") orelse util.nul());
    const hex = try util.digestHex(alloc, o);
    return try alloc.dupe(u8, &hex);
}

pub const RootTransaction = struct {
    alloc: Allocator,
    root: []const u8,
    delivery: []const u8,
    generation_file: []const u8,
    gid: ?u32,
    restart_fn: ?*const fn (ctx: ?*anyopaque) bool = null,
    restart_ctx: ?*anyopaque = null,

    pub fn init(alloc: Allocator, root: []const u8, delivery: []const u8, generation_file: []const u8) RootTransaction {
        return .{
            .alloc = alloc,
            .root = alloc.dupe(u8, root) catch root,
            .delivery = alloc.dupe(u8, delivery) catch delivery,
            .generation_file = alloc.dupe(u8, generation_file) catch generation_file,
            .gid = groupId(alloc, RILL_GROUP),
        };
    }

    fn ensureRuntimeReadable(self: *RootTransaction, path: []const u8, mode: u32) void {
        _ = self;
        fs.chmod(path, mode);
        chownGroup(path, groupId(std.heap.page_allocator, RILL_GROUP));
    }

    pub fn generation(self: *RootTransaction) i64 {
        const data = fs.readFileAlloc(self.alloc, self.generation_file, 4096) catch return 0;
        return std.fmt.parseInt(i64, std.mem.trim(u8, data, " \t\r\n"), 10) catch 0;
    }

    fn writeGeneration(self: *RootTransaction, value: i64) !void {
        const text = try std.fmt.allocPrint(self.alloc, "{d}\n", .{value});
        try fs.writeAtomic(self.generation_file, text, ARTIFACT_MODE);
        self.ensureRuntimeReadable(self.generation_file, ARTIFACT_MODE);
    }

    fn workDirName(self: *RootTransaction, did: []const u8) ![]const u8 {
        const hex = try util.digestHex(self.alloc, .{ .string = did });
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, hex });
    }

    fn statePath(self: *RootTransaction, w: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/state.json", .{w});
    }

    fn writeState(self: *RootTransaction, w: []const u8, state: []const u8, extra: ?struct { commit_sha: []const u8 }) !void {
        var o = util.objAlloc(self.alloc);
        try util.putInt(&o, "schemaVersion", 1);
        try util.putStr(&o, "state", state);
        if (extra) |e| try util.putStr(&o, "commitSha256", e.commit_sha);
        const path = try self.statePath(w);
        try fs.writeJson(self.alloc, path, o, ARTIFACT_MODE);
        self.ensureRuntimeReadable(path, ARTIFACT_MODE);
    }

    fn buildBundle(self: *RootTransaction, did: []const u8, request: util.Value, old: i64, terminal: []const u8, outcome: []const u8, now: i64) !util.Value {
        const aoi = try autoOutcomeId(self.alloc, request);
        const apply_type = util.getStr(request, "applyType") orelse "";
        var body = util.objAlloc(self.alloc);
        try util.putInt(&body, "schemaVersion", 2);
        try util.putStr(&body, "decisionId", did);
        try util.putStr(&body, "outcome", outcome);
        try util.putInt(&body, "observedAtEpochSeconds", now);
        try util.putInt(&body, "configurationGeneration", old);
        try util.putInt(&body, "nextConfigurationGeneration", if (util.eql(terminal, "committed")) old + 1 else old);
        if (aoi) |id| try util.putStr(&body, "autoOutcomeId", id) else try util.put(&body, "autoOutcomeId", .null);
        try util.putStr(&body, "applyType", apply_type);
        const result_sha_raw = try util.digestHex(self.alloc, body);
        const result_sha = try self.alloc.dupe(u8, &result_sha_raw);

        var result = util.objAlloc(self.alloc);
        var rit = body.object.iterator();
        while (rit.next()) |e| try result.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
        try util.putStr(&result, "resultSha256", result_sha);

        var receipt = util.objAlloc(self.alloc);
        try util.putInt(&receipt, "schemaVersion", 1);
        try util.putStr(&receipt, "decisionId", did);
        try util.putStr(&receipt, "resultSha256", result_sha);
        var tx_material = util.objAlloc(self.alloc);
        try util.put(&tx_material, "request", request);
        try util.put(&tx_material, "result", result);
        const tx_sha_raw = try util.digestHex(self.alloc, tx_material);
        const tx_sha = try self.alloc.dupe(u8, &tx_sha_raw);
        try util.putStr(&receipt, "transactionSha256", tx_sha);
        try util.putInt(&receipt, "createdAtEpochSeconds", now);
        if (aoi) |id| try util.putStr(&receipt, "autoOutcomeId", id) else try util.put(&receipt, "autoOutcomeId", .null);
        try util.putStr(&receipt, "applyType", apply_type);

        var base = util.objAlloc(self.alloc);
        try util.putInt(&base, "schemaVersion", 1);
        try util.putStr(&base, "terminalState", terminal);
        try util.putInt(&base, "nextConfigurationGeneration", if (util.eql(terminal, "committed")) old + 1 else old);
        try util.put(&base, "result", result);
        try util.put(&base, "receipt", receipt);
        var delivery = util.objAlloc(self.alloc);
        try util.putInt(&delivery, "schemaVersion", 1);
        try util.put(&delivery, "request", request);
        try util.put(&delivery, "result", result);
        try util.put(&delivery, "receipt", receipt);
        try util.put(&base, "delivery", delivery);
        const commit_sha_raw = try util.digestHex(self.alloc, base);
        const commit_sha = try self.alloc.dupe(u8, &commit_sha_raw);
        var bundle = util.objAlloc(self.alloc);
        var bit = base.object.iterator();
        while (bit.next()) |e| try bundle.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
        try util.putStr(&bundle, "commitSha256", commit_sha);
        return bundle;
    }

    fn materializeArtifacts(self: *RootTransaction, w: []const u8, b: util.Value, now: i64) !void {
        _ = now;
        const terminal = util.getStr(b, "terminalState") orelse return TxError.CommitDigest;
        if (!in(&TERMINAL_STATES, terminal)) return TxError.CommitDigest;
        const next_gen = util.getInt(b, "nextConfigurationGeneration") orelse return TxError.CommitDigest;
        try self.writeGeneration(next_gen);
        const result = util.get(b, "result") orelse return TxError.CommitDigest;
        const receipt = util.get(b, "receipt") orelse return TxError.CommitDigest;
        const result_path = try std.fmt.allocPrint(self.alloc, "{s}/result.json", .{w});
        try fs.writeJson(self.alloc, result_path, result, ARTIFACT_MODE);
        self.ensureRuntimeReadable(result_path, ARTIFACT_MODE);
        try fault("RESULT");
        const receipt_path = try std.fmt.allocPrint(self.alloc, "{s}/receipt.json", .{w});
        try fs.writeJson(self.alloc, receipt_path, receipt, ARTIFACT_MODE);
        self.ensureRuntimeReadable(receipt_path, ARTIFACT_MODE);
        try fault("RECEIPT");
        fs.mkdirp(self.delivery) catch return TxError.Io;
        const delivery_path = try std.fmt.allocPrint(self.alloc, "{s}/route-delivery.json", .{self.delivery});
        const delivery = util.get(b, "delivery") orelse return TxError.CommitDigest;
        try fs.writeJson(self.alloc, delivery_path, delivery, ARTIFACT_MODE);
        self.ensureRuntimeReadable(delivery_path, ARTIFACT_MODE);
        try fault("DELIVERY");
    }

    fn buildAndWriteBundle(self: *RootTransaction, w: []const u8, did: []const u8, request: util.Value, old: i64, terminal: []const u8, outcome: []const u8, now: i64) !util.Value {
        const bundle = try self.buildBundle(did, request, old, terminal, outcome, now);
        const path = try std.fmt.allocPrint(self.alloc, "{s}/commit-bundle.json", .{w});
        try fs.writeJson(self.alloc, path, bundle, ARTIFACT_MODE);
        self.ensureRuntimeReadable(path, ARTIFACT_MODE);
        return bundle;
    }

    pub fn apply(self: *RootTransaction, request: util.Value, managed_path: []const u8, hooks: Hooks, candidate_bytes: ?[]const u8, now: i64) !Outcome {
        const did = util.getStr(request, "recommendationId") orelse return TxError.InvalidRecommendationId;
        if (!validId(did)) return TxError.InvalidRecommendationId;
        const w = try self.workDirName(did);
        const restart = hooks.restart_fn orelse self.restart_fn;
        const lock_path = try std.fmt.allocPrint(self.alloc, "{s}/.single-flight.lock", .{self.root});
        var lock = try fs.FileLock.acquire(lock_path);
        defer lock.release();

        const bundle_path = try std.fmt.allocPrint(self.alloc, "{s}/commit-bundle.json", .{w});
        if (fs.exists(bundle_path)) return self.materialize(w, now);

        fs.mkdirp(w) catch return TxError.Io;
        self.ensureRuntimeReadable(w, WORKDIR_MODE);
        const old = self.generation();
        const requested_gen = util.getInt(request, "configurationGeneration") orelse return TxError.GenerationMismatch;
        if (old != requested_gen) return TxError.GenerationMismatch;

        const existed = fs.exists(managed_path) and !fs.isSymlink(managed_path);
        const backup = try std.fmt.allocPrint(self.alloc, "{s}/managed.backup", .{w});
        if (existed and !fs.exists(backup)) {
            const mode = if (fs.statNoFollow(managed_path)) |st| (st.mode & 0o777) else |_| 0o640;
            fs.copyFile(managed_path, backup, mode) catch return TxError.Io;
        }
        var meta = util.objAlloc(self.alloc);
        try util.putInt(&meta, "schemaVersion", 1);
        try util.putBool(&meta, "managedExisted", existed);
        try util.putStr(&meta, "managedPath", managed_path);
        if (existed) {
            const backup_sha = fs.fileSha256NoFollow(backup) catch return TxError.Io;
            try util.putStr(&meta, "backupSha256", &backup_sha);
        } else try util.put(&meta, "backupSha256", .null);
        try util.putInt(&meta, "oldGeneration", old);
        try util.putInt(&meta, "newGeneration", old + 1);
        const meta_path = try std.fmt.allocPrint(self.alloc, "{s}/backup-metadata.json", .{w});
        try fs.writeJson(self.alloc, meta_path, meta, ARTIFACT_MODE);
        const request_path = try std.fmt.allocPrint(self.alloc, "{s}/request.json", .{w});
        try fs.writeJson(self.alloc, request_path, request, ARTIFACT_MODE);
        try self.writeState(w, "prepared", null);
        try fault("PREPARED");

        // P0-6: candidate pre-validation BEFORE any live mutation. A failed
        // pre-test aborts with zero host mutation and removes the work dir.
        const candidate_path = try std.fmt.allocPrint(self.alloc, "{s}/candidate.json", .{w});
        if (candidate_bytes) |bytes| {
            fs.writeAtomic(candidate_path, bytes, 0o600) catch return TxError.Io;
        }
        if (hooks.pre_verify_fn) |verify_candidate| {
            if (!verify_candidate(hooks.ctx, candidate_path)) {
                fs.removeTree(w) catch {};
                return TxError.CandidatePreValidation;
            }
        }
        try fault("PRE_VERIFY");

        const outcome = self.applyLive(w, managed_path, backup, existed, old, hooks, restart, now) catch {
            return self.rollback(w, managed_path, backup, existed, old, hooks, restart, now);
        };
        return outcome;
    }

    fn applyLive(self: *RootTransaction, w: []const u8, managed_path: []const u8, backup: []const u8, existed: bool, old: i64, hooks: Hooks, restart: ?*const fn (ctx: ?*anyopaque) bool, now: i64) !Outcome {
        _ = backup;
        _ = existed;
        try self.writeState(w, "applying", null);
        try fault("APPLYING");
        if (hooks.apply_fn) |apply_fn| try apply_fn(hooks.ctx) else return TxError.Io;
        try fault("MANAGED_MUTATION");
        if (restart) |restart_fn| {
            if (!restart_fn(hooks.ctx)) return TxError.LiveRestartFailed;
        }
        try self.writeState(w, "applied", null);
        try fault("APPLIED");
        if (hooks.verify_fn) |verify_fn| {
            if (!verify_fn(hooks.ctx)) return TxError.VerifyFailed;
        }
        try self.writeState(w, "verified", null);
        try fault("VERIFIED");
        try self.writeState(w, "commit-intent", null);
        try fault("COMMIT_INTENT");
        if (hooks.commit_hook) |commit_hook| try commit_hook(hooks.ctx);

        const request = blk: {
            const parsed = fs.readJson(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/request.json", .{w})) catch return TxError.Io;
            break :blk parsed.value;
        };
        const did = util.getStr(request, "recommendationId") orelse return TxError.InvalidRecommendationId;
        const bundle = try self.buildAndWriteBundle(w, did, request, old, "committed", "success", now);
        if (util.getenv("RILL_FAIL_AFTER_COMMIT_BUNDLE")) |v| {
            if (util.eql(v, "1")) return TxError.FaultInjected;
        }
        _ = bundle;
        _ = managed_path;
        return self.materialize(w, now);
    }

    fn rollback(self: *RootTransaction, w: []const u8, managed_path: []const u8, backup: []const u8, existed: bool, old: i64, hooks: Hooks, restart: ?*const fn (ctx: ?*anyopaque) bool, now: i64) anyerror!Outcome {
        try self.writeState(w, "rollback-intent", null);
        try fault("ROLLBACK_INTENT");
        self.rollbackSteps(w, managed_path, backup, existed, old, hooks, restart, now) catch {
            self.writeState(w, UNVERIFIED_STATE, null) catch {};
            return TxError.RollbackUnverified;
        };
        const bundle = blk: {
            const path = try std.fmt.allocPrint(self.alloc, "{s}/commit-bundle.json", .{w});
            const parsed = fs.readJson(self.alloc, path) catch return TxError.Io;
            break :blk parsed.value;
        };
        const result = util.get(bundle, "result") orelse return TxError.CommitDigest;
        const receipt = util.get(bundle, "receipt") orelse return TxError.CommitDigest;
        return .{ .terminal = "rolledBack", .result = result, .receipt = receipt };
    }

    fn rollbackSteps(self: *RootTransaction, w: []const u8, managed_path: []const u8, backup: []const u8, existed: bool, old: i64, hooks: Hooks, restart: ?*const fn (ctx: ?*anyopaque) bool, now: i64) !void {
        // 1. restore the managed file from the backup
        if (existed) {
            const bytes = fs.readFileAlloc(self.alloc, backup, 256 * 1024 * 1024) catch return TxError.Io;
            try fs.writeAtomic(managed_path, bytes, ARTIFACT_MODE);
        } else if (fs.exists(managed_path)) {
            fs.unlinkStrict(managed_path) catch {};
        }
        try fault("MANAGED_RESTORE");
        // 1b. live convergence back to the restored config
        if (restart) |restart_fn| {
            if (!restart_fn(hooks.ctx)) return TxError.RestoreRestartFailed;
        }
        // 2. restore the root-owned generation
        try self.writeGeneration(old);
        try fault("GENERATION_RESTORE");
        // 3. prove the restore converged
        if (existed) {
            if (!fs.isRegularNoFollow(backup)) return TxError.RestoreVerification;
            const a = fs.fileSha256NoFollow(managed_path) catch return TxError.RestoreVerification;
            const b = fs.fileSha256NoFollow(backup) catch return TxError.RestoreVerification;
            if (!std.mem.eql(u8, &a, &b)) return TxError.RestoreVerification;
        }
        if (hooks.rollback_hook) |rollback_hook| try rollback_hook(hooks.ctx);
        // 4. durable rollback bundle, artifacts, terminal state last
        const request = blk: {
            const path = try std.fmt.allocPrint(self.alloc, "{s}/request.json", .{w});
            const parsed = fs.readJson(self.alloc, path) catch return TxError.Io;
            break :blk parsed.value;
        };
        const did = util.getStr(request, "recommendationId") orelse return TxError.InvalidRecommendationId;
        const bundle = try self.buildAndWriteBundle(w, did, request, old, "rolledBack", "rolledBack", now);
        try fault("ROLLBACK_BUNDLE");
        try self.materializeArtifacts(w, bundle, now);
        try self.writeState(w, "rolledBack", .{ .commit_sha = util.getStr(bundle, "commitSha256") orelse "" });
        try fault("TERMINAL");
    }

    pub fn materialize(self: *RootTransaction, w: []const u8, now: i64) !Outcome {
        const path = try std.fmt.allocPrint(self.alloc, "{s}/commit-bundle.json", .{w});
        const parsed = fs.readJson(self.alloc, path) catch return TxError.Io;
        const bundle = parsed.value;
        const commit_sha = util.getStr(bundle, "commitSha256") orelse return TxError.CommitDigest;
        var base = util.objAlloc(self.alloc);
        var it = bundle.object.iterator();
        while (it.next()) |e| {
            if (util.eql(e.key_ptr.*, "commitSha256")) continue;
            try base.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
        }
        const recomputed = try util.digestHex(self.alloc, base);
        if (!util.eql(&recomputed, commit_sha)) return TxError.CommitDigest;
        try self.materializeArtifacts(w, bundle, now);
        const terminal = util.getStr(bundle, "terminalState") orelse return TxError.CommitDigest;
        try self.writeState(w, terminal, .{ .commit_sha = commit_sha });
        try fault("TERMINAL");
        return .{
            .terminal = terminal,
            .result = util.get(bundle, "result") orelse util.nul(),
            .receipt = util.get(bundle, "receipt") orelse util.nul(),
        };
    }

    pub fn recoverAll(self: *RootTransaction, now: i64) ![][]const u8 {
        var out = std.array_list.Managed([]const u8).init(self.alloc);
        if (!fs.isDirNoFollow(self.root)) return out.toOwnedSlice();
        const names = fs.listNames(self.alloc, self.root) catch return out.toOwnedSlice();
        for (names) |name| {
            const w = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, name });
            if (fs.isSymlink(w) or !fs.isDirNoFollow(w)) continue;
            if (try self.recoverOne(w, now)) |recovered| try out.append(recovered);
        }
        return out.toOwnedSlice();
    }

    fn recoverOne(self: *RootTransaction, w: []const u8, now: i64) !?[]const u8 {
        const bundle_path = try std.fmt.allocPrint(self.alloc, "{s}/commit-bundle.json", .{w});
        if (fs.exists(bundle_path)) {
            _ = self.materialize(w, now) catch {
                self.writeState(w, UNVERIFIED_STATE, null) catch {};
                return try basename(self.alloc, w);
            };
            return try basename(self.alloc, w);
        }
        const state_path = try self.statePath(w);
        if (!fs.isRegularNoFollow(state_path)) return null;
        const parsed = fs.readJson(self.alloc, state_path) catch return null;
        const state = util.getStr(parsed.value, "state") orelse return null;
        if (in(&RECOVERABLE_STATES, state) or in(&TERMINAL_STATES, state)) {
            self.rollbackRecover(w, now) catch {
                self.writeState(w, UNVERIFIED_STATE, null) catch {};
                return try basename(self.alloc, w);
            };
            return try basename(self.alloc, w);
        }
        return null;
    }

    fn rollbackRecover(self: *RootTransaction, w: []const u8, now: i64) !void {
        const meta_path = try std.fmt.allocPrint(self.alloc, "{s}/backup-metadata.json", .{w});
        const meta = try fs.readJson(self.alloc, meta_path);
        const existed = util.getBool(meta.value, "managedExisted") orelse false;
        const managed_path = util.getStr(meta.value, "managedPath") orelse return TxError.RestoreVerification;
        const old = util.getInt(meta.value, "oldGeneration") orelse return TxError.RestoreVerification;
        const backup = try std.fmt.allocPrint(self.alloc, "{s}/managed.backup", .{w});
        if (existed and fs.isRegularNoFollow(backup)) {
            const bytes = fs.readFileAlloc(self.alloc, backup, 256 * 1024 * 1024) catch return TxError.Io;
            try fs.writeAtomic(managed_path, bytes, ARTIFACT_MODE);
        } else if (!existed and fs.exists(managed_path)) {
            fs.unlinkStrict(managed_path) catch {};
        }
        if (self.restart_fn) |restart_fn| {
            if (!restart_fn(self.restart_ctx)) return TxError.RestoreRestartFailed;
        }
        try self.writeGeneration(old);
        if (existed) {
            if (!fs.isRegularNoFollow(backup)) return TxError.RestoreVerification;
            const a = fs.fileSha256NoFollow(managed_path) catch return TxError.RestoreVerification;
            const b = fs.fileSha256NoFollow(backup) catch return TxError.RestoreVerification;
            if (!std.mem.eql(u8, &a, &b)) return TxError.RestoreVerification;
        }
        const request_path = try std.fmt.allocPrint(self.alloc, "{s}/request.json", .{w});
        const parsed = try fs.readJson(self.alloc, request_path);
        const request = parsed.value;
        const did = util.getStr(request, "recommendationId") orelse return TxError.InvalidRecommendationId;
        const bundle = try self.buildAndWriteBundle(w, did, request, old, "rolledBack", "rolledBack", now);
        try self.materializeArtifacts(w, bundle, now);
        try self.writeState(w, "rolledBack", .{ .commit_sha = util.getStr(bundle, "commitSha256") orelse "" });
    }

    /// READ-ONLY scan (never mutates) used by the global recovery gate and the
    /// unprivileged Runtime health path. Installer journals (`.upgrade-*`) are
    /// skipped: they are not RootTransaction work dirs.
    pub fn scanRecoveryState(self: *RootTransaction) ![]Report {
        var out = std.array_list.Managed(Report).init(self.alloc);
        if (!fs.isDirNoFollow(self.root)) return out.toOwnedSlice();
        const names = fs.listNames(self.alloc, self.root) catch return out.toOwnedSlice();
        for (names) |name| {
            if (util.startsWith(name, ".upgrade-")) continue;
            const w = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, name });
            if (fs.isSymlink(w) or !fs.isDirNoFollow(w)) continue;
            var state: ?[]const u8 = null;
            const sp = std.fmt.allocPrint(self.alloc, "{s}/state.json", .{w}) catch continue;
            if (fs.readJson(self.alloc, sp)) |parsed| {
                state = util.getStr(parsed.value, "state");
            } else |_| {}
            const bundle_ok = fs.isRegularNoFollow(std.fmt.allocPrint(self.alloc, "{s}/commit-bundle.json", .{w}) catch continue);
            const result_ok = fs.isRegularNoFollow(std.fmt.allocPrint(self.alloc, "{s}/result.json", .{w}) catch continue);
            const receipt_ok = fs.isRegularNoFollow(std.fmt.allocPrint(self.alloc, "{s}/receipt.json", .{w}) catch continue);
            var safe = false;
            var unsafe = false;
            if (state) |s| {
                if (util.eql(s, UNVERIFIED_STATE)) {
                    unsafe = true;
                } else if (in(&TERMINAL_STATES, s) and bundle_ok and result_ok and receipt_ok) {
                    safe = true;
                }
            } else unsafe = true;
            try out.append(.{
                .work_dir = name,
                .state = state,
                .commit_bundle = bundle_ok,
                .result = result_ok,
                .receipt = receipt_ok,
                .safe = safe,
                .unsafe = unsafe,
                .recovery_required = !safe,
            });
        }
        return out.toOwnedSlice();
    }
};

pub fn validId(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

fn basename(alloc: Allocator, path: []const u8) ![]const u8 {
    return alloc.dupe(u8, if (util.eql(fs.dirname(path), path)) path else std.fs.path.basename(path));
}
