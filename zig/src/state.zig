//! Closed-decision ledger + Runtime state (schema v4), mirroring the Python
//! reference semantics: fail-closed capacity, idempotent tombstones, one-shot
//! legacy migration and atomic canonical persistence.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const audit = @import("audit.zig");

pub const Allocator = std.mem.Allocator;

pub const GENESIS: [64]u8 = audit.GENESIS;

pub const StateError = error{
    ContractViolation,
    DecisionIdentityConflict,
    LedgerFull,
    MigrationError,
    Io,
    OutOfMemory,
};

pub const ClosedLedger = struct {
    alloc: Allocator,
    root: []const u8,
    max_entries: i64 = 0,
    max_bytes: i64 = 0,
    replay_protection_seconds: i64 = 21600,

    pub fn init(alloc: Allocator, root: []const u8, max_entries: i64, max_bytes: i64) !ClosedLedger {
        try fs.mkdirp(root);
        return .{
            .alloc = alloc,
            .root = try alloc.dupe(u8, root),
            .max_entries = max_entries,
            .max_bytes = max_bytes,
        };
    }

    fn pathFor(self: *ClosedLedger, hash: []const u8) ![]u8 {
        return std.fmt.allocPrint(util.scratch(), "{s}/{s}.json", .{ self.root, hash });
    }

    pub fn count(self: *ClosedLedger) i64 {
        const alloc = util.scratch();
        const names = fs.listNames(alloc, self.root) catch return 0;
        var n: i64 = 0;
        for (names) |name| {
            if (util.endsWith(name, ".json") and !util.startsWith(name, ".")) n += 1;
        }
        return n;
    }

    fn bytes(self: *ClosedLedger) i64 {
        const alloc = util.scratch();
        const names = fs.listNames(alloc, self.root) catch return 0;
        var total: i64 = 0;
        for (names) |name| {
            if (!util.endsWith(name, ".json") or util.startsWith(name, ".")) continue;
            const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.root, name }) catch continue;
            total += @intCast(fs.fileSize(p) catch 0);
        }
        return total;
    }

    /// Returns the tombstone object, a `{corrupt:true,...}` object, or null.
    pub fn getHash(self: *ClosedLedger, hash: []const u8) !?util.Value {
        const p = try self.pathFor(hash);
        if (!fs.isRegularNoFollow(p)) return null;
        var parsed = fs.readJson(self.alloc, p) catch {
            return try corruptTombstone(self.alloc, hash);
        };
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v) or (util.getInt(v, "schemaVersion") orelse 0) != 1) {
            return try corruptTombstone(self.alloc, hash);
        }
        const got = util.getStr(v, "decisionIdHash") orelse return try corruptTombstone(self.alloc, hash);
        if (!util.eql(got, hash)) return try corruptTombstone(self.alloc, hash);
        return try util.clone(util.scratch(), v);
    }

    pub fn get(self: *ClosedLedger, decision_id: []const u8) !?util.Value {
        const hex = util.digestHex(util.scratch(), .{ .string = decision_id }) catch return null;
        return self.getHash(&hex);
    }

    pub fn putHashed(
        self: *ClosedLedger,
        decision_id_hash: []const u8,
        identity_hash: []const u8,
        payload_sha: []const u8,
        closed_at: i64,
        capability: ?[]const u8,
        model_generation: ?i64,
    ) !void {
        if (util.getenv("RILL_LEDGER_IO_ERROR")) |v| {
            if (util.eql(v, "1")) return StateError.LedgerFull;
        }
        const p = try self.pathFor(decision_id_hash);
        var lock = try fs.FileLock.acquire(try std.fmt.allocPrint(util.scratch(), "{s}/.lock", .{self.root}));
        defer lock.release();
        if (fs.exists(p) and !fs.isSymlink(p)) {
            var existing: ?util.Value = null;
            if (fs.readJson(self.alloc, p)) |parsed| {
                defer parsed.deinit();
                if (util.isObj(parsed.value)) existing = try util.clone(util.scratch(), parsed.value);
            } else |_| {}
            if (existing) |ex| {
                if ((util.getInt(ex, "schemaVersion") orelse 0) == 1) {
                    const same_identity = util.getStr(ex, "identityHash");
                    const same_payload = util.getStr(ex, "payloadHash");
                    if (util.eql(util.getStr(ex, "decisionIdHash") orelse "", decision_id_hash) and
                        same_identity != null and util.eql(same_identity.?, identity_hash) and
                        same_payload != null and util.eql(same_payload.?, payload_sha))
                    {
                        if (util.getStr(ex, "capability")) |cap| {
                            if (capability == null or !util.eql(cap, capability.?)) return StateError.LedgerFull;
                        }
                        if (util.get(ex, "modelGeneration")) |mg| {
                            if (model_generation == null or util.parseI64(mg) != model_generation.?) return StateError.LedgerFull;
                        }
                        return;
                    }
                    return StateError.LedgerFull;
                }
                return StateError.LedgerFull;
            }
            return StateError.LedgerFull;
        }
        if (self.max_entries != 0 and self.count() >= self.max_entries) return StateError.LedgerFull;
        if (self.max_bytes != 0 and self.bytes() + 256 > self.max_bytes) return StateError.LedgerFull;
        var tomb = util.objAlloc(util.scratch());
        try util.putInt(&tomb, "schemaVersion", 1);
        try util.putStr(&tomb, "decisionIdHash", decision_id_hash);
        try util.putStr(&tomb, "identityHash", identity_hash);
        try util.putStr(&tomb, "payloadHash", payload_sha);
        try util.putInt(&tomb, "closedAtEpochSeconds", closed_at);
        if (capability) |cap| try util.putStr(&tomb, "capability", cap);
        if (model_generation) |mg| try util.putInt(&tomb, "modelGeneration", mg);
        fs.writeJson(self.alloc, p, tomb, 0o600) catch return StateError.Io;
    }

    pub fn put(self: *ClosedLedger, decision_id: []const u8, identity_hash: []const u8, payload_sha: []const u8, closed_at: i64) !void {
        const hex = util.digestHex(self.alloc, .{ .string = decision_id }) catch return StateError.Io;
        return self.putHashed(&hex, identity_hash, payload_sha, closed_at, null, null);
    }

    pub fn entries(self: *ClosedLedger) !util.Value {
        var out = util.objAlloc(util.scratch());
        const names = fs.listNames(self.alloc, self.root) catch return out;
        var sorted = std.array_list.Managed([]const u8).init(self.alloc);
        for (names) |n| if (util.endsWith(n, ".json") and !util.startsWith(n, ".")) try sorted.append(n);
        std.mem.sort([]const u8, sorted.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (sorted.items) |name| {
            const p = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, name });
            var parsed = fs.readJson(self.alloc, p) catch continue;
            defer parsed.deinit();
            const v = parsed.value;
            if ((util.getInt(v, "schemaVersion") orelse 0) != 1) continue;
            const did = util.getStr(v, "decisionIdHash") orelse continue;
            var e = util.objAlloc(util.scratch());
            try util.put(&e, "payloadHash", util.get(v, "payloadHash") orelse .null);
            try util.put(&e, "closedAtEpochSeconds", util.get(v, "closedAtEpochSeconds") orelse .null);
            try out.object.put(util.scratch(), did, e);
        }
        return out;
    }
};

