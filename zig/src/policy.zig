//! Release capabilities, bounded-auto policy, root execution policy and the
//! fail-closed route capability/concrete policy. All defaults are closed.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;

pub const FEATURES = [_][]const u8{ "routeAssist", "boundedAuto" };
pub const MODES = [_][]const u8{ "normal", "observe-only", "safe-disabled" };
pub const ROUTE_STAGES = [_][]const u8{ "observe", "assist", "auto", "disabled" };
pub const AUTO_MAX_RISK = "low";
pub const AUTO_ROUTE_OPS = [_][]const u8{ "routingRule.insert", "routingRule.replaceManaged" };
pub const DEFAULT_RELEASE_CAPABILITIES_PATH = "/opt/rill-xray-agent/share/release-capabilities.json";
pub const DEFAULT_ROOT_DIR = "/var/lib/rill-xray-agent-root";
pub const DEFAULT_PROJECTION_PATH = "/var/lib/rill-xray-agent-xray/status/execution-policy.json";

pub fn inList(list: []const []const u8, value: []const u8) bool {
    for (list) |x| if (util.eql(x, value)) return true;
    return false;
}

// ------------------------------------------------------------ release gates

pub const ReleaseCapabilities = struct {
    alloc: Allocator,
    manifest: std.json.ObjectMap,

    pub fn load(alloc: Allocator, path: ?[]const u8) !ReleaseCapabilities {
        const p = path orelse (util.getenv("RILL_RELEASE_CAPABILITIES_PATH") orelse DEFAULT_RELEASE_CAPABILITIES_PATH);
        var manifest: std.json.ObjectMap = .{};
        for (FEATURES) |f| {
            var e = util.objAlloc(alloc);
            try util.putBool(&e, "supported", true);
            try util.putBool(&e, "released", false);
            try manifest.put(alloc, f, e);
        }
        var parsed = fs.readJson(alloc, p) catch return .{ .alloc = alloc, .manifest = manifest };
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v) or (util.getInt(v, "schemaVersion") orelse 0) != 1) return .{ .alloc = alloc, .manifest = manifest };
        const features = util.get(v, "features") orelse return .{ .alloc = alloc, .manifest = manifest };
        if (!util.isObj(features)) return .{ .alloc = alloc, .manifest = manifest };
        for (FEATURES) |f| {
            const entry = util.get(features, f) orelse continue;
            if (!util.isObj(entry)) continue;
            const cur = manifest.get(f).?;
            var supported = util.getBool(cur, "supported") orelse true;
            var released = util.getBool(cur, "released") orelse false;
            if (util.getBool(entry, "supported")) |bv| supported = bv;
            if (util.getBool(entry, "released")) |bv| released = bv;
            var e = util.objAlloc(alloc);
            try util.putBool(&e, "supported", supported);
            try util.putBool(&e, "released", released);
            try manifest.put(alloc, f, e);
        }
        return .{ .alloc = alloc, .manifest = manifest };
    }

    pub fn isSupported(self: *const ReleaseCapabilities, feature: []const u8) bool {
        const e = self.manifest.get(feature) orelse return true;
        return util.getBool(e, "supported") orelse true;
    }

    pub fn isReleased(self: *const ReleaseCapabilities, feature: []const u8) bool {
        const e = self.manifest.get(feature) orelse return false;
        return util.getBool(e, "released") orelse false;
    }

    pub fn status(self: *const ReleaseCapabilities, feature: []const u8, stage: []const u8) []const u8 {
        if (!self.isSupported(feature)) return "unsupported";
        if (!self.isReleased(feature)) return "supported_locked";
        var enabled = false;
        if (util.eql(feature, "routeAssist")) {
            enabled = util.eql(stage, "assist") or util.eql(stage, "auto");
        } else if (util.eql(feature, "boundedAuto")) {
            enabled = util.eql(stage, "auto");
        }
        return if (enabled) "available_enabled" else "available_disabled";
    }

    pub fn toValue(self: *const ReleaseCapabilities, alloc: Allocator, stage: []const u8) !util.Value {
        var out = util.objAlloc(alloc);
        try util.putInt(&out, "schemaVersion", 1);
        var features = util.objAlloc(alloc);
        for (FEATURES) |f| {
            var e = util.objAlloc(alloc);
            try util.putBool(&e, "supported", self.isSupported(f));
            try util.putBool(&e, "released", self.isReleased(f));
            try util.putStr(&e, "status", self.status(f, stage));
            try features.object.put(util.scratch(), f, e);
        }
        try util.put(&out, "features", features);
        return out;
    }
};

// ------------------------------------------------------------ auto policy

pub const AutoConfig = struct {
    same_recommendation_cooldown: i64 = 1800,
    global_cooldown: i64 = 300,
    max_mutations_per_hour: i64 = 3,
    fuse_limit: i64 = 2,
};

