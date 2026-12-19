//! Health scan over the root transaction area + audit chain + operation WAL.
const std = @import("std");
const linux = std.os.linux;
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const audit_mod = @import("audit.zig");
const op_mod = @import("operation.zig");

pub const Allocator = std.mem.Allocator;

const TERMINAL = [_][]const u8{ "committed", "rolledBack", "rollbackUnverified", "rejected", "noChange" };

fn isTerminal(name: []const u8) bool {
    for (TERMINAL) |t| if (util.eql(name, t)) return true;
    return false;
}

const TxScan = struct {
    total: i64 = 0,
    incomplete: i64 = 0,
    unsafe: i64 = 0,
    alloc: Allocator,
    states: std.json.ObjectMap,

    fn init(alloc: Allocator) TxScan {
        return .{ .alloc = alloc, .states = .{} };
    }

    fn bump(self: *TxScan, name: []const u8) !void {
        const cur = if (self.states.get(name)) |v| (util.parseI64(v) orelse 0) else 0;
        // ObjectMap does not copy keys. The caller passes a stable arena and
        // `name` may be freed as soon as its state.json document is deinit'd,
        // so own a copy for the lifetime of this scan/result.
        const key = try self.alloc.dupe(u8, name);
        try self.states.put(self.alloc, key, .{ .integer = cur + 1 });
    }

    fn value(self: *TxScan, alloc: Allocator) !util.Value {
        var o = util.objAlloc(alloc);
        try util.putInt(&o, "total", self.total);
        try util.putInt(&o, "incomplete", self.incomplete);
        try util.putInt(&o, "unsafe", self.unsafe);
        var states = util.objAlloc(alloc);
        var it = self.states.iterator();
        while (it.next()) |e| {
            const key = try alloc.dupe(u8, e.key_ptr.*);
            try states.object.put(alloc, key, e.value_ptr.*);
        }
        try util.put(&o, "states", states);
        return o;
    }
};

fn bundleIntegrity(alloc: Allocator, w: []const u8) ?[]const u8 {
    const bpath = std.fmt.allocPrint(alloc, "{s}/commit-bundle.json", .{w}) catch return null;
    if (!fs.isRegularNoFollow(bpath)) return null;
    var parsed = fs.readJson(alloc, bpath) catch return null;
    defer parsed.deinit();
    const data = parsed.value;
    if (!util.isObj(data)) return null;
    var base = util.objAlloc(alloc);
    var it = data.object.iterator();
    while (it.next()) |e| {
        if (util.eql(e.key_ptr.*, "commitSha256")) continue;
        base.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*) catch return null;
    }
    const hex = util.digestHex(alloc, base) catch return null;
    const sup = util.getStr(data, "commitSha256") orelse return null;
    if (!util.eql(&hex, sup)) return null;
    const rpath = std.fmt.allocPrint(alloc, "{s}/result.json", .{w}) catch return null;
    const cpath = std.fmt.allocPrint(alloc, "{s}/receipt.json", .{w}) catch return null;
    if (!fs.isRegularNoFollow(rpath) or !fs.isRegularNoFollow(cpath)) return null;
    const terminal = util.getStr(data, "terminalState") orelse return null;
    // The parsed document dies with `defer parsed.deinit()`; the caller uses
    // this string for state classification, so return an owned copy.
    return alloc.dupe(u8, terminal) catch null;
}

