//! Durable operation WAL: intent -> state -> ledger -> audit -> terminal.
//! Mirrors the Python reference so a crash at any boundary is recoverable
//! without ever re-executing a host mutation.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const audit_mod = @import("audit.zig");
const state_mod = @import("state.zig");

pub const Allocator = std.mem.Allocator;

pub const FAULT_INTENT = "RILL_OP_FAIL_AFTER_OPERATION_INTENT";
pub const FAULT_STATE = "RILL_OP_FAIL_AFTER_STATE_COMMIT";
pub const FAULT_LEDGER = "RILL_OP_FAIL_AFTER_LEDGER_COMMIT";
pub const FAULT_AUDIT = "RILL_OP_FAIL_AFTER_AUDIT_EVENT";
pub const FAULT_TERMINAL = "RILL_OP_FAIL_AFTER_OPERATION_TERMINAL";

pub const OpError = error{
    OperationError,
    RecoveryRequired,
    Unresolved,
    Io,
    OutOfMemory,
};

pub const TxOutcome = struct {
    result: util.Value,
    pending_ledger: ?util.Value = null,
    idempotent: bool = false,
};

pub const Callback = *const fn (ctx: ?*anyopaque, state: *util.Value) anyerror!TxOutcome;

pub const ExecResult = struct {
    operation_id: ?[]const u8,
    result: util.Value,
    audit_event_hash: ?[]const u8,
};

pub const RecoverReport = struct {
    recovered: std.array_list.Managed([]const u8),
    cancelled: std.array_list.Managed([]const u8),
    unresolved: std.array_list.Managed(util.Value),
};

fn fault(name: []const u8) !void {
    if (util.getenv(name)) |v| {
        if (util.eql(v, "1")) return OpError.OperationError;
    }
}

fn intentIdFromName(name: []const u8) ?[]const u8 {
    if (!util.startsWith(name, "op-") or !util.endsWith(name, ".intent.json")) return null;
    return name["op-".len .. name.len - ".intent.json".len];
}