pub const AutoPolicy = struct {
    alloc: Allocator,
    path: []const u8,
    config: AutoConfig,
    now_override: ?i64,
    integrity_valid: bool = true,
    corrupt_reason: ?[]const u8 = null,
    state: util.Value,
    mutex: util.Mutex = .{},

    pub fn load(alloc: Allocator, path: []const u8, config: AutoConfig, now: ?i64) !AutoPolicy {
        // Every field of the long-lived state must be owned by `alloc` (the
        // process allocator). A request arena installed by the caller must not
        // leak into state that outlives the request.
        const prev = util.setScratch(alloc);
        defer _ = util.setScratch(prev);
        var self = AutoPolicy{
            .alloc = alloc,
            .path = try alloc.dupe(u8, path),
            .config = config,
            .now_override = now,
            .state = freshState(alloc),
        };
        self.state = try self.loadState();
        return self;
    }

    fn clock(self: *AutoPolicy) i64 {
        return self.now_override orelse util.nowSeconds();
    }

    fn corrupt(self: *AutoPolicy, reason: []const u8) !util.Value {
        self.integrity_valid = false;
        self.corrupt_reason = reason;
        return freshState(self.alloc);
    }

    fn loadState(self: *AutoPolicy) !util.Value {
        if (fs.isSymlink(self.path)) return self.corrupt("policy path must be a regular file, not a symlink or special file");
        if (!fs.exists(self.path)) return freshState(self.alloc);
        if (!fs.isRegularNoFollow(self.path)) return self.corrupt("policy path must be a regular file, not a symlink or special file");
        const st = fs.statNoFollow(self.path) catch return self.corrupt("policy file unreadable");
        if ((st.mode & 0o022) != 0) return self.corrupt("policy file must not be group/world writable");
        var parsed = fs.readJson(self.alloc, self.path) catch return self.corrupt("policy file unparseable");
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v)) return self.corrupt("policy file root must be a JSON object");
        const required = [_]struct { key: []const u8, kind: enum { int, bool, obj, arr } }{
            .{ .key = "lastAutoAtEpochSeconds", .kind = .int },
            .{ .key = "lastByRecommendation", .kind = .obj },
            .{ .key = "mutationTimes", .kind = .arr },
            .{ .key = "consecutiveRollbacks", .kind = .int },
            .{ .key = "fuseOpen", .kind = .bool },
            .{ .key = "fuseAcknowledged", .kind = .bool },
        };
        for (required) |req| {
            const item = util.get(v, req.key) orelse return self.corrupt("policy file missing required keys");
            const ok = switch (req.kind) {
                .int => util.isInt(item),
                .bool => util.isBool(item),
                .obj => util.isObj(item),
                .arr => util.isArr(item),
            };
            if (!ok) return self.corrupt("policy key has wrong type");
        }
        if (util.get(v, "fuseOpenedAtEpochSeconds")) |fo| {
            if (fo != .null and !util.isInt(fo)) return self.corrupt("policy key 'fuseOpenedAtEpochSeconds' must be an int or null");
        } else return self.corrupt("policy file missing required keys");
        if (util.get(v, "mutationTimes")) |mt| {
            for (mt.array.items) |t| if (!util.isInt(t)) return self.corrupt("policy mutationTimes must contain only integers");
        }
        if (util.get(v, "lastByRecommendation")) |lbr| {
            var it = lbr.object.iterator();
            while (it.next()) |e| if (!util.isInt(e.value_ptr.*)) return self.corrupt("policy lastByRecommendation values must be integers");
        }
        var out = try util.clone(self.alloc, v);
        const processed = util.get(out, "processedOutcomes");
        if (processed == null or processed.? == .null) {
            var po = util.objAlloc(self.alloc);
            try util.put(&po, "applied", util.objAlloc(self.alloc));
            try util.put(&po, "rolledBack", util.objAlloc(self.alloc));
            try out.object.put(self.alloc, "processedOutcomes", po);
        } else if (!validProcessed(processed.?)) {
            return self.corrupt("policy processedOutcomes must be a dict of kind -> {outcomeId: epoch}");
        }
        if (out.object.getPtr("fuseOpenedAtEpochSeconds") == null) {
            try out.object.put(self.alloc, "fuseOpenedAtEpochSeconds", .null);
        }
        return out;
    }

    fn validProcessed(v: util.Value) bool {
        if (!util.isObj(v)) return false;
        var it = v.object.iterator();
        while (it.next()) |e| {
            if (!util.isObj(e.value_ptr.*)) return false;
            var it2 = e.value_ptr.object.iterator();
            while (it2.next()) |e2| if (!util.isInt(e2.value_ptr.*)) return false;
        }
        return true;
    }

    pub fn snapshot(self: *AutoPolicy, alloc: Allocator) !util.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        const prev = util.setScratch(alloc);
        defer _ = util.setScratch(prev);
        const now = self.clock();
        const last_auto = util.getInt(self.state, "lastAutoAtEpochSeconds") orelse 0;
        const remaining: i64 = if (last_auto == 0) 0 else @max(0, self.config.global_cooldown - (now - last_auto));
        var mutations: i64 = 0;
        if (util.get(self.state, "mutationTimes")) |mt| {
            for (mt.array.items) |t| {
                if (now - (util.parseI64(t) orelse 0) < 3600) mutations += 1;
            }
        }
        var o = util.objAlloc(alloc);
        try util.putStr(&o, "integrity", if (self.integrity_valid) "valid" else "invalid");
        if (self.corrupt_reason) |r| try util.putStr(&o, "corruptReason", r) else try util.put(&o, "corruptReason", .null);
        try util.putBool(&o, "canAutoApply", self.integrity_valid);
        try util.putBool(&o, "fuseOpen", util.getBool(self.state, "fuseOpen") orelse false);
        try util.putBool(&o, "fuseAcknowledged", util.getBool(self.state, "fuseAcknowledged") orelse false);
        try util.put(&o, "fuseOpenedAtEpochSeconds", util.get(self.state, "fuseOpenedAtEpochSeconds") orelse .null);
        try util.putInt(&o, "consecutiveRollbacks", util.getInt(self.state, "consecutiveRollbacks") orelse 0);
        try util.putInt(&o, "consecutiveRollbackFuseLimit", self.config.fuse_limit);
        try util.putInt(&o, "autoMutationsLastHour", mutations);
        try util.putInt(&o, "maxAutoMutationsPerHour", self.config.max_mutations_per_hour);
        try util.putInt(&o, "globalCooldownRemainingSeconds", remaining);
        try util.putInt(&o, "lastAutoAtEpochSeconds", last_auto);
        return o;
    }

    pub const Decision = struct {
        allowed: bool,
        blocked: std.array_list.Managed([]const u8),
    };

    pub fn evaluate(self: *AutoPolicy, alloc: Allocator, recommendation_id: []const u8) !Decision {
        self.mutex.lock();
        defer self.mutex.unlock();
        var blocked = std.array_list.Managed([]const u8).init(alloc);
        if (!self.integrity_valid) {
            try blocked.append("policy_corrupt");
            return .{ .allowed = false, .blocked = blocked };
        }
        const now = self.clock();
        if ((util.getBool(self.state, "fuseOpen") orelse false) and !(util.getBool(self.state, "fuseAcknowledged") orelse false))
            try blocked.append("fusible_closed");
        var last_rec: i64 = 0;
        if (util.get(self.state, "lastByRecommendation")) |lbr| {
            if (lbr.object.get(recommendation_id)) |x| last_rec = util.parseI64(x) orelse 0;
        }
        if (last_rec != 0 and now - last_rec < self.config.same_recommendation_cooldown)
            try blocked.append("same_recommendation_cooldown");
        const last_auto = util.getInt(self.state, "lastAutoAtEpochSeconds") orelse 0;
        if (last_auto != 0 and now - last_auto < self.config.global_cooldown)
            try blocked.append("auto_global_cooldown");
        // Read-only count of the rolling window: a status/evaluate call must
        // never mutate long-lived state or allocate into the request arena.
        var count: i64 = 0;
        if (util.get(self.state, "mutationTimes")) |mt| {
            for (mt.array.items) |t| {
                if (now - (util.parseI64(t) orelse 0) < 3600) count += 1;
            }
        }
        if (count >= self.config.max_mutations_per_hour) try blocked.append("auto_rate_limited");
        if ((util.getInt(self.state, "consecutiveRollbacks") orelse 0) >= self.config.fuse_limit)
            try blocked.append("fusible_closed");
        return .{ .allowed = blocked.items.len == 0, .blocked = blocked };
    }

    fn requireValid(self: *AutoPolicy) !void {
        if (!self.integrity_valid) return error.AutoPolicyIntegrity;
    }

    fn processedKind(self: *AutoPolicy, kind: []const u8) !*util.Value {
        const processed = self.state.object.getPtr("processedOutcomes").?;
        if (processed.object.getPtr(kind)) |m| return m;
        try util.put(processed, kind, util.objAlloc(util.scratch()));
        return processed.object.getPtr(kind).?;
    }

    pub fn recordApply(self: *AutoPolicy, recommendation_id: []const u8, outcome_id: ?[]const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.requireValid();
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        const now = self.clock();
        const applied = try self.processedKind("applied");
        if (outcome_id) |oid| {
            if (applied.object.contains(oid)) return;
        }
        try self.state.object.put(util.scratch(), "lastAutoAtEpochSeconds", .{ .integer = now });
        const lbr = self.state.object.getPtr("lastByRecommendation").?;
        try lbr.object.put(util.scratch(), recommendation_id, .{ .integer = now });
        var kept = util.arrAlloc(util.scratch());
        if (util.get(self.state, "mutationTimes")) |mt| {
            for (mt.array.items) |t| {
                if (now - (util.parseI64(t) orelse 0) < 3600) try kept.array.append(t);
            }
        }
        try kept.array.append(.{ .integer = now });
        try self.state.object.put(util.scratch(), "mutationTimes", kept);
        if (!(util.getBool(self.state, "fuseOpen") orelse false)) {
            try self.state.object.put(util.scratch(), "consecutiveRollbacks", .{ .integer = 0 });
        }
        if (outcome_id) |oid| try applied.object.put(util.scratch(), oid, .{ .integer = now });
        try self.persist();
    }

    pub fn recordRollback(self: *AutoPolicy, outcome_id: ?[]const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.requireValid();
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        const now = self.clock();
        const rolled = try self.processedKind("rolledBack");
        if (outcome_id) |oid| {
            if (rolled.object.contains(oid)) return;
        }
        const cur = (util.getInt(self.state, "consecutiveRollbacks") orelse 0) + 1;
        try self.state.object.put(util.scratch(), "consecutiveRollbacks", .{ .integer = cur });
        if (cur >= self.config.fuse_limit) {
            try self.state.object.put(util.scratch(), "fuseOpen", .{ .bool = true });
            try self.state.object.put(util.scratch(), "fuseOpenedAtEpochSeconds", .{ .integer = now });
            try self.state.object.put(util.scratch(), "fuseAcknowledged", .{ .bool = false });
        }
        if (outcome_id) |oid| try rolled.object.put(util.scratch(), oid, .{ .integer = now });
        try self.persist();
    }

    pub fn acknowledgeFuse(self: *AutoPolicy, acknowledged: bool) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.requireValid();
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        if (acknowledged and (util.getBool(self.state, "fuseOpen") orelse false)) {
            try self.state.object.put(util.scratch(), "fuseAcknowledged", .{ .bool = true });
            try self.state.object.put(util.scratch(), "consecutiveRollbacks", .{ .integer = 0 });
        } else if (!acknowledged) {
            try self.state.object.put(util.scratch(), "fuseAcknowledged", .{ .bool = false });
        }
        try self.persist();
    }

    fn persist(self: *AutoPolicy) !void {
        // Callers hold `mutex` and have installed `self.alloc` as the scratch
        // allocator, so every node in `self.state` is process-owned. Never
        // clone from the request arena here: that would leave long-lived state
        // pointing at a frame released when the request ends.
        fs.writeJson(self.alloc, self.path, self.state, 0o600) catch return error.Io;
    }
};