fn corruptTombstone(alloc: Allocator, hash: []const u8) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putBool(&o, "corrupt", true);
    try util.putStr(&o, "decisionIdHash", hash);
    return o;
}

pub const RuntimeState = struct {
    alloc: Allocator,
    path: []const u8,
    lock_path: []const u8,
    max_completed: i64,
    /// Upper bound on the pending-decision registry, and the age after which an
    /// unresolved registration is invalidated. `pending` is authoritative
    /// protocol state, but a daemon that never trims it grows without bound
    /// (one entry per unresolved `register`), so both limits exist and are
    /// configurable; 0 disables the corresponding limit.
    max_pending: i64,
    pending_ttl_seconds: i64,
    ledger: ClosedLedger,

    pub fn init(
        alloc: Allocator,
        path: []const u8,
        max_completed: i64,
        ledger_dir: []const u8,
        max_ledger_entries: i64,
        max_ledger_bytes: i64,
        replay_protection_seconds: i64,
    ) !RuntimeState {
        var l = try ClosedLedger.init(alloc, ledger_dir, max_ledger_entries, max_ledger_bytes);
        l.replay_protection_seconds = replay_protection_seconds;
        return .{
            .alloc = alloc,
            .path = try alloc.dupe(u8, path),
            .lock_path = try std.fmt.allocPrint(alloc, "{s}/runtime-state.lock", .{fs.dirname(path)}),
            .max_completed = max_completed,
            .max_pending = max_completed,
            .pending_ttl_seconds = 24 * 60 * 60,
            .ledger = l,
        };
    }

    pub fn empty(self: *RuntimeState) !util.Value {
        _ = self;
        var o = util.objAlloc(util.scratch());
        try util.putInt(&o, "schemaVersion", 4);
        try util.putStr(&o, "mode", "observe-only");
        try util.putStr(&o, "routeStage", "observe");
        try util.putBool(&o, "routeAssistEnabled", false);
        try util.putBool(&o, "boundedAutoAllowed", false);
        try util.put(&o, "autoConfirmedAtEpochSeconds", .null);
        try util.put(&o, "pending", util.objAlloc(util.scratch()));
        try util.put(&o, "completed", util.objAlloc(util.scratch()));
        try util.putInt(&o, "restartCount", 0);
        return o;
    }

    pub fn load(self: *RuntimeState) !util.Value {
        if (!fs.exists(self.path)) return self.empty();
        var parsed = fs.readJson(self.alloc, self.path) catch return StateError.ContractViolation;
        defer parsed.deinit();
        var v = try util.clone(util.scratch(), parsed.value);
        if (!util.isObj(v)) return StateError.ContractViolation;
        const schema = util.getInt(v, "schemaVersion") orelse return StateError.ContractViolation;
        if (schema < 1 or schema > 4) return StateError.ContractViolation;
        var dirty = false;
        if (schema != 4) {
            const old = v;
            var m = try self.empty();
            var it = old.object.iterator();
            while (it.next()) |e| {
                if (m.object.getPtr(e.key_ptr.*)) |slot| slot.* = e.value_ptr.*;
            }
            // Preserve the pre-ledger 'closed' mirror for migration.
            if (util.get(old, "closed")) |closed| {
                if (util.isObj(closed) and closed.object.count() > 0) try m.object.put(util.scratch(), "closed", closed);
            }
            try m.object.put(util.scratch(), "routeStage", .{ .string = "observe" });
            try m.object.put(util.scratch(), "routeAssistEnabled", .{ .bool = false });
            try m.object.put(util.scratch(), "boundedAutoAllowed", .{ .bool = false });
            v = m;
            dirty = true;
        }
        if (util.getStr(v, "routeStage")) |stage| {
            if (!util.eql(stage, "observe") and !util.eql(stage, "assist") and !util.eql(stage, "auto")) {
                try v.object.put(util.scratch(), "routeStage", .{ .string = "observe" });
                dirty = true;
            }
        } else {
            try v.object.put(util.scratch(), "routeStage", .{ .string = "observe" });
            dirty = true;
        }
        if (v.object.getPtr("autoConfirmedAtEpochSeconds") == null) {
            try v.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .null);
            dirty = true;
        } else if (util.get(v, "autoConfirmedAtEpochSeconds")) |x| {
            if (x != .null and !util.isInt(x)) {
                try v.object.put(util.scratch(), "autoConfirmedAtEpochSeconds", .null);
                dirty = true;
            }
        }
        if ((util.getBool(v, "routeAssistEnabled") orelse false) or (util.getBool(v, "boundedAutoAllowed") orelse false)) {
            try v.object.put(util.scratch(), "routeAssistEnabled", .{ .bool = false });
            try v.object.put(util.scratch(), "boundedAutoAllowed", .{ .bool = false });
            dirty = true;
        }
        if (dirty) try self.save(v);
        try self.migrateLegacyClosed(&v);
        return v;
    }

    fn migrateLegacyClosed(self: *RuntimeState, v: *util.Value) !void {
        const legacy = util.get(v.*, "closed") orelse return;
        if (!util.isObj(legacy)) {
            _ = v.object.orderedRemove("closed");
            return;
        }
        var it = legacy.object.iterator();
        while (it.next()) |e| {
            const did = e.key_ptr.*;
            const tomb = e.value_ptr.*;
            if (!util.isObj(tomb)) continue;
            const identity_hash = util.getStr(tomb, "identityHash") orelse return StateError.MigrationError;
            const payload_sha = util.getStr(tomb, "payloadHash") orelse return StateError.MigrationError;
            const closed_at = util.getInt(tomb, "closedAtEpochSeconds") orelse util.nowSeconds();
            self.ledger.put(did, identity_hash, payload_sha, closed_at) catch return StateError.MigrationError;
            const entry = (self.ledger.get(did) catch return StateError.MigrationError) orelse return StateError.MigrationError;
            if (util.getBool(entry, "corrupt") orelse false) return StateError.MigrationError;
            const got_identity = util.getStr(entry, "identityHash") orelse return StateError.MigrationError;
            const got_payload = util.getStr(entry, "payloadHash") orelse return StateError.MigrationError;
            if (!util.eql(got_identity, identity_hash) or !util.eql(got_payload, payload_sha)) return StateError.MigrationError;
        }
        _ = v.object.orderedRemove("closed");
        try self.save(v.*);
    }

    pub fn save(self: *RuntimeState, v: util.Value) !void {
        fs.writeJson(self.alloc, self.path, v, 0o600) catch return StateError.Io;
    }

    pub fn pendingMap(v: *util.Value) *std.json.ObjectMap {
        if (v.* != .object) unreachable;
        const pv = v.object.getPtr("pending").?;
        if (pv.* != .object) unreachable;
        return &pv.object;
    }

    pub fn completedMap(v: *util.Value) *std.json.ObjectMap {
        if (v.* != .object) unreachable;
        const cv = v.object.getPtr("completed").?;
        if (cv.* != .object) unreachable;
        return &cv.object;
    }
};