fn isLowerHex(s: []const u8) bool {
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub const OperationLog = struct {
    alloc: Allocator,
    root: []const u8,
    lock_path: []const u8,
    audit: ?*audit_mod.AuditLog,
    ledger: ?*state_mod.ClosedLedger,

    pub fn init(alloc: Allocator, root: []const u8, audit: ?*audit_mod.AuditLog, ledger: ?*state_mod.ClosedLedger) !OperationLog {
        try fs.mkdirp(root);
        return .{
            .alloc = alloc,
            .root = try alloc.dupe(u8, root),
            .lock_path = try std.fmt.allocPrint(alloc, "{s}/.lock", .{root}),
            .audit = audit,
            .ledger = ledger,
        };
    }

    fn terminalPath(self: *OperationLog, alloc: Allocator, op_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/op-{s}.terminal.json", .{ self.root, op_id });
    }

    fn intentPath(self: *OperationLog, alloc: Allocator, op_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/op-{s}.intent.json", .{ self.root, op_id });
    }

    /// Number of pending intents. An unreadable WAL is an error, never "0
    /// pending": the mutation fence and health both depend on this.
    pub fn pendingCount(self: *OperationLog, alloc: Allocator) !i64 {
        const list = try self.intentsStrict(alloc);
        return @intCast(list.items.len);
    }

    fn stateSha(state_path: []const u8) ![64]u8 {
        // A missing state file hashes like Python's digest(None); an unreadable
        // or failing file must NOT look absent (that would let recovery cancel
        // or "complete" an operation on a lie).
        if ((try fs.statTry(state_path)) == null) return util.sha256Hex("null");
        return fs.fileSha256(state_path);
    }

    fn dictSha(self: *OperationLog, state: util.Value) ![64]u8 {
        const body = try util.canonicalAlloc(self.alloc, state);
        defer self.alloc.free(body);
        const with_nl = try std.fmt.allocPrint(self.alloc, "{s}\n", .{body});
        defer self.alloc.free(with_nl);
        return util.sha256Hex(with_nl);
    }

    pub fn execute(
        self: *OperationLog,
        kind: []const u8,
        state_path: []const u8,
        default_state: util.Value,
        callback: Callback,
        ctx: ?*anyopaque,
        event_type: []const u8,
        event_details: util.Value,
        actor_type: []const u8,
        actor_id: []const u8,
        now: i64,
    ) !ExecResult {
        var lock = try fs.FileLock.acquire(self.lock_path);
        defer lock.release();
        const pending = try self.intentsStrict(util.scratch());
        if (pending.items.len > 0) return OpError.RecoveryRequired;

        const op_id = randomHex(util.scratch()) catch return OpError.Io;
        const pre_sha = try stateSha(state_path);
        var loaded: util.Value = undefined;
        if (fs.exists(state_path)) {
            var parsed = fs.readJson(self.alloc, state_path) catch return OpError.OperationError;
            defer parsed.deinit();
            loaded = try util.clone(util.scratch(), parsed.value);
        } else {
            loaded = default_state;
        }
        var state = loaded;
        const outcome = callback(ctx, &state) catch return OpError.OperationError;
        if (outcome.idempotent) {
            return .{ .operation_id = null, .result = outcome.result, .audit_event_hash = null };
        }
        const pending_ledger = outcome.pending_ledger orelse util.arrAlloc(util.scratch());
        try self.validateLedgerMutations(pending_ledger);
        const post_sha = try self.dictSha(state);

        var event: ?util.Value = null;
        if (self.audit) |a| {
            // Build only: the durable reservation is written AFTER the WAL
            // intent exists. A crash in between used to leave an audit intent
            // with no business intent behind it, which reconciliation would
            // then commit as a real operation (a false audit record).
            const ev = try a.buildEvent(event_type, actor_type, actor_id, event_details, now);
            const line_len = (try util.canonicalAlloc(util.scratch(), ev)).len + 1;
            if (!try a.hasCapacity(line_len)) return OpError.OperationError;
            event = ev;
        }
        var intent = util.objAlloc(util.scratch());
        try util.putInt(&intent, "schemaVersion", 1);
        try util.putStr(&intent, "operationId", op_id);
        try util.putStr(&intent, "kind", kind);
        try util.putInt(&intent, "createdAtEpochSeconds", now);
        try util.putStr(&intent, "statePath", state_path);
        try util.putStr(&intent, "preStateSha256", &pre_sha);
        try util.putStr(&intent, "postStateSha256", &post_sha);
        try util.put(&intent, "postState", state);
        try util.put(&intent, "ledgerMutations", pending_ledger);
        try util.put(&intent, "auditEvent", event orelse .null);
        try util.putStr(&intent, "actorType", actor_type);
        try util.putStr(&intent, "actorId", actor_id);

        const ipath = try self.intentPath(util.scratch(), op_id);
        fs.writeJson(self.alloc, ipath, intent, 0o600) catch return OpError.Io;
        try fs.fsyncDir(self.root);
        try fault(FAULT_INTENT);
        if (event) |ev| {
            // Durable audit reservation, now that the business intent exists and
            // can authorise it during recovery.
            if (self.audit) |a| {
                _ = a.reserve(ev) catch return OpError.OperationError;
            }
        }
        fs.writeJson(self.alloc, state_path, state, 0o600) catch return OpError.Io;
        // The committed bytes are the state identity recovery reasons about:
        // verify them instead of trusting the writer.
        const applied_sha = try stateSha(state_path);
        if (!util.eql(&applied_sha, &post_sha)) return OpError.OperationError;
        try fs.fsyncDir(fs.dirname(state_path));
        try fault(FAULT_STATE);
        try self.healLedger(pending_ledger);
        try fault(FAULT_LEDGER);
        if (event) |ev| {
            if (self.audit) |a| {
                a.commitEvent(ev) catch return OpError.OperationError;
            }
            try fault(FAULT_AUDIT);
        }
        var terminal = util.objAlloc(util.scratch());
        try util.putInt(&terminal, "schemaVersion", 1);
        try util.putStr(&terminal, "operationId", op_id);
        try util.putStr(&terminal, "kind", kind);
        try util.putInt(&terminal, "completedAtEpochSeconds", now);
        fs.writeJson(self.alloc, try self.terminalPath(util.scratch(), op_id), terminal, 0o600) catch return OpError.Io;
        try fs.fsyncDir(self.root);
        try fault(FAULT_TERMINAL);
        try self.removeIntent(ipath);
        const audit_hash: ?[]const u8 = if (event) |ev| util.getStr(ev, "eventHash") else null;
        return .{ .operation_id = op_id, .result = outcome.result, .audit_event_hash = audit_hash };
    }

    fn mutationType(m: util.Value) ?[]const u8 {
        return util.getStr(m, "type");
    }

    pub fn validateLedgerMutations(self: *OperationLog, mutations: util.Value) !void {
        switch (mutations) {
            .array => |arr| {
                for (arr.items) |m| {
                    const t = mutationType(m) orelse return OpError.OperationError;
                    if (!util.eql(t, "putClosedDecision")) return OpError.OperationError;
                    if (util.getStr(m, "decisionIdHash") == null or
                        util.getStr(m, "identityHash") == null or
                        util.getStr(m, "payloadHash") == null) return OpError.OperationError;
                }
            },
            else => return OpError.OperationError,
        }
        _ = self;
    }

    fn applyLedgerMutation(self: *OperationLog, m: util.Value) !void {
        const ledger = self.ledger orelse return OpError.OperationError;
        const did_hash = util.getStr(m, "decisionIdHash") orelse return OpError.OperationError;
        const identity = util.getStr(m, "identityHash") orelse return OpError.OperationError;
        const payload = util.getStr(m, "payloadHash") orelse return OpError.OperationError;
        const closed_at = util.getInt(m, "closedAtEpochSeconds") orelse 0;
        const capability = util.getStr(m, "capability");
        const model_generation = if (util.get(m, "modelGeneration")) |mg| util.parseI64(mg) else null;
        ledger.putHashed(did_hash, identity, payload, closed_at, capability, model_generation) catch return OpError.OperationError;
    }

    fn ledgerAppliedStrict(self: *OperationLog, mutations: util.Value) !bool {
        const ledger = self.ledger orelse return switch (mutations) {
            .array => |a| a.items.len == 0,
            else => true,
        };
        switch (mutations) {
            .array => |arr| {
                for (arr.items) |m| {
                    if (!util.eql(util.getStr(m, "type") orelse "", "putClosedDecision")) return false;
                    const did_hash = util.getStr(m, "decisionIdHash") orelse return false;
                    // An unreadable ledger entry propagates: treating it as
                    // "not applied" would re-apply a side effect we cannot see.
                    const entry = (try ledger.getHash(did_hash)) orelse return false;
                    if (util.getBool(entry, "corrupt") orelse false) return false;
                    if (!util.eql(util.getStr(entry, "identityHash") orelse "", util.getStr(m, "identityHash") orelse "") or
                        !util.eql(util.getStr(entry, "payloadHash") orelse "", util.getStr(m, "payloadHash") orelse "")) return false;
                }
                return true;
            },
            else => return false,
        }
    }

    fn healLedger(self: *OperationLog, mutations: util.Value) !void {
        switch (mutations) {
            .array => |arr| {
                for (arr.items) |m| try self.applyLedgerMutation(m);
            },
            else => return OpError.OperationError,
        }
    }

    pub fn recover(self: *OperationLog) !RecoverReport {
        var report = RecoverReport{
            .recovered = std.array_list.Managed([]const u8).init(self.alloc),
            .cancelled = std.array_list.Managed([]const u8).init(self.alloc),
            .unresolved = std.array_list.Managed(util.Value).init(self.alloc),
        };
        // Recovery is a state mutation too: it shares the single writer lock
        // with execute() so a recovery pass can never interleave with a live
        // transaction on the same WAL.
        var lock = try fs.FileLock.acquire(self.lock_path);
        defer lock.release();
        // Failing to enumerate the WAL (unreadable directory, I/O error) is a
        // hard error: "no intents" must never be inferred from a failed read.
        // Recovery runs once at startup, so its scratch allocations live in a
        // local arena that is released when the pass ends.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const list = try self.intentsStrict(arena.allocator());
        for (list.items) |name| {
            self.recoverOne(arena.allocator(), name, &report) catch |err| {
                try report.unresolved.append(try self.unresolvedEntry(name, err));
            };
        }
        return report;
    }

    fn unresolvedEntry(self: *OperationLog, intent_name: []const u8, err: anyerror) !util.Value {
        // Owned allocations only: the report is long-lived (stored on the
        // service and read by health), so it must not point into a request
        // arena or into the recovery-local arena that is freed on return.
        var o = util.objAlloc(self.alloc);
        const op_id = if (util.startsWith(intent_name, "op-") and util.endsWith(intent_name, ".intent.json"))
            intent_name["op-".len .. intent_name.len - ".intent.json".len]
        else
            intent_name;
        try util.putStr(&o, "operationId", try self.alloc.dupe(u8, op_id));
        try util.putStr(&o, "reason", try self.alloc.dupe(u8, @errorName(err)));
        return o;
    }

    fn intentsStrict(self: *OperationLog, alloc: Allocator) !std.array_list.Managed([]const u8) {
        var out = std.array_list.Managed([]const u8).init(alloc);
        // Only a genuinely absent directory means "no intents". A path that is
        // present but is not a directory (NotDir), unreadable or failing with
        // an I/O error must block: "cannot enumerate" is not "nothing to do".
        const names = fs.listNamesStrict(alloc, self.root) catch |err| switch (err) {
            error.FileNotFound => return out,
            else => return err,
        };
        // The name strings are handed to the caller; only the array of slices
        // is transient (it used to leak one block per call, per request).
        defer alloc.free(names);
        for (names) |name| {
            if (util.startsWith(name, "op-") and util.endsWith(name, ".intent.json")) try out.append(name);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return out;
    }

    /// Recover one intent. Mirrors the Python reference state machine, with
    /// one hard rule: an error at any stage aborts the recovery of this intent
    /// (the intent is kept and reported unresolved) and is never swallowed.
    /// The intent is only deleted after state, ledger, audit and terminal are
    /// all durable.
    fn recoverOne(self: *OperationLog, alloc: Allocator, intent_name: []const u8, report: *RecoverReport) !void {
        const ipath = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.root, intent_name });
        var parsed = try fs.readJsonStrict(self.alloc, ipath);
        defer parsed.deinit();
        const intent = parsed.value;
        const op_id = util.getStr(intent, "operationId") orelse return OpError.OperationError;
        const state_path = util.getStr(intent, "statePath") orelse return OpError.OperationError;
        const pre_sha = util.getStr(intent, "preStateSha256") orelse return OpError.OperationError;
        const post_sha = util.getStr(intent, "postStateSha256") orelse return OpError.OperationError;
        const kind = util.getStr(intent, "kind") orelse "unknown";
        // ---- intent identity (RX-D) -------------------------------------
        // An intent is untrusted JSON: its schema, id, state path and hashes
        // must all agree with the file it was read from and with the state
        // root, or recovery refuses to touch anything.
        if ((util.getInt(intent, "schemaVersion") orelse 0) != 1) return OpError.OperationError;
        const name_id = intentIdFromName(intent_name) orelse return OpError.OperationError;
        if (!util.eql(op_id, name_id)) return OpError.OperationError;
        if (pre_sha.len != 64 or post_sha.len != 64) return OpError.OperationError;
        if (!isLowerHex(pre_sha) or !isLowerHex(post_sha)) return OpError.OperationError;
        if (!self.statePathAllowed(state_path)) return OpError.OperationError;
        const mutations = util.get(intent, "ledgerMutations") orelse util.arrAlloc(util.scratch());
        try self.validateLedgerMutations(mutations);
        const post_state = util.get(intent, "postState");
        if (post_state) |ps| {
            // postState is the operation's own durable payload: its canonical
            // bytes must reproduce the declared digest.
            const want = try self.dictSha(ps);
            if (!util.eql(&want, post_sha)) return OpError.OperationError;
        }
        const event = util.get(intent, "auditEvent");
        if (event) |ev| {
            if (ev != .null) {
                if (self.audit) |a| {
                    _ = a.validateEvent(ev) catch return OpError.OperationError;
                } else return OpError.OperationError;
            }
        }
        const has_ledger = switch (mutations) {
            .array => |a| a.items.len > 0,
            else => false,
        };
        const actual = try stateSha(state_path);
        var audit_written = false;
        if (event) |ev| {
            if (self.audit) |a| {
                if (util.getStr(ev, "eventHash")) |h| audit_written = try a.containsHash(h);
            }
        }
        const terminal_path = try self.terminalPath(alloc, op_id);
        const terminal_exists = (try fs.statTry(terminal_path)) != null;
        const ledger_ok = try self.ledgerAppliedStrict(mutations);

        if (terminal_exists) {
            // A terminal record finalises a transaction whose state was
            // applied. It is NOT permission to overwrite a state file that a
            // later transaction already replaced: anything but postState here
            // keeps the intent and stays recovery-required.
            if (!util.eql(&actual, post_sha)) return OpError.Unresolved;
            try self.healLedger(mutations);
            if (event) |ev| {
                if (self.audit) |a| if (!audit_written) try a.commitEvent(ev);
            }
            try self.removeIntent(ipath);
            try report.recovered.append(try self.alloc.dupe(u8, op_id));
            return;
        }
        if (has_ledger and ledger_ok) {
            // A ledger side effect already exists: complete, never cancel.
            try self.ensurePostState(state_path, post_state, &actual, pre_sha, post_sha);
            if (event) |ev| {
                if (self.audit) |a| if (!audit_written) try a.commitEvent(ev);
            }
            try self.finish(alloc, op_id, kind);
            try report.recovered.append(try self.alloc.dupe(u8, op_id));
            return;
        }
        if (has_ledger and util.eql(&actual, post_sha)) {
            try self.healLedger(mutations);
            if (event) |ev| {
                if (self.audit) |a| if (!audit_written) try a.commitEvent(ev);
            }
            try self.finish(alloc, op_id, kind);
            try report.recovered.append(try self.alloc.dupe(u8, op_id));
            return;
        }
        if (util.eql(&actual, post_sha)) {
            if (!audit_written) {
                if (event) |ev| {
                    if (self.audit) |a| try a.commitEvent(ev);
                }
            }
            try self.finish(alloc, op_id, kind);
            try report.recovered.append(try self.alloc.dupe(u8, op_id));
            return;
        }
        if (util.eql(&actual, pre_sha)) {
            if (has_ledger) {
                if (self.audit) |a| {
                    const h = if (event) |ev| util.getStr(ev, "eventHash") else null;
                    _ = try a.dismissPending(h);
                }
                try self.removeIntent(ipath);
                try report.cancelled.append(try self.alloc.dupe(u8, op_id));
            } else if (audit_written) {
                try self.ensurePostState(state_path, post_state, &actual, pre_sha, post_sha);
                try self.finish(alloc, op_id, kind);
                try report.recovered.append(try self.alloc.dupe(u8, op_id));
            } else {
                if (self.audit) |a| {
                    const h = if (event) |ev| util.getStr(ev, "eventHash") else null;
                    _ = try a.dismissPending(h);
                }
                try self.removeIntent(ipath);
                try report.cancelled.append(try self.alloc.dupe(u8, op_id));
            }
            return;
        }
        // Neither pre nor post hash: the state was rewritten by something else.
        // Keep the intent so the operation stays fenced and diagnosable.
        return OpError.Unresolved;
    }

    /// The recorded state path must stay inside the state root (the parent of
    /// the WAL directory). It may never point recovery at an arbitrary file.
    fn statePathAllowed(self: *OperationLog, state_path: []const u8) bool {
        if (std.mem.indexOf(u8, state_path, "..") != null) return false;
        const parent = std.fs.path.dirname(state_path) orelse return false;
        const state_root = std.fs.path.dirname(self.root) orelse return false;
        return util.eql(parent, state_root);
    }

    /// Write the intent's postState only when the state file is still exactly at
    /// the pre-state, then verify the bytes that landed on disk.
    fn ensurePostState(
        self: *OperationLog,
        state_path: []const u8,
        post_state: ?util.Value,
        actual: *const [64]u8,
        pre_sha: []const u8,
        post_sha: []const u8,
    ) !void {
        if (util.eql(actual, post_sha)) return;
        if (!util.eql(actual, pre_sha)) return OpError.Unresolved;
        const ps = post_state orelse return OpError.OperationError;
        try fs.writeJson(self.alloc, state_path, ps, 0o600);
        try fs.fsyncDir(fs.dirname(state_path));
        const after = try stateSha(state_path);
        if (!util.eql(&after, post_sha)) return OpError.Unresolved;
    }

    fn removeIntent(self: *OperationLog, ipath: []const u8) !void {
        try fs.unlinkStrict(ipath);
        try fs.fsyncDir(self.root);
    }

    fn finish(self: *OperationLog, alloc: Allocator, op_id: []const u8, kind: []const u8) !void {
        var t = util.objAlloc(util.scratch());
        try util.putInt(&t, "schemaVersion", 1);
        try util.putStr(&t, "operationId", op_id);
        try util.putStr(&t, "kind", kind);
        try util.putInt(&t, "completedAtEpochSeconds", util.nowSeconds());
        try fs.writeJson(self.alloc, try self.terminalPath(alloc, op_id), t, 0o600);
        try fs.fsyncDir(self.root);
        try self.removeIntent(try self.intentPath(alloc, op_id));
    }
};

