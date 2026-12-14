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
    recovered: std.ArrayList([]const u8),
    cancelled: std.ArrayList([]const u8),
    unresolved: std.ArrayList(util.Value),
};

fn fault(name: []const u8) !void {
    if (std.posix.getenv(name)) |v| {
        if (util.eql(v, "1")) return OpError.OperationError;
    }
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

    pub fn intents(self: *OperationLog) !std.ArrayList([]const u8) {
        var out = std.ArrayList([]const u8).init(self.alloc);
        const names = fs.listNames(self.alloc, self.root) catch return out;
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

    fn terminalPath(self: *OperationLog, op_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/op-{s}.terminal.json", .{ self.root, op_id });
    }

    fn intentPath(self: *OperationLog, op_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/op-{s}.intent.json", .{ self.root, op_id });
    }

    pub fn pendingCount(self: *OperationLog) i64 {
        const list = self.intents() catch return 0;
        return @intCast(list.items.len);
    }

    fn stateSha(state_path: []const u8) ![64]u8 {
        if (!fs.exists(state_path)) {
            return util.sha256Hex("null");
        }
        return fs.fileSha256(state_path) catch return util.sha256Hex("null");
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
        const pending = try self.intents();
        if (pending.items.len > 0) return OpError.RecoveryRequired;

        const op_id = randomHex(self.alloc) catch return OpError.Io;
        const pre_sha = try stateSha(state_path);
        var loaded: util.Value = undefined;
        if (fs.exists(state_path)) {
            var parsed = fs.readJson(self.alloc, state_path) catch return OpError.OperationError;
            defer parsed.deinit();
            loaded = try util.clone(self.alloc, parsed.value);
        } else {
            loaded = default_state;
        }
        var state = loaded;
        const outcome = callback(ctx, &state) catch return OpError.OperationError;
        if (outcome.idempotent) {
            return .{ .operation_id = null, .result = outcome.result, .audit_event_hash = null };
        }
        const pending_ledger = outcome.pending_ledger orelse util.arrAlloc(self.alloc);
        try self.validateLedgerMutations(pending_ledger);
        const post_sha = try self.dictSha(state);

        var event: ?util.Value = null;
        if (self.audit) |a| {
            const ev = try a.buildEvent(event_type, actor_type, actor_id, event_details, now);
            _ = try a.reserve(ev);
            event = ev;
        }
        var intent = util.objAlloc(self.alloc);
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

        const ipath = try self.intentPath(op_id);
        fs.writeJson(self.alloc, ipath, intent, 0o600) catch return OpError.Io;
        fs.fsyncDir(self.root) catch {};
        try fault(FAULT_INTENT);
        fs.writeJson(self.alloc, state_path, state, 0o600) catch return OpError.Io;
        fs.fsyncDir(fs.dirname(state_path)) catch {};
        try fault(FAULT_STATE);
        try self.healLedger(pending_ledger);
        try fault(FAULT_LEDGER);
        if (event) |ev| {
            if (self.audit) |a| {
                a.commitEvent(ev) catch return OpError.OperationError;
            }
            try fault(FAULT_AUDIT);
        }
        var terminal = util.objAlloc(self.alloc);
        try util.putInt(&terminal, "schemaVersion", 1);
        try util.putStr(&terminal, "operationId", op_id);
        try util.putStr(&terminal, "kind", kind);
        try util.putInt(&terminal, "completedAtEpochSeconds", now);
        fs.writeJson(self.alloc, try self.terminalPath(op_id), terminal, 0o600) catch return OpError.Io;
        fs.fsyncDir(self.root) catch {};
        try fault(FAULT_TERMINAL);
        fs.unlink(ipath);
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

    fn ledgerApplied(self: *OperationLog, mutations: util.Value) bool {
        const ledger = self.ledger orelse return switch (mutations) {
            .array => |a| a.items.len == 0,
            else => true,
        };
        switch (mutations) {
            .array => |arr| {
                for (arr.items) |m| {
                    if (!util.eql(util.getStr(m, "type") orelse "", "putClosedDecision")) return false;
                    const did_hash = util.getStr(m, "decisionIdHash") orelse return false;
                    const entry = (ledger.getHash(did_hash) catch return false) orelse return false;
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
            .recovered = std.ArrayList([]const u8).init(self.alloc),
            .cancelled = std.ArrayList([]const u8).init(self.alloc),
            .unresolved = std.ArrayList(util.Value).init(self.alloc),
        };
        const list = try self.intents();
        for (list.items) |name| {
            self.recoverOne(name, &report) catch {
                try report.unresolved.append(.{ .string = name });
            };
        }
        return report;
    }

    fn recoverOne(self: *OperationLog, intent_name: []const u8, report: *RecoverReport) !void {
        const ipath = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, intent_name });
        var parsed = fs.readJson(self.alloc, ipath) catch return OpError.OperationError;
        defer parsed.deinit();
        const intent = parsed.value;
        const op_id = util.getStr(intent, "operationId") orelse return OpError.OperationError;
        const state_path = util.getStr(intent, "statePath") orelse return OpError.OperationError;
        const pre_sha = util.getStr(intent, "preStateSha256") orelse return OpError.OperationError;
        const post_sha = util.getStr(intent, "postStateSha256") orelse return OpError.OperationError;
        const mutations = util.get(intent, "ledgerMutations") orelse util.arrAlloc(self.alloc);
        const has_ledger = switch (mutations) {
            .array => |a| a.items.len > 0,
            else => false,
        };
        const actual = try stateSha(state_path);
        const event = util.get(intent, "auditEvent");
        var audit_written = false;
        if (event) |ev| {
            if (self.audit) |a| {
                if (util.getStr(ev, "eventHash")) |h| audit_written = a.containsHash(h) catch false;
            }
        }
        const terminal_exists = fs.exists(try self.terminalPath(op_id));
        const ledger_ok = self.ledgerApplied(mutations);

        if (terminal_exists) {
            if (!util.eql(&actual, post_sha)) {
                if (util.get(intent, "postState")) |ps| fs.writeJson(self.alloc, state_path, ps, 0o600) catch {};
            }
            self.healLedger(mutations) catch {};
            if (event) |ev| {
                if (self.audit) |a| if (!audit_written) a.commitEvent(ev) catch {};
            }
            fs.unlink(ipath);
            try report.recovered.append(op_id);
            return;
        }
        if (has_ledger and ledger_ok) {
            if (!util.eql(&actual, post_sha)) {
                if (util.get(intent, "postState")) |ps| fs.writeJson(self.alloc, state_path, ps, 0o600) catch {};
            }
            if (event) |ev| {
                if (self.audit) |a| if (!audit_written) a.commitEvent(ev) catch {};
            }
            try self.finish(op_id, util.getStr(intent, "kind") orelse "unknown");
            try report.recovered.append(op_id);
            return;
        }
        if (has_ledger and util.eql(&actual, post_sha)) {
            self.healLedger(mutations) catch {};
            if (event) |ev| {
                if (self.audit) |a| if (!audit_written) a.commitEvent(ev) catch {};
            }
            try self.finish(op_id, util.getStr(intent, "kind") orelse "unknown");
            try report.recovered.append(op_id);
            return;
        }
        if (util.eql(&actual, post_sha)) {
            if (!audit_written) {
                if (event) |ev| {
                    if (self.audit) |a| a.commitEvent(ev) catch {};
                }
            }
            try self.finish(op_id, util.getStr(intent, "kind") orelse "unknown");
            try report.recovered.append(op_id);
            return;
        }
        if (util.eql(&actual, pre_sha)) {
            if (has_ledger) {
                if (self.audit) |a| {
                    const h = if (event) |ev| util.getStr(ev, "eventHash") else null;
                    _ = a.dismissPending(h) catch {};
                }
                fs.unlink(ipath);
                try report.cancelled.append(op_id);
            } else if (audit_written) {
                if (util.get(intent, "postState")) |ps| fs.writeJson(self.alloc, state_path, ps, 0o600) catch {};
                try self.finish(op_id, util.getStr(intent, "kind") orelse "unknown");
                try report.recovered.append(op_id);
            } else {
                if (self.audit) |a| {
                    const h = if (event) |ev| util.getStr(ev, "eventHash") else null;
                    _ = a.dismissPending(h) catch {};
                }
                fs.unlink(ipath);
                try report.cancelled.append(op_id);
            }
            return;
        }
        try report.unresolved.append(.{ .string = op_id });
    }

    fn finish(self: *OperationLog, op_id: []const u8, kind: []const u8) !void {
        var t = util.objAlloc(self.alloc);
        try util.putInt(&t, "schemaVersion", 1);
        try util.putStr(&t, "operationId", op_id);
        try util.putStr(&t, "kind", kind);
        try util.putInt(&t, "completedAtEpochSeconds", util.nowSeconds());
        fs.writeJson(self.alloc, try self.terminalPath(op_id), t, 0o600) catch return OpError.Io;
        fs.unlink(try self.intentPath(op_id));
    }

    pub fn healthName(self: *OperationLog) []const u8 {
        return if (self.pendingCount() > 0) "recovery-required" else "ready";
    }
};

fn randomHex(alloc: Allocator) ![]const u8 {
    var bytes: [16]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return alloc.dupe(u8, &hex);
}