pub fn scanTransactions(alloc: Allocator, root: []const u8, delivery_file: ?[]const u8) !util.Value {
    var scan = TxScan.init(alloc);
    // Missing is genuinely empty; unreadable, non-directory or symlinked is
    // NOT. Treating an I/O or permission failure as an empty scan reported a
    // healthy runtime while root transactions could be unresolved.
    const root_st = fs.statTry(root) catch return error.UnsafePath;
    if (root_st == null) return scan.value(alloc);
    if (!linux.S.ISDIR(root_st.?.mode) or linux.S.ISLNK(root_st.?.mode)) return error.UnsafePath;
    const names = fs.listNamesStrict(alloc, root) catch return error.UnsafePath;
    for (names) |name| {
        // Installer journals/candidate trees are not Apply transactions. They
        // are root-private and have no state.json; counting them as corrupt
        // would force a permanent false recovery state on every fresh install.
        if (std.mem.startsWith(u8, name, ".upgrade-")) continue;
        const w = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, name }) catch continue;
        const entry_st = fs.statTry(w) catch {
            scan.total += 1;
            scan.unsafe += 1;
            continue;
        };
        if (entry_st == null) continue;
        if (linux.S.ISLNK(entry_st.?.mode)) {
            scan.total += 1;
            scan.unsafe += 1;
            continue;
        }
        if (!linux.S.ISDIR(entry_st.?.mode)) continue;
        scan.total += 1;
        const spath = std.fmt.allocPrint(alloc, "{s}/state.json", .{w}) catch {
            scan.unsafe += 1;
            continue;
        };
        var state_name: []const u8 = "";
        if (fs.readJson(alloc, spath)) |parsed| {
            defer parsed.deinit();
            const raw = util.getStr(parsed.value, "state") orelse {
                scan.unsafe += 1;
                continue;
            };
            // Own the state name: parsed.deinit() runs at scope exit before
            // bump/classification below.
            state_name = alloc.dupe(u8, raw) catch {
                scan.unsafe += 1;
                continue;
            };
        } else |_| {
            scan.unsafe += 1;
            continue;
        }
        try scan.bump(state_name);
        if (!isTerminal(state_name)) scan.incomplete += 1;
        if (util.eql(state_name, "committed")) {
            const term = bundleIntegrity(alloc, w);
            if (term == null or !util.eql(term.?, "committed")) {
                scan.unsafe += 1;
            } else if (delivery_file) |df| {
                if (!fs.isRegularNoFollow(df)) scan.unsafe += 1;
            }
        } else if (util.eql(state_name, "rolledBack")) {
            const term = bundleIntegrity(alloc, w);
            if (term == null or !util.eql(term.?, "rolledBack")) {
                scan.unsafe += 1;
            } else if (delivery_file) |df| {
                if (!fs.isRegularNoFollow(df)) scan.unsafe += 1;
            }
        } else if (util.eql(state_name, "rollbackUnverified")) {
            scan.incomplete += 1;
            scan.unsafe += 1;
        }
    }
    return scan.value(alloc);
}

pub fn health(
    alloc: Allocator,
    state_root: []const u8,
    txn_root: []const u8,
    audit: ?*audit_mod.AuditLog,
    ops: ?*op_mod.OperationLog,
    delivery_file: ?[]const u8,
) !util.Value {
    const tx = try scanTransactions(alloc, txn_root, delivery_file);
    var reasons = util.arrAlloc(alloc);
    const incomplete = util.getInt(tx, "incomplete") orelse 0;
    const unsafe = util.getInt(tx, "unsafe") orelse 0;
    if (incomplete != 0 or unsafe != 0) try util.append(&reasons, .{ .string = "incomplete_or_unsafe_root_transaction" });
    if (util.get(tx, "states")) |states| {
        if (util.isObj(states) and states.object.contains("rollbackUnverified"))
            try util.append(&reasons, .{ .string = "rollback_unverified" });
    }
    if (audit) |a| {
        _ = a.verify() catch {
            try util.append(&reasons, .{ .string = "audit_chain_invalid" });
        };
    }
    if (ops) |o| {
        const pending = o.pendingCount(alloc) catch blk: {
            // An unreadable WAL is a failure, not "zero pending operations".
            try util.append(&reasons, .{ .string = "operation_wal_unreadable" });
            break :blk 1;
        };
        if (pending != 0) try util.append(&reasons, .{ .string = "unfinished_operations" });
    }
    _ = state_root;
    const ready = reasons.array.items.len == 0;
    var out = util.objAlloc(alloc);
    try util.putStr(&out, "status", if (ready) "ready" else "recovery-required");
    try util.putBool(&out, "canObserve", true);
    try util.putBool(&out, "canRecommend", ready);
    try util.putBool(&out, "canApply", false);
    try util.put(&out, "reasons", reasons);
    try util.put(&out, "rootTransactions", tx);
    return out;
}