fn freshState(alloc: Allocator) util.Value {
    var o = util.objAlloc(alloc);
    putFresh(&o, alloc) catch {};
    return o;
}

/// Nested containers must come from the caller's allocator: `freshState` runs
/// on the request arena for every health/diagnose call, so allocating them from
/// the page allocator leaked one object map (a few kB of mmap) per request.
fn putFresh(o: *util.Value, alloc: Allocator) !void {
    try util.putInt(o, "lastAutoAtEpochSeconds", 0);
    try util.put(o, "lastByRecommendation", util.objAlloc(alloc));
    try util.put(o, "mutationTimes", util.arrAlloc(alloc));
    try util.putInt(o, "consecutiveRollbacks", 0);
    try util.putBool(o, "fuseOpen", false);
    try util.put(o, "fuseOpenedAtEpochSeconds", .null);
    try util.putBool(o, "fuseAcknowledged", false);
    // Python fresh default is an EMPTY processedOutcomes object; the nested
    // applied/rolledBack maps are created lazily by recordApply/recordRollback
    // (setdefault semantics) and backfilled only when loading an old file.
    try util.put(o, "processedOutcomes", util.objAlloc(alloc));
}

// ------------------------------------------------------------ root policy

pub const RootExecutionPolicy = struct {
    alloc: Allocator,
    root_dir: []const u8,
    policy_path: []const u8,
    ledger_path: []const u8,
    now_override: ?i64,
    integrity_valid: bool = true,
    corrupt_reason: ?[]const u8 = null,
    policy: util.Value,
    auto: AutoPolicy,

    pub fn load(alloc: Allocator, root_dir: ?[]const u8, now: ?i64, config: AutoConfig) !RootExecutionPolicy {
        const prev = util.setScratch(alloc);
        defer _ = util.setScratch(prev);
        const dir = root_dir orelse util.getenv("RILL_ROOT_POLICY_DIR") orelse DEFAULT_ROOT_DIR;
        const ppath = try std.fmt.allocPrint(alloc, "{s}/execution-policy.json", .{dir});
        const lpath = try std.fmt.allocPrint(alloc, "{s}/auto-execution-ledger.json", .{dir});
        var self = RootExecutionPolicy{
            .alloc = alloc,
            .root_dir = try alloc.dupe(u8, dir),
            .policy_path = ppath,
            .ledger_path = lpath,
            .now_override = now,
            .policy = try defaultPolicy(alloc),
            .auto = try AutoPolicy.load(alloc, lpath, config, now),
        };
        self.policy = try self.loadPolicy();
        return self;
    }

    fn clock(self: *RootExecutionPolicy) i64 {
        return self.now_override orelse util.nowSeconds();
    }

    fn corrupt(self: *RootExecutionPolicy, reason: []const u8) !util.Value {
        self.integrity_valid = false;
        self.corrupt_reason = reason;
        return defaultPolicy(self.alloc);
    }

    fn loadPolicy(self: *RootExecutionPolicy) !util.Value {
        const path = self.policy_path;
        if (fs.isSymlink(path)) return self.corrupt("execution policy must be a regular file, not a symlink or special file");
        if (!fs.exists(path)) return defaultPolicy(self.alloc);
        if (!fs.isRegularNoFollow(path)) return self.corrupt("execution policy must be a regular file, not a symlink or special file");
        const st = fs.statNoFollow(path) catch return self.corrupt("execution policy unreadable");
        if ((st.mode & 0o022) != 0) return self.corrupt("execution policy must not be group/world writable");
        var parsed = fs.readJson(self.alloc, path) catch return self.corrupt("execution policy unparseable");
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v)) return self.corrupt("execution policy root must be a JSON object");
        const checks = [_]struct { key: []const u8, kind: enum { int, bool, str, nullable_int } }{
            .{ .key = "schemaVersion", .kind = .int },
            .{ .key = "executionEpoch", .kind = .int },
            .{ .key = "autoConfirmed", .kind = .bool },
            .{ .key = "autoConfirmedAtEpochSeconds", .kind = .nullable_int },
            .{ .key = "mode", .kind = .str },
            .{ .key = "routeStage", .kind = .str },
        };
        for (checks) |c| {
            const item = util.get(v, c.key) orelse return self.corrupt("execution policy missing required keys");
            const ok = switch (c.kind) {
                .int => util.isInt(item),
                .bool => util.isBool(item),
                .str => util.isStr(item),
                .nullable_int => item == .null or util.isInt(item),
            };
            if (!ok) return self.corrupt("execution policy key has wrong type");
        }
        if ((util.getInt(v, "schemaVersion") orelse 0) != 1) return self.corrupt("execution policy schemaVersion != 1");
        const epoch_val = util.getInt(v, "executionEpoch") orelse -1;
        if (epoch_val < 0) return self.corrupt("execution policy executionEpoch invalid");
        if (!inList(&MODES, util.getStr(v, "mode") orelse "")) return self.corrupt("execution policy mode invalid");
        if (!inList(&ROUTE_STAGES, util.getStr(v, "routeStage") orelse "")) return self.corrupt("execution policy routeStage invalid");
        return try util.clone(self.alloc, v);
    }

    pub fn integrity(self: *RootExecutionPolicy) bool {
        return self.integrity_valid and self.auto.integrity_valid;
    }

    pub fn corruptReasonAlloc(self: *RootExecutionPolicy, alloc: Allocator) !?[]const u8 {
        if (!self.integrity_valid) return self.corrupt_reason;
        if (!self.auto.integrity_valid) {
            return try std.fmt.allocPrint(alloc, "auto ledger: {s}", .{self.auto.corrupt_reason orelse "invalid"});
        }
        return null;
    }

    fn requireValid(self: *RootExecutionPolicy) !void {
        if (!self.integrity()) return error.RootPolicyIntegrity;
    }

    pub fn epoch(self: *RootExecutionPolicy) i64 {
        return util.getInt(self.policy, "executionEpoch") orelse 0;
    }

    pub fn isAutoConfirmed(self: *RootExecutionPolicy) bool {
        return util.getBool(self.policy, "autoConfirmed") orelse false;
    }

    pub fn mode(self: *RootExecutionPolicy) []const u8 {
        return util.getStr(self.policy, "mode") orelse "observe-only";
    }

    pub fn routeStage(self: *RootExecutionPolicy) []const u8 {
        return util.getStr(self.policy, "routeStage") orelse "observe";
    }

    fn persistPolicy(self: *RootExecutionPolicy) !void {
        // Mutations install `self.alloc` as the scratch allocator; the
        // persistent policy object is process-owned and never cloned from a
        // request arena.
        fs.writeJson(self.alloc, self.policy_path, self.policy, 0o600) catch return error.Io;
    }

    pub fn setMode(self: *RootExecutionPolicy, new_mode: []const u8) !bool {
        if (!inList(&MODES, new_mode)) return error.IllegalArgument;
        try self.requireValid();
        if (util.eql(self.mode(), new_mode)) return false;
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        try self.policy.object.put(util.scratch(), "mode", .{ .string = new_mode });
        try self.policy.object.put(util.scratch(), "executionEpoch", .{ .integer = self.epoch() + 1 });
        try self.persistPolicy();
        return true;
    }

    pub fn setRouteStage(self: *RootExecutionPolicy, stage: []const u8) !bool {
        if (!inList(&ROUTE_STAGES, stage)) return error.IllegalArgument;
        try self.requireValid();
        if (util.eql(self.routeStage(), stage)) return false;
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        try self.policy.object.put(util.scratch(), "routeStage", .{ .string = stage });
        try self.policy.object.put(util.scratch(), "executionEpoch", .{ .integer = self.epoch() + 1 });
        try self.persistPolicy();
        return true;
    }

    pub fn safeDisable(self: *RootExecutionPolicy) !bool {
        try self.requireValid();
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        var changed = false;
        if (!util.eql(self.mode(), "safe-disabled")) {
            try self.policy.object.put(util.scratch(), "mode", .{ .string = "safe-disabled" });
            changed = true;
        }
        try self.policy.object.put(util.scratch(), "autoConfirmed", .{ .bool = false });
        try self.policy.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .null);
        try self.policy.object.put(util.scratch(), "executionEpoch", .{ .integer = self.epoch() + 1 });
        try self.persistPolicy();
        return changed;
    }

    pub fn setAutoConfirmed(self: *RootExecutionPolicy, confirmed: bool) !bool {
        try self.requireValid();
        if (self.isAutoConfirmed() == confirmed) return false;
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        try self.policy.object.put(util.scratch(), "autoConfirmed", .{ .bool = confirmed });
        if (confirmed) {
            try self.policy.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .{ .integer = self.clock() });
        } else {
            try self.policy.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .null);
        }
        try self.policy.object.put(util.scratch(), "executionEpoch", .{ .integer = self.epoch() + 1 });
        try self.persistPolicy();
        return true;
    }

    pub fn resetPolicy(self: *RootExecutionPolicy) !void {
        try self.requireValid();
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        try self.policy.object.put(util.scratch(), "executionEpoch", .{ .integer = self.epoch() + 1 });
        try self.policy.object.put(util.scratch(), "autoConfirmed", .{ .bool = false });
        try self.policy.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .null);
        try self.persistPolicy();
    }

    /// Mirror of Python RootExecutionPolicy.acknowledge_fuse: the fuse
    /// acknowledgment transition bumps executionEpoch only when the
    /// acknowledged flag actually changes.
    pub fn acknowledgeFuse(self: *RootExecutionPolicy, acknowledged: bool) !void {
        try self.requireValid();
        const prev = util.setScratch(self.alloc);
        defer _ = util.setScratch(prev);
        const before = try self.auto.snapshot(self.alloc);
        try self.auto.acknowledgeFuse(acknowledged);
        const after = try self.auto.snapshot(self.alloc);
        const b = util.getBool(before, "fuseAcknowledged") orelse false;
        const a = util.getBool(after, "fuseAcknowledged") orelse false;
        if (b != a) {
            try self.policy.object.put(util.scratch(), "executionEpoch", .{ .integer = self.epoch() + 1 });
            try self.persistPolicy();
        }
    }

    pub fn snapshot(self: *RootExecutionPolicy, alloc: Allocator) !util.Value {
        const prev = util.setScratch(alloc);
        defer _ = util.setScratch(prev);
        const ledger = try self.auto.snapshot(alloc);
        var o = util.objAlloc(alloc);
        try util.putStr(&o, "integrity", if (self.integrity()) "valid" else "invalid");
        const reason = try self.corruptReasonAlloc(alloc);
        if (reason) |r| try util.putStr(&o, "corruptReason", r) else try util.put(&o, "corruptReason", .null);
        try util.putInt(&o, "executionEpoch", self.epoch());
        try util.putBool(&o, "autoConfirmed", self.isAutoConfirmed());
        try util.put(&o, "autoConfirmedAtEpochSeconds", util.get(self.policy, "autoConfirmedAtEpochSeconds") orelse .null);
        try util.putStr(&o, "mode", self.mode());
        try util.putStr(&o, "routeStage", self.routeStage());
        inline for (.{ "fuseOpen", "fuseAcknowledged", "fuseOpenedAtEpochSeconds", "consecutiveRollbacks", "consecutiveRollbackFuseLimit", "autoMutationsLastHour", "maxAutoMutationsPerHour", "globalCooldownRemainingSeconds", "lastAutoAtEpochSeconds" }) |key| {
            try o.object.put(util.scratch(), key, ledger.object.get(key).?);
        }
        return o;
    }

    pub fn snapshotDigest(self: *RootExecutionPolicy, alloc: Allocator) ![64]u8 {
        const snap = try self.snapshot(alloc);
        return util.digestHex(alloc, snap);
    }

    pub fn writeProjection(self: *RootExecutionPolicy, path: []const u8) !void {
        const snap = try self.snapshot(self.alloc);
        const hex = try util.digestHex(self.alloc, snap);
        var o = util.objAlloc(util.scratch());
        try util.putInt(&o, "schemaVersion", 1);
        try util.putStr(&o, "policySnapshotDigest", &hex);
        try util.put(&o, "policy", snap);
        fs.writeJson(self.alloc, path, o, 0o640) catch return error.Io;
    }

    pub fn evaluateAuto(self: *RootExecutionPolicy, alloc: Allocator, recommendation_id: []const u8, requested_epoch: i64, risk: []const u8, operations: util.Value) !AutoPolicy.Decision {
        var blocked = std.array_list.Managed([]const u8).init(alloc);
        if (!self.integrity()) {
            try blocked.append("policy_corrupt");
            return .{ .allowed = false, .blocked = blocked };
        }
        if (util.eql(self.mode(), "safe-disabled")) try blocked.append("mode_safe_disabled");
        if (requested_epoch != self.epoch()) try blocked.append("execution_epoch_mismatch");
        if (!self.isAutoConfirmed()) try blocked.append("auto_requires_confirmation");
        const d = try self.auto.evaluate(alloc, recommendation_id);
        for (d.blocked.items) |x| try blocked.append(x);
        if (!util.eql(risk, AUTO_MAX_RISK)) try blocked.append("auto_risk_not_eligible");
        if (!autoOpsAllowlisted(operations)) try blocked.append("auto_op_not_allowlisted");
        return .{ .allowed = blocked.items.len == 0, .blocked = blocked };
    }
};