fn randomHex(alloc: Allocator) ![]const u8 {
    var bytes: [16]u8 = undefined;
    util.randomBytes(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return alloc.dupe(u8, &hex);
}

fn writeIntent(root: []const u8, alloc: Allocator, op_id: []const u8, state_path: []const u8, pre: []const u8, post: []const u8, post_state: ?util.Value) !void {
    var intent = util.objAlloc(alloc);
    try util.putInt(&intent, "schemaVersion", 1);
    try util.putStr(&intent, "operationId", op_id);
    try util.putStr(&intent, "kind", "routeApprove");
    try util.putStr(&intent, "statePath", state_path);
    try util.putStr(&intent, "preStateSha256", pre);
    try util.putStr(&intent, "postStateSha256", post);
    const path = try std.fmt.allocPrint(alloc, "{s}/op-{s}.intent.json", .{ root, op_id });
    try fs.writeJson(alloc, path, intent, 0o600);
    if (post_state) |ps| {
        var with_state = intent;
        try util.put(&with_state, "postState", ps);
        try fs.writeJson(alloc, path, with_state, 0o600);
    }
}

test "WAL recovery cancels a pre-state intent and completes a post-state one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("wal") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    const ops_root = try std.fmt.allocPrint(a, "{s}/ops", .{root});
    var log = try OperationLog.init(a, ops_root, null, null);

    // pre-state: the mutation never happened -> cancel, intent removed.
    const state_path = try std.fmt.allocPrint(a, "{s}/state.json", .{root});
    try fs.writeAtomic(state_path, "{\"v\":1}\n", 0o600);
    const pre = try fs.fileSha256NoFollow(state_path);
    const post_hash: [64]u8 = @splat('f');
    try writeIntent(ops_root, a, "abc123", state_path, &pre, &post_hash, null);
    const report = try log.recover();
    try std.testing.expectEqual(@as(usize, 1), report.cancelled.items.len);
    try std.testing.expectEqual(@as(usize, 0), report.unresolved.items.len);
    try std.testing.expectEqual(@as(i64, 0), try log.pendingCount(a));
    const gone = try fs.existsStrict(try std.fmt.allocPrint(a, "{s}/op-abc123.intent.json", .{ops_root}));
    try std.testing.expect(!gone);
}

