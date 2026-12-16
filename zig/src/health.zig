//! Health scan over the root transaction area + audit chain + operation WAL.
const std = @import("std");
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
    states: std.json.ObjectMap,

    fn init(alloc: Allocator) TxScan {
        _ = alloc;
        return .{ .states = .{} };
    }

    fn bump(self: *TxScan, name: []const u8) !void {
        const cur = if (self.states.get(name)) |v| (util.parseI64(v) orelse 0) else 0;
        try self.states.put(util.scratch(), name, .{ .integer = cur + 1 });
    }

    fn value(self: *TxScan, alloc: Allocator) !util.Value {
        var o = util.objAlloc(alloc);
        try util.putInt(&o, "total", self.total);
        try util.putInt(&o, "incomplete", self.incomplete);
        try util.putInt(&o, "unsafe", self.unsafe);
        var states = util.objAlloc(alloc);
        var it = self.states.iterator();
        while (it.next()) |e| try states.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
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
    return util.getStr(data, "terminalState");
}

pub fn scanTransactions(alloc: Allocator, root: []const u8, delivery_file: ?[]const u8) !util.Value {
    var scan = TxScan.init(alloc);
    if (!fs.exists(root)) return scan.value(alloc);
    if (!fs.isDirNoFollow(root)) return scan.value(alloc);
    const names = fs.listNames(alloc, root) catch return scan.value(alloc);
    for (names) |name| {
        // Dot-prefixed entries are the installer's own staging area
        // (`.upgrade-*`), not committed root transactions: the installer keeps
        // it here while it replaces files, so scanning it would report a
        // healthy install as "recovery required". Real transaction work dirs
        // are sha256 hex names and never start with a dot.
        if (name.len > 0 and name[0] == '.') continue;
        const w = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, name }) catch continue;
        if (!fs.isDirNoFollow(w)) continue;
        scan.total += 1;
        if (fs.isSymlink(w)) {
            scan.unsafe += 1;
            continue;
        }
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
            state_name = raw;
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