fn defaultPolicy(alloc: Allocator) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 1);
    try util.putInt(&o, "executionEpoch", 0);
    try util.putBool(&o, "autoConfirmed", false);
    try util.put(&o, "autoConfirmedAtEpochSeconds", .null);
    try util.putStr(&o, "mode", "observe-only");
    try util.putStr(&o, "routeStage", "observe");
    return o;
}

fn autoOpsAllowlisted(operations: util.Value) bool {
    switch (operations) {
        .array => |arr| {
            if (arr.items.len == 0) return false;
            for (arr.items) |op| {
                if (!util.isObj(op)) return false;
                const name = util.getStr(op, "op") orelse return false;
                if (!inList(&AUTO_ROUTE_OPS, name)) return false;
            }
            return true;
        },
        else => return false,
    }
}

// ------------------------------------------------------------ route policy

pub const RouteInputs = struct {
    mode: []const u8,
    configured_stage: []const u8,
    health_ready: bool,
    recovery_required: bool,
    observation_fresh: bool,
    observation_integrity_valid: bool,
    timeline_integrity_valid: bool,
    plan_valid: bool = false,
    plan_not_expired: bool = false,
    generation_match: bool = false,
    config_hash_match: bool = false,
    execution_epoch_match: bool = false,
    fusible_open: bool = false,
    rate_limit_ok: bool = false,
    cooldown_ok: bool = false,
    auto_confirmed: bool = false,
    risk_auto_eligible: bool = false,
    auto_allowlisted_op: bool = false,
};