/// Trim the pending-decision registry: drop entries older than `ttl_seconds`
/// (when enabled) and then the oldest ones until at most `max_entries` remain.
/// Evicted decisions were never resolved, so nothing durable is lost: a later
/// root result/feedback for them is answered "unknown pending decision"
/// exactly like any other never-registered id. Returns the number evicted.
pub fn trimPending(pending: *std.json.ObjectMap, max_entries: usize, ttl_seconds: i64, now: i64) !usize {
    const total = pending.count();
    if (total == 0) return 0;
    const ttl: i64 = if (ttl_seconds > 0) ttl_seconds else std.math.maxInt(i64);
    if (total <= max_entries and ttl == std.math.maxInt(i64)) return 0;
    const alloc = util.scratch();
    const Key = struct {
        id: []const u8,
        registered: i64,
    };
    var keys = std.array_list.Managed(Key).init(alloc);
    var it = pending.iterator();
    while (it.next()) |e| {
        const registered = util.getInt(e.value_ptr.*, "registeredAtEpochSeconds") orelse 0;
        keys.append(.{ .id = e.key_ptr.*, .registered = registered }) catch return 0;
    }
    std.mem.sort(Key, keys.items, {}, struct {
        fn lt(_: void, a: Key, b: Key) bool {
            if (a.registered != b.registered) return a.registered < b.registered;
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.lt);
    var evicted: usize = 0;
    var remaining = total;
    for (keys.items) |k| {
        const expired = ttl != std.math.maxInt(i64) and k.registered < now - ttl;
        if (!expired and remaining <= max_entries) break;
        _ = pending.orderedRemove(k.id);
        remaining -= 1;
        evicted += 1;
    }
    return evicted;
}

pub fn identityObject(alloc: Allocator, capability: []const u8, decision_id: []const u8, generation: i64, created: i64) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putStr(&o, "capability", try alloc.dupe(u8, capability));
    try util.putStr(&o, "decisionId", try alloc.dupe(u8, decision_id));
    try util.putInt(&o, "modelGeneration", generation);
    try util.putInt(&o, "createdAtEpochSeconds", created);
    return o;
}

pub fn valueEqual(alloc: Allocator, a: util.Value, b: util.Value) bool {
    const ca = util.canonicalAlloc(alloc, a) catch return false;
    defer alloc.free(ca);
    const cb = util.canonicalAlloc(alloc, b) catch return false;
    defer alloc.free(cb);
    return util.eql(ca, cb);
}

test "ledger idempotent put" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("tmp") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    var ledger = try ClosedLedger.init(a, root, 0, 0);
    const h = util.digestHex(a, .{ .string = "d1" }) catch unreachable;
    try ledger.putHashed(&h, "ih", "ph", 1, null, null);
    try ledger.putHashed(&h, "ih", "ph", 2, null, null);
    const got = (try ledger.getHash(&h)).?;
    try std.testing.expectEqualStrings("ih", util.getStr(got, "identityHash").?);
    try std.testing.expectError(StateError.LedgerFull, ledger.putHashed(&h, "other", "ph", 1, null, null));
    try std.testing.expectEqual(@as(i64, 1), ledger.count());
}
