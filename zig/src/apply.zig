//! Root apply executor: spool claim/validation, release + root gates.
//! Mutation is intentionally NOT performed by the native port yet: after every
//! gate passes the request is quarantined with `native_executor_unavailable`,
//! so the Zig port can never half-apply. Production ships with both route
//! features released=false, where the release gate always precedes this point.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const policy = @import("policy.zig");
const payload = @import("payload.zig");
const route = @import("route.zig");
const health = @import("health.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_REQUEST_BYTES: u64 = 256 * 1024;

pub const Config = struct {
    state_root: []const u8,
    txn_root: []const u8,
    spool_dir: []const u8,
    managed_config_path: []const u8,
    release_capabilities_path: ?[]const u8,
    root_dir: []const u8,
    root_policy_projection_path: []const u8,
    generation_path: []const u8,
    xray_bin: []const u8,
    allowed_producer_uids: []const u32,
    euid: u32,
};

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
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putStr(&o, "status", "blocked");
    var arr = util.arrAlloc(alloc);
    try util.append(&arr, .{ .string = "no_pending_request" });
    try util.put(&o, "blockedBy", arr);
    try util.putInt(&o, "committedAtEpochSeconds", now);
    return o;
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

fn quarantine(alloc: Allocator, cfg: Config, claim: []const u8, reason: []const u8, now: i64) void {
    const qdir = std.fmt.allocPrint(alloc, "{s}/quarantine", .{cfg.spool_dir}) catch return;
    fs.mkdirp(qdir) catch return;
    const dest = std.fmt.allocPrint(alloc, "{s}/apply.claim-{s}-{d}", .{ qdir, reason, now }) catch return;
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
    if (!route.in(&route.RECOMMENDATION_TYPES, rtype)) return "invalid recommendationType";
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
    if (!policy.inList(&route_stage_values, stage)) return "invalid effectiveStage";
    const snapshot = util.get(req, "releaseSnapshot") orelse return "invalid releaseSnapshot";
    if (!util.isObj(snapshot)) return "invalid releaseSnapshot";
    for ([_][]const u8{ "routeAssist", "boundedAuto" }) |feature| {
        const entry = util.get(snapshot, feature) orelse return "invalid releaseSnapshot";
        if (!util.isObj(entry) or !util.isBool(util.get(entry, "supported") orelse .null) or !util.isBool(util.get(entry, "released") orelse .null))
            return "invalid releaseSnapshot";
    }
    const ops = util.get(req, "operations") orelse return "apply request has no operations";
    if (!util.isArr(ops) or ops.array.items.len == 0) return "apply request has no operations";
    for (ops.array.items) |op| {
        if (!util.isObj(op)) return "operation must be an object";
        const name = util.getStr(op, "op") orelse return "unsupported operation";
        if (!route.in(&route.ALLOWED_OPS, name)) return "unsupported operation";
        if ((util.getBool(op, "managedScope") orelse false) != true) return "operation must be managedScope";
        if (!util.isObj(util.get(op, "params") orelse .null)) return "operation params must be an object";
    }
    const digest = payload.requestDigest(alloc, req) catch return "apply request digest mismatch";
    const want = util.getStr(req, "requestSha256") orelse return "apply request digest mismatch";
    if (!util.eql(digest, want)) return "apply request digest mismatch";
    return null;
}

const route_stage_values = [_][]const u8{ "observe", "assist", "auto", "disabled" };

pub fn run(alloc: Allocator, cfg: Config) !util.Value {
    const now = util.nowSeconds();
    if (spoolCheck(alloc, cfg)) |msg| return rejected(alloc, null, msg, now);
    const request_path = try std.fmt.allocPrint(alloc, "{s}/apply.json", .{cfg.spool_dir});
    const claim_path = try std.fmt.allocPrint(alloc, "{s}/apply.claim", .{cfg.spool_dir});
    if (fs.exists(claim_path)) {
        if (fs.isSymlink(claim_path)) return rejected(alloc, null, "apply claim is a symlink", now);
        quarantine(alloc, cfg, claim_path, "claim-unrecoverable", now);
        return blocked(alloc, null, &[_][]const u8{"apply_in_progress"}, now);
    }
    if (!fs.exists(request_path)) return noPending(alloc, now);
    if (!fs.isRegularNoFollow(request_path) or fs.isSymlink(request_path)) {
        return rejected(alloc, null, "apply request is not a regular file", now);
    }
    if (checkSpoolFile(request_path, cfg.allowed_producer_uids, cfg.euid)) |msg| {
        return rejected(alloc, null, msg, now);
    }
    fs.rename(request_path, claim_path) catch return rejected(alloc, null, "apply request already claimed", now);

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

    // Release gate (hard feature manifest).
    const release = try policy.ReleaseCapabilities.load(alloc, cfg.release_capabilities_path);
    var reasons = std.array_list.Managed([]const u8).init(alloc);
    const apply_type = util.getStr(req.?, "applyType").?;
    if (util.eql(apply_type, "manual")) {
        if (!release.isSupported("routeAssist")) try reasons.append("feature_not_supported") else if (!release.isReleased("routeAssist")) try reasons.append("feature_not_released");
    } else {
        inline for (.{ "routeAssist", "boundedAuto" }) |feature| {
            if (!release.isSupported(feature)) try reasons.append("feature_not_supported") else if (!release.isReleased(feature)) try reasons.append("feature_not_released");
        }
    }
    if (reasons.items.len > 0) {
        markDone(alloc, cfg, claim_path);
        return blocked(alloc, req, reasons.items, now);
    }

    // Root-authoritative gate.
    var root = policy.RootExecutionPolicy.load(alloc, cfg.root_dir, null, .{}) catch {
        return blocked(alloc, req, &[_][]const u8{"root_policy_unavailable"}, now);
    };
    if (!root.integrity()) {
        return blocked(alloc, req, &[_][]const u8{"root_policy_corrupt"}, now);
    }
    if (!util.eql(root.mode(), "normal")) try reasons.append("root_mode_not_normal");
    const req_epoch = util.getInt(req.?, "executionEpoch") orelse 0;
    if (req_epoch != root.epoch()) try reasons.append("execution_epoch_mismatch");
    if (util.eql(apply_type, "manual")) {
        if (!util.eql(root.routeStage(), "assist") and !util.eql(root.routeStage(), "auto")) try reasons.append("route_stage_not_assist");
    } else if (!util.eql(root.routeStage(), "auto")) {
        try reasons.append("route_stage_not_auto");
    }
    if (reasons.items.len > 0) {
        markDone(alloc, cfg, claim_path);
        return blocked(alloc, req, reasons.items, now);
    }
    // Generation binding (root-owned file).
    const gen_data = fs.readFileAlloc(alloc, cfg.generation_path, 4096) catch {
        markDone(alloc, cfg, claim_path);
        return blocked(alloc, req, &[_][]const u8{"generation_unavailable"}, now);
    };
    const gen_file = std.fmt.parseInt(i64, std.mem.trim(u8, gen_data, " \t\r\n"), 10) catch {
        markDone(alloc, cfg, claim_path);
        return blocked(alloc, req, &[_][]const u8{"generation_unavailable"}, now);
    };
    if (gen_file != (util.getInt(req.?, "configurationGeneration") orelse 0)) {
        markDone(alloc, cfg, claim_path);
        return blocked(alloc, req, &[_][]const u8{"generation_mismatch"}, now);
    }
    // Global recovery gate.
    const tx = try health.scanTransactions(alloc, cfg.txn_root, null);
    if ((util.getInt(tx, "incomplete") orelse 0) != 0 or (util.getInt(tx, "unsafe") orelse 0) != 0) {
        markDone(alloc, cfg, claim_path);
        return blocked(alloc, req, &[_][]const u8{"recovery_required"}, now);
    }
    // Every authorization gate passed. The native port has no RootTransaction
    // mutation engine yet; fail closed without touching the host.
    markDone(alloc, cfg, claim_path);
    return blocked(alloc, req, &[_][]const u8{"native_executor_unavailable"}, now);
}

fn markDone(alloc: Allocator, cfg: Config, claim: []const u8) void {
    const done = std.fmt.allocPrint(alloc, "{s}/apply.done", .{cfg.spool_dir}) catch return;
    fs.rename(claim, done) catch {};
}