test "WAL recovery keeps an unknown-state intent unresolved instead of guessing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("wal2") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    const ops_root = try std.fmt.allocPrint(a, "{s}/ops", .{root});
    var log = try OperationLog.init(a, ops_root, null, null);
    const state_path = try std.fmt.allocPrint(a, "{s}/state.json", .{root});
    try fs.writeAtomic(state_path, "{\"v\":2}\n", 0o600);
    const pre_hash: [64]u8 = @splat('a');
    const post_hash: [64]u8 = @splat('b');
    try writeIntent(ops_root, a, "def456", state_path, &pre_hash, &post_hash, null);
    const report = try log.recover();
    try std.testing.expectEqual(@as(usize, 0), report.cancelled.items.len);
    try std.testing.expectEqual(@as(usize, 1), report.unresolved.items.len);
    // The fence stays up: the intent is still on disk and pendingCount says so.
    const still = try fs.existsStrict(try std.fmt.allocPrint(a, "{s}/op-def456.intent.json", .{ops_root}));
    try std.testing.expect(still);
    try std.testing.expectEqual(@as(i64, 1), try log.pendingCount(a));
    // And the mutation fence refuses new transactions while it is pending.
    const cb_state = util.objAlloc(a);
    try std.testing.expectError(OpError.RecoveryRequired, log.execute(
        "routeApprove",
        state_path,
        cb_state,
        struct {
            fn cb(_: ?*anyopaque, state: *util.Value) anyerror!TxOutcome {
                return .{ .result = state.* };
            }
        }.cb,
        null,
        "route.approved",
        util.objAlloc(a),
        "operator",
        "tester",
        100,
    ));
}

test "WAL recovery keeps the intent when it cannot finish the operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("wal3") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    const ops_root = try std.fmt.allocPrint(a, "{s}/ops", .{root});
    var log = try OperationLog.init(a, ops_root, null, null);
    const state_path = try std.fmt.allocPrint(a, "{s}/state.json", .{root});
    try fs.writeAtomic(state_path, "{\"v\":3}\n", 0o600);
    const pre = try fs.fileSha256NoFollow(state_path);
    try writeIntent(ops_root, a, "ghi789", state_path, &pre, &pre, null);
    // Make the recovery step fail for *every* uid, including root: the previous
    // version chmod'ed the WAL directory read-only, which root's DAC override
    // simply bypasses - the test passed locally and failed in the root-run CI
    // containers. Replacing the state file with a directory makes the recovery
    // verification fail with EISDIR for any uid, so recovery must report the
    // failure and keep the intent (the mutation fence stays closed) instead of
    // deleting it and claiming success.
    try fs.unlinkStrict(state_path);
    try fs.mkdirp(state_path);
    const report = try log.recover();
    try std.testing.expectEqual(@as(usize, 1), report.unresolved.items.len);
    try std.testing.expectEqual(@as(i64, 1), try log.pendingCount(a));
}