pub fn featureStatus(rc: *const ReleaseCapabilities, feature: []const u8) []const u8 {
    if (!rc.isSupported(feature)) return "unsupported";
    if (!rc.isReleased(feature)) return "unreleased";
    return "released";
}

pub fn evaluateRoute(alloc: Allocator, rc: *const ReleaseCapabilities, in: RouteInputs) !util.Value {
    if (util.eql(in.mode, "safe-disabled")) {
        var b = util.arrAlloc(alloc);
        try util.append(&b, .{ .string = "mode_safe_disabled" });
        return result(alloc, false, false, false, false, false, "disabled", b);
    }
    if (util.eql(in.mode, "observe-only")) {
        var b = util.arrAlloc(alloc);
        try util.append(&b, .{ .string = "mode_observe_only" });
        return result(alloc, true, false, false, false, false, "observe", b);
    }
    var blocked = std.array_list.Managed([]const u8).init(alloc);
    if (!in.health_ready) try blocked.append("health_not_ready");
    if (in.recovery_required) try blocked.append("recovery_required");
    if (!in.observation_integrity_valid) try blocked.append("observation_integrity_invalid");
    if (!in.timeline_integrity_valid) try blocked.append("timeline_integrity_invalid");

    const need_assist = util.eql(in.configured_stage, "assist") or util.eql(in.configured_stage, "auto");
    const need_auto = util.eql(in.configured_stage, "auto");
    const assist = featureStatus(rc, "routeAssist");
    const auto = featureStatus(rc, "boundedAuto");
    if (need_assist and !util.eql(assist, "released")) {
        try blocked.append(if (util.eql(assist, "unreleased")) "feature_not_released" else "feature_not_supported");
    }
    if (need_auto and !util.eql(auto, "released")) {
        try blocked.append(if (util.eql(auto, "unreleased")) "feature_not_released" else "feature_not_supported");
    }
    if (need_assist or need_auto) {
        if (!in.plan_valid) try blocked.append("plan_invalid");
        if (!in.plan_not_expired) try blocked.append("plan_expired");
        if (!in.generation_match) try blocked.append("generation_mismatch");
        if (!in.config_hash_match) try blocked.append("config_hash_mismatch");
        if (!in.execution_epoch_match) try blocked.append("execution_epoch_mismatch");
    }
    if (need_auto) {
        if (!in.observation_fresh) try blocked.append("observation_stale");
        if (!in.fusible_open) try blocked.append("fusible_closed");
        if (!in.rate_limit_ok) try blocked.append("rate_limited");
        if (!in.cooldown_ok) try blocked.append("in_cooldown");
        if (!in.auto_confirmed) try blocked.append("auto_requires_confirmation");
        if (!in.risk_auto_eligible) try blocked.append("auto_risk_not_eligible");
        if (!in.auto_allowlisted_op) try blocked.append("auto_op_not_allowlisted");
    }
    const plan_gates_ok = in.plan_valid and in.plan_not_expired and in.generation_match and in.config_hash_match and in.execution_epoch_match;
    const can_plan = in.health_ready and !in.recovery_required and in.observation_integrity_valid and in.timeline_integrity_valid;
    const manual_ok = util.eql(assist, "released") and (util.eql(in.configured_stage, "assist") or util.eql(in.configured_stage, "auto")) and can_plan and plan_gates_ok;
    const auto_ok = util.eql(auto, "released") and util.eql(in.configured_stage, "auto") and can_plan and plan_gates_ok and
        in.observation_fresh and in.fusible_open and in.rate_limit_ok and in.cooldown_ok and in.auto_confirmed and in.risk_auto_eligible and in.auto_allowlisted_op;
    const effective: []const u8 = if (auto_ok) "auto" else if (manual_ok) "assist" else "observe";
    const any_available = !util.eql(assist, "unsupported") or !util.eql(auto, "unsupported");
    const shadow = !in.recovery_required and in.health_ready and in.observation_integrity_valid and in.timeline_integrity_valid and any_available;

    var b = util.arrAlloc(alloc);
    for (blocked.items) |x| try util.append(&b, .{ .string = x });
    return result(alloc, can_plan, manual_ok, manual_ok, auto_ok, shadow, effective, b);
}

fn result(alloc: Allocator, can_plan: bool, approve: bool, apply: bool, auto: bool, shadow: bool, stage: []const u8, blocked: util.Value) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putBool(&o, "canPlan", can_plan);
    try util.putBool(&o, "canManualApprove", approve);
    try util.putBool(&o, "canManualApply", apply);
    try util.putBool(&o, "canAutoApply", auto);
    try util.putBool(&o, "shadowWouldApply", shadow);
    try util.putStr(&o, "effectiveStage", stage);
    try util.put(&o, "blockedBy", blocked);
    return o;
}

pub const PlanFacts = struct {
    plan_valid: bool,
    plan_not_expired: bool,
    generation_match: bool,
    config_hash_match: bool,
    execution_epoch_valid: bool,
};

pub fn planFacts(plan: util.Value, now: i64, current_generation: i64, current_config_sha: []const u8, current_epoch: ?i64) PlanFacts {
    var f = PlanFacts{ .plan_valid = false, .plan_not_expired = false, .generation_match = false, .config_hash_match = false, .execution_epoch_valid = false };
    if (!util.isObj(plan)) return f;
    f.plan_valid = (util.getInt(plan, "schemaVersion") orelse 0) == 1 and
        (util.getStr(plan, "planSha256") orelse @as([]const u8, "")).len > 0;
    if (util.getInt(plan, "expiresAtEpochSeconds")) |exp| f.plan_not_expired = now <= exp;
    f.generation_match = (util.getInt(plan, "configurationGeneration") orelse -1) == current_generation;
    const sha: []const u8 = util.getStr(plan, "sourceConfigSha256") orelse "";
    f.config_hash_match = sha.len > 0 and util.eql(sha, current_config_sha);
    if (current_epoch) |e| f.execution_epoch_valid = e >= 0;
    return f;
}

test "auto policy state survives request arena release and fuse ack reopens" {
    var proc_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer proc_arena.deinit();
    const proc = proc_arena.allocator();
    var tmp = util.TestTmp.init("auto-policy") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(proc, "{s}/auto.json", .{tmp.pathBuf()});
    var pol = try AutoPolicy.load(proc, path, .{}, 1700000000);
    {
        var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer req_arena.deinit();
        const prev = util.setScratch(req_arena.allocator());
        defer _ = util.setScratch(prev);
        try pol.recordApply("rec-1", null);
        _ = try pol.evaluate(req_arena.allocator(), "rec-1");
    }
    // The request arena is gone: reading the long-lived state must still be
    // valid (previously it pointed into the released arena).
    const snap = try pol.snapshot(proc);
    try std.testing.expectEqualStrings("valid", util.getStr(snap, "integrity").?);
    try std.testing.expect(util.getBool(snap, "canAutoApply").?);

    try pol.recordRollback(null);
    try pol.recordRollback(null);
    const blocked = try pol.evaluate(proc, "rec-x");
    var saw_fuse = false;
    for (blocked.blocked.items) |b| if (util.eql(b, "fusible_closed")) {
        saw_fuse = true;
    };
    try std.testing.expect(saw_fuse);
    try pol.acknowledgeFuse(true);
    const after = try pol.evaluate(proc, "rec-x");
    for (after.blocked.items) |b| try std.testing.expect(!util.eql(b, "fusible_closed"));
    const snap2 = try pol.snapshot(proc);
    try std.testing.expect(util.getBool(snap2, "fuseAcknowledged").?);
}
