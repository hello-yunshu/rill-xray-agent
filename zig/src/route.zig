//! Route contract helpers, deterministic analyzer/planner and bounded
//! secret-free route history.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const payload = @import("payload.zig");

pub const Allocator = std.mem.Allocator;

pub const MANAGED_PREFIX = "rill-managed-";
pub const ALLOWED_OPS = [_][]const u8{
    "routingRule.insert", "routingRule.removeManaged", "routingRule.replaceManaged", "routingRule.moveManaged",
};
pub const AUTO_ROUTE_OPS = [_][]const u8{ "routingRule.insert", "routingRule.replaceManaged" };
pub const SELECTOR_TYPES = [_][]const u8{ "domain", "ip", "network", "port", "protocol", "source" };
pub const RECOMMENDATION_TYPES = [_][]const u8{
    "managed-route-intent-restore", "managed-rule-shadowed", "unreachable-rule",
    "managed-route-added",          "stale-topology",        "no-recommendation",
};

pub fn in(arr: []const []const u8, v: []const u8) bool {
    for (arr) |x| if (util.eql(x, v)) return true;
    return false;
}

pub fn managedRuleIdValid(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn managedTag(alloc: Allocator, managed_rule_id: []const u8) ![]u8 {
    const hex = util.sha256Hex(managed_rule_id);
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ MANAGED_PREFIX, hex[0..12] });
}

pub fn managedIdDigest(alloc: Allocator, managed_rule_id: []const u8) ![64]u8 {
    const tag = try managedTag(alloc, managed_rule_id);
    var o = util.objAlloc(alloc);
    try util.putStr(&o, "managedTag", tag);
    return util.digestHex(alloc, o);
}

/// route_topology.selector_value_digest
pub fn selectorValueDigest(alloc: Allocator, field: []const u8, value: util.Value) ![64]u8 {
    var material: []const u8 = undefined;
    switch (value) {
        .array => |arr| {
            var parts = std.array_list.Managed([]const u8).init(alloc);
            for (arr.items) |item| try parts.append(try util.pyJsonDumps(alloc, item));
            std.mem.sort([]const u8, parts.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            var joined = std.array_list.Managed(u8).init(alloc);
            for (parts.items, 0..) |p, idx| {
                if (idx != 0) try joined.append(';');
                try joined.appendSlice(p);
            }
            material = try joined.toOwnedSlice();
        },
        else => material = try util.pyStrAlloc(alloc, value),
    }
    var o = util.objAlloc(alloc);
    try util.putStr(&o, "field", field);
    try util.putStr(&o, "value", material);
    return util.digestHex(alloc, o);
}

fn ruleAt(rules: util.Value, index: i64) ?util.Value {
    if (!util.isArr(rules)) return null;
    if (index < 0 or index >= rules.array.items.len) return null;
    const r = rules.array.items[@intCast(index)];
    return if (util.isObj(r)) r else null;
}

fn ruleSelectorType(rule: util.Value) ?[]const u8 {
    if (!util.isObj(rule)) return null;
    if (util.get(rule, "selectorTypes")) |st| {
        if (util.isArr(st) and st.array.items.len > 0) {
            if (st.array.items[0] == .string) return st.array.items[0].string;
        }
    }
    return null;
}

const RISK_RANK = [_]struct { name: []const u8, rank: i64 }{
    .{ .name = "low", .rank = 0 }, .{ .name = "medium", .rank = 1 }, .{ .name = "high", .rank = 2 },
};

fn riskRank(risk: []const u8) i64 {
    for (RISK_RANK) |r| if (util.eql(r.name, risk)) return r.rank;
    return 2;
}

pub fn opRisk(op: util.Value, rules: util.Value) []const u8 {
    if (!util.isObj(op)) return "high";
    const opname = util.getStr(op, "op") orelse return "high";
    const params = util.get(op, "params") orelse util.Value{ .object = .{} };
    const count: i64 = if (util.isArr(rules)) @intCast(rules.array.items.len) else 0;
    if (util.eql(opname, "routingRule.insert")) {
        const pos = util.getInt(params, "position") orelse return "high";
        if (pos >= 0 and pos <= count) return if (pos == count) "low" else "medium";
        return "high";
    }
    if (util.eql(opname, "routingRule.removeManaged")) return "low";
    if (util.eql(opname, "routingRule.replaceManaged")) {
        const idx = util.getInt(params, "ruleIndex") orelse return "medium";
        const current = ruleAt(rules, idx) orelse return "medium";
        const cur_type = ruleSelectorType(current);
        const want = util.getStr(params, "selectorType") orelse return "medium";
        if (cur_type != null and util.eql(cur_type.?, want)) return "low";
        return "medium";
    }
    if (util.eql(opname, "routingRule.moveManaged")) {
        const from = util.getInt(params, "fromIndex") orelse return "high";
        const to = util.getInt(params, "toIndex") orelse return "high";
        if (from < 0 or from >= count) return "high";
        if (to < 0 or to > count) return "high";
        return "low";
    }
    return "high";
}

pub fn overallRisk(ops: util.Value, rules: util.Value) []const u8 {
    if (!util.isArr(ops) or ops.array.items.len == 0) return "low";
    var worst: []const u8 = "low";
    for (ops.array.items) |op| {
        const r = opRisk(op, rules);
        if (riskRank(r) > riskRank(worst)) worst = r;
    }
    return worst;
}

// ------------------------------------------------------------------ analyzer

pub fn analyze(alloc: Allocator, topology: util.Value, now: i64) !util.Value {
    if (!util.isObj(topology) or util.get(topology, "rules") == null) return error.InvalidTopology;
    const rules = util.get(topology, "rules").?;
    const rule_items = if (util.isArr(rules)) rules.array.items else &[_]util.Value{};
    const generation = util.getInt(topology, "configurationGeneration") orelse
        util.getInt(topology, "configGeneration") orelse 0;
    const source_sha = blk: {
        if (util.getStr(topology, "wholeConfigSha256")) |x| {
            if (x.len > 0) break :blk x;
        }
        break :blk util.getStr(topology, "wholeConfigSafeDigest") orelse "";
    };
    var managed_indexes = util.arrAlloc(alloc);
    for (rule_items) |r| {
        if (util.getBool(r, "isManaged") orelse false) {
            try util.append(&managed_indexes, .{ .integer = util.getInt(r, "ruleIndex") orelse 0 });
        }
    }
    var ordered = util.arrAlloc(alloc);
    for (rule_items) |r| try util.append(&ordered, util.get(r, "predicateDigest") orelse .null);
    var semantics = util.objAlloc(alloc);
    try util.put(&semantics, "orderedPredicates", ordered);
    try util.putInt(&semantics, "ruleCount", @intCast(rule_items.len));
    try util.put(&semantics, "managedIndexes", managed_indexes);

    const intent_rules = blk: {
        if (util.get(topology, "managedRouteIntent")) |intent| {
            if (util.get(intent, "managedRules")) |mr| {
                if (util.isArr(mr)) break :blk mr;
            }
        }
        break :blk util.arrAlloc(alloc);
    };
    if (intent_rules.array.items.len > 0) {
        const entries = try intentRestore(alloc, rule_items, intent_rules);
        if (entries.len > 0) {
            var kinds = std.array_list.Managed([]const u8).init(alloc);
            var kind_arr = util.arrAlloc(alloc);
            for (entries) |e| {
                const k = util.getStr(e, "kind") orelse continue;
                try kinds.append(k);
            }
            std.mem.sort([]const u8, kinds.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            var last: ?[]const u8 = null;
            for (kinds.items) |k| {
                if (last) |l| if (util.eql(l, k)) continue;
                try util.append(&kind_arr, .{ .string = k });
                last = k;
            }
            var ops_sem = util.objAlloc(alloc);
            try util.put(&ops_sem, "intentKinds", kind_arr);
            var reason = std.array_list.Managed(u8).init(alloc);
            try reason.appendSlice("managed-route-intent-restore:");
            for (kinds.items, 0..) |k, idx| {
                if (idx != 0) try reason.append(',');
                try reason.appendSlice(k);
            }
            var extra_intent = util.arrAlloc(alloc);
            for (entries) |e| try util.append(&extra_intent, e);
            return recommendation(alloc, topology, semantics, generation, source_sha, now, "managed-route-intent-restore", "low", try reason.toOwnedSlice(), ops_sem, "intent", extra_intent);
        }
    }
    // Shadowing analysis.
    var seen = std.StringHashMap(i64).init(alloc);
    var shadowed = std.AutoHashMap(i64, i64).init(alloc);
    var order = std.array_list.Managed(i64).init(alloc);
    for (rule_items) |r| {
        const idx = util.getInt(r, "ruleIndex") orelse 0;
        var pred = util.objAlloc(alloc);
        try util.put(&pred, "selectorTypes", util.get(r, "selectorTypes") orelse .null);
        try util.put(&pred, "selectorDigests", util.get(r, "selectorDigests") orelse .null);
        const key = try util.digestHex(alloc, pred);
        if (seen.get(&key)) |first| {
            try shadowed.put(idx, first);
            try order.append(idx);
        } else {
            try seen.put(try alloc.dupe(u8, &key), idx);
        }
    }
    var managed_shadow = std.array_list.Managed(i64).init(alloc);
    for (order.items) |s| {
        if (containsI64(managed_indexes, s)) try managed_shadow.append(s);
    }
    if (managed_shadow.items.len > 0) {
        // Python sorted(dict.items()) then f'{s}<{b}' joined by ','.
        std.mem.sort(i64, managed_shadow.items, {}, std.sort.asc(i64));
        var pairs = util.arrAlloc(alloc);
        var reason = std.array_list.Managed(u8).init(alloc);
        try reason.appendSlice("managed-rule-shadowed:");
        for (managed_shadow.items, 0..) |s, idx| {
            const b = shadowed.get(s).?;
            if (idx != 0) try reason.append(',');
            try reason.print("{d}<{d}", .{ s, b });
            var pair = util.arrAlloc(alloc);
            try util.append(&pair, .{ .integer = s });
            try util.append(&pair, .{ .integer = b });
            try util.append(&pairs, pair);
        }
        var ops_sem = util.objAlloc(alloc);
        try util.put(&ops_sem, "managedShadowed", pairs);
        var extra = util.objAlloc(alloc);
        var shadow_map = util.objAlloc(alloc);
        for (managed_shadow.items) |s| {
            try shadow_map.object.put(util.scratch(), try std.fmt.allocPrint(alloc, "{d}", .{s}), .{ .integer = shadowed.get(s).? });
        }
        try util.put(&extra, "shadowing", shadow_map);
        return recommendation(alloc, topology, semantics, generation, source_sha, now, "managed-rule-shadowed", "low", try reason.toOwnedSlice(), ops_sem, "shadowing", shadow_map);
    }
    var ops_sem = util.objAlloc(alloc);
    try util.put(&ops_sem, "managedIndexes", managed_indexes);
    return recommendation(alloc, topology, semantics, generation, source_sha, now, "no-recommendation", "low", "no-actionable-managed-route-situation", ops_sem, "", .null);
}

fn containsI64(arr: util.Value, x: i64) bool {
    for (arr.array.items) |v| if ((util.parseI64(v) orelse -1) == x) return true;
    return false;
}

fn intentRestore(alloc: Allocator, rule_items: []const util.Value, intent_rules: util.Value) ![]util.Value {
    var live_by_id = std.StringHashMap([]util.Value).init(alloc);
    for (rule_items) |r| {
        if (!(util.getBool(r, "isManaged") orelse false)) continue;
        const mid = util.getStr(r, "managedId") orelse continue;
        const gop = try live_by_id.getOrPut(try alloc.dupe(u8, mid));
        if (!gop.found_existing) gop.value_ptr.* = &[_]util.Value{};
        const old = gop.value_ptr.*;
        const nw = try alloc.alloc(util.Value, old.len + 1);
        @memcpy(nw[0..old.len], old);
        nw[old.len] = r;
        gop.value_ptr.* = nw;
    }
    var out = std.array_list.Managed(util.Value).init(alloc);
    for (intent_rules.array.items) |entry| {
        if (!util.isObj(entry)) continue;
        const selector_type = util.getStr(entry, "selectorType") orelse continue;
        if (!in(&SELECTOR_TYPES, selector_type)) continue;
        const managed_id = util.getStr(entry, "managedRuleId");
        const tag = util.getStr(entry, "tag");
        var live_id: [64]u8 = undefined;
        if (managed_id != null and managedRuleIdValid(managed_id.?)) {
            live_id = try managedIdDigest(alloc, managed_id.?);
        } else if (tag != null and tag.?.len > 0) {
            var o = util.objAlloc(alloc);
            try util.putStr(&o, "managedTag", tag.?);
            live_id = try util.digestHex(alloc, o);
        } else continue;
        const live = live_by_id.get(&live_id);
        if (live == null or live.?.len == 0) {
            var e = util.objAlloc(alloc);
            try util.putStr(&e, "kind", "missing");
            try util.putStr(&e, "selectorType", selector_type);
            try util.put(&e, "selectorValue", util.get(entry, "selectorValue") orelse .null);
            try util.put(&e, "outboundTag", util.get(entry, "outboundTag") orelse .null);
            if (managed_id) |m| if (managedRuleIdValid(m)) try util.putStr(&e, "managedRuleId", m);
            if (tag) |t| if (t.len > 0) try util.putStr(&e, "tag", t);
            try out.append(e);
            continue;
        }
        const rule = live.?[0];
        const expected = try selectorValueDigest(alloc, selector_type, util.get(entry, "selectorValue") orelse .null);
        var live_digest: []const u8 = "";
        if (util.get(rule, "selectorDigests")) |sd| {
            if (util.isObj(sd)) {
                if (util.getStr(sd, selector_type)) |x| live_digest = x;
            }
        }
        var outbound_drift = false;
        if (util.get(entry, "outboundTag")) |ob| {
            if (ob != .null) {
                const rule_out = util.getStr(rule, "outboundTag") orelse "";
                const want = util.getStr(entry, "outboundTag") orelse "";
                outbound_drift = !util.eql(rule_out, want);
            }
        }
        if (!util.eql(&expected, live_digest) or outbound_drift) {
            var e = util.objAlloc(alloc);
            try util.putStr(&e, "kind", "drifted");
            try util.put(&e, "ruleIndex", util.get(rule, "ruleIndex") orelse .null);
            try util.putStr(&e, "selectorType", selector_type);
            try util.put(&e, "selectorValue", util.get(entry, "selectorValue") orelse .null);
            try util.put(&e, "outboundTag", util.get(entry, "outboundTag") orelse .null);
            if (managed_id) |m| if (managedRuleIdValid(m)) try util.putStr(&e, "managedRuleId", m);
            if (tag) |t| if (t.len > 0) try util.putStr(&e, "tag", t);
            try out.append(e);
        }
    }
    return out.toOwnedSlice();
}

fn recommendation(
    alloc: Allocator,
    topology: util.Value,
    semantics: util.Value,
    generation: i64,
    source_sha: []const u8,
    now: i64,
    rtype: []const u8,
    risk: []const u8,
    reason_code: []const u8,
    ops_semantics: util.Value,
    extra_key: []const u8,
    extra: util.Value,
) !util.Value {
    var evidence_obj = util.objAlloc(alloc);
    try util.put(&evidence_obj, "semantics", semantics);
    try util.putStr(&evidence_obj, "recommendationType", rtype);
    try util.put(&evidence_obj, "operationsSemantics", ops_semantics);
    try util.putStr(&evidence_obj, "sourceConfigSha256", source_sha);
    try util.putInt(&evidence_obj, "configurationGeneration", generation);
    const evidence_digest = try util.digestHex(alloc, evidence_obj);
    var rec = util.objAlloc(alloc);
    try util.putStr(&rec, "recommendationType", rtype);
    try util.putStr(&rec, "confidenceBand", "high");
    try util.putStr(&rec, "risk", risk);
    try util.putStr(&rec, "reasonCode", reason_code);
    try util.putStr(&rec, "evidenceDigest", try alloc.dupe(u8, &evidence_digest));
    try util.putInt(&rec, "createdAtEpochSeconds", now);
    if (extra_key.len > 0) try util.put(&rec, extra_key, extra);
    // semantic fingerprint
    var fp_obj = util.objAlloc(alloc);
    try util.putStr(&fp_obj, "recommendationType", rtype);
    try util.put(&fp_obj, "operationsSemantics", ops_semantics);
    try util.putInt(&fp_obj, "configGeneration", generation);
    try util.putStr(&fp_obj, "sourceConfigSha256", source_sha);
    const fp_bytes = try util.canonicalAlloc(alloc, fp_obj);
    const fp_hex = util.sha256Hex(fp_bytes);
    const uuid = util.uuid5Dns(&fp_hex);
    const uuid_owned = try alloc.dupe(u8, &uuid);
    try util.putStr(&rec, "semanticFingerprint", uuid_owned);
    try util.putStr(&rec, "recommendationId", uuid_owned);
    _ = topology;
    return rec;
}

// ------------------------------------------------------------------- planner

pub fn autoEligible(rec: util.Value) bool {
    if (!util.isObj(rec)) return false;
    const rtype = util.getStr(rec, "recommendationType") orelse return false;
    if (!in(&[_][]const u8{ "managed-route-intent-restore", "managed-rule-shadowed", "managed-route-added" }, rtype)) return false;
    return util.eql(util.getStr(rec, "risk") orelse "", "low");
}

fn safeString(v: util.Value) ![]const u8 {
    const s = switch (v) {
        .string => |x| x,
        else => return error.Unsafe,
    };
    if (s.len == 0) return error.Unsafe;
    if (s[0] == '/') return error.Unsafe;
    const safe_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:,/@+";
    for (s) |c| if (std.mem.indexOfScalar(u8, safe_chars, c) == null) return error.Unsafe;
    return s;
}

pub fn canonicalizeOperation(alloc: Allocator, op: util.Value) !util.Value {
    if (!util.isObj(op)) return error.Unsafe;
    const opname = util.getStr(op, "op") orelse return error.Unsafe;
    if (!in(&ALLOWED_OPS, opname)) return error.Unsafe;
    const params = util.get(op, "params") orelse return error.Unsafe;
    if (!util.isObj(params)) return error.Unsafe;
    const allowed = paramKeys(opname) orelse return error.Unsafe;
    var clean = util.objAlloc(alloc);
    var it = params.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (!in(allowed, key)) return error.Unsafe;
        if (util.eql(key, "position") or util.eql(key, "ruleIndex") or util.eql(key, "fromIndex") or util.eql(key, "toIndex")) {
            const iv = util.parseI64(val) orelse return error.Unsafe;
            if (iv < 0) return error.Unsafe;
            try clean.object.put(util.scratch(), key, .{ .integer = iv });
        } else if (util.eql(key, "selectorValue")) {
            switch (val) {
                .string => |s| {
                    _ = try safeString(.{ .string = s });
                    try clean.object.put(util.scratch(), key, .{ .string = s });
                },
                .array => |arr| {
                    var vals = util.arrAlloc(alloc);
                    for (arr.items) |item| {
                        if (item != .string) return error.Unsafe;
                        _ = try safeString(item);
                        try util.append(&vals, item);
                    }
                    try clean.object.put(util.scratch(), key, vals);
                },
                else => return error.Unsafe,
            }
        } else {
            const s = try safeString(val);
            try clean.object.put(util.scratch(), key, .{ .string = s });
        }
    }
    var out = util.objAlloc(alloc);
    try util.putStr(&out, "op", opname);
    try util.put(&out, "params", clean);
    try util.putBool(&out, "managedScope", true);
    return out;
}

fn paramKeys(opname: []const u8) ?[]const []const u8 {
    if (util.eql(opname, "routingRule.insert"))
        return &[_][]const u8{ "managedRuleId", "position", "selectorType", "selectorValue", "outboundTag" };
    if (util.eql(opname, "routingRule.removeManaged"))
        return &[_][]const u8{ "ruleIndex" };
    if (util.eql(opname, "routingRule.replaceManaged"))
        return &[_][]const u8{ "managedRuleId", "ruleIndex", "selectorType", "selectorValue", "outboundTag" };
    if (util.eql(opname, "routingRule.moveManaged"))
        return &[_][]const u8{ "fromIndex", "toIndex" };
    return null;
}

pub fn canonicalizeOperations(alloc: Allocator, ops: util.Value) !util.Value {
    var out = util.arrAlloc(alloc);
    if (ops == .null) return out;
    if (!util.isArr(ops)) return error.Unsafe;
    for (ops.array.items) |op| try util.append(&out, try canonicalizeOperation(alloc, op));
    return out;
}

pub const PlanOutcome = struct {
    actionable: bool,
    reason: []const u8,
    ops: util.Value,
};

pub fn operationsFromRecommendation(alloc: Allocator, rec: util.Value, rules: util.Value) !PlanOutcome {
    if (!util.isObj(rec)) return error.Invalid;
    const rtype = util.getStr(rec, "recommendationType") orelse return error.Invalid;
    if (!in(&RECOMMENDATION_TYPES, rtype)) return error.Invalid;
    if (util.eql(rtype, "managed-route-intent-restore")) return opsFromIntent(alloc, rec, rules);
    if (util.eql(rtype, "managed-rule-shadowed") or util.eql(rtype, "unreachable-rule"))
        return .{ .actionable = false, .reason = "insufficient-safe-intent", .ops = util.arrAlloc(alloc) };
    if (util.eql(rtype, "managed-route-added"))
        return .{ .actionable = false, .reason = "status-only-no-action", .ops = util.arrAlloc(alloc) };
    return .{ .actionable = false, .reason = "no-action", .ops = util.arrAlloc(alloc) };
}

fn opsFromIntent(alloc: Allocator, rec: util.Value, rules: util.Value) !PlanOutcome {
    const intent = util.get(rec, "intent");
    if (intent == null or !util.isArr(intent.?) or intent.?.array.items.len == 0)
        return .{ .actionable = false, .reason = "insufficient-safe-intent", .ops = util.arrAlloc(alloc) };
    const count: i64 = if (util.isArr(rules)) @intCast(rules.array.items.len) else 0;
    var ops = util.arrAlloc(alloc);
    for (intent.?.array.items) |entry| {
        if (!util.isObj(entry)) continue;
        const kind = util.getStr(entry, "kind") orelse continue;
        var params = util.objAlloc(alloc);
        const managed_id = util.getStr(entry, "managedRuleId");
        var opname: []const u8 = undefined;
        if (util.eql(kind, "missing")) {
            try util.putInt(&params, "position", count);
            try util.put(&params, "selectorType", util.get(entry, "selectorType") orelse .null);
            try util.put(&params, "selectorValue", util.get(entry, "selectorValue") orelse .null);
            try util.put(&params, "outboundTag", util.get(entry, "outboundTag") orelse .null);
            if (managed_id) |m| if (m.len > 0) try util.putStr(&params, "managedRuleId", m);
            opname = "routingRule.insert";
        } else if (util.eql(kind, "drifted")) {
            try util.put(&params, "ruleIndex", util.get(entry, "ruleIndex") orelse .null);
            try util.put(&params, "selectorType", util.get(entry, "selectorType") orelse .null);
            try util.put(&params, "selectorValue", util.get(entry, "selectorValue") orelse .null);
            try util.put(&params, "outboundTag", util.get(entry, "outboundTag") orelse .null);
            if (managed_id) |m| if (m.len > 0) try util.putStr(&params, "managedRuleId", m);
            opname = "routingRule.replaceManaged";
        } else continue;
        // Drop null params (Python: {k:v for ... if v is not None}).
        var filtered = util.objAlloc(alloc);
        var pit = params.object.iterator();
        while (pit.next()) |pe| {
            if (pe.value_ptr.* == .null) continue;
            try filtered.object.put(util.scratch(), pe.key_ptr.*, pe.value_ptr.*);
        }
        var raw = util.objAlloc(alloc);
        try util.putStr(&raw, "op", opname);
        try util.put(&raw, "params", filtered);
        const canon = canonicalizeOperation(alloc, raw) catch continue;
        try util.append(&ops, canon);
    }
    if (ops.array.items.len == 0) return .{ .actionable = false, .reason = "insufficient-safe-intent", .ops = ops };
    return .{ .actionable = true, .reason = "managed-route-intent-restore", .ops = ops };
}

fn reasonCode(alloc: Allocator, ops: util.Value) ![]u8 {
    if (!util.isArr(ops) or ops.array.items.len == 0) return alloc.dupe(u8, "no-operations");
    var kinds = std.array_list.Managed([]const u8).init(alloc);
    for (ops.array.items) |o| try kinds.append(util.getStr(o, "op") orelse "");
    std.mem.sort([]const u8, kinds.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var out = std.array_list.Managed(u8).init(alloc);
    try out.appendSlice("managed-route-plan:");
    var last: ?[]const u8 = null;
    for (kinds.items) |k| {
        if (last) |l| if (util.eql(l, k)) continue;
        if (last != null) try out.append(',');
        try out.appendSlice(k);
        last = k;
    }
    return out.toOwnedSlice();
}

fn deterministicId(alloc: Allocator, topology: util.Value, ops: util.Value) ![]u8 {
    const topo_digest = try util.digestHex(alloc, topology);
    // Python: digest(operations) hashes the CANONICAL OPERATIONS ARRAY, not an
    // object wrapper (route_planner.deterministic_id).
    const ops_digest = try util.digestHex(alloc, ops);
    var material_obj = util.objAlloc(alloc);
    try util.putStr(&material_obj, "topology", &topo_digest);
    try util.putStr(&material_obj, "operations", &ops_digest);
    const material = try util.canonicalAlloc(alloc, material_obj);
    const hex = util.sha256Hex(material);
    const uuid = util.uuid5Dns(&hex);
    return alloc.dupe(u8, &uuid);
}

pub fn planDigest(alloc: Allocator, plan: util.Value) ![64]u8 {
    var body = util.objAlloc(alloc);
    var it = plan.object.iterator();
    while (it.next()) |e| {
        if (util.eql(e.key_ptr.*, "planSha256")) continue;
        try body.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
    }
    return util.digestHex(alloc, body);
}

pub fn buildPlan(
    alloc: Allocator,
    topology: util.Value,
    rules: util.Value,
    operations: util.Value,
    now: i64,
    ttl_seconds: i64,
    rec_opt: ?util.Value,
    recommendation_id: ?[]const u8,
) !util.Value {
    const ops = try canonicalizeOperations(alloc, operations);
    const created = now;
    var rid: []const u8 = undefined;
    if (recommendation_id) |r| {
        rid = r;
    } else {
        rid = try deterministicId(alloc, topology, ops);
    }
    if (rec_opt) |rec| {
        if (util.getStr(rec, "semanticFingerprint")) |fp| {
            if (fp.len > 0) rid = fp;
        }
    }
    const topo_digest = try util.digestHex(alloc, topology);
    const risk = overallRisk(ops, rules);
    const reason = try reasonCode(alloc, ops);
    var pre = util.arrAlloc(alloc);
    try util.append(&pre, .{ .string = "source-config-sha256-unchanged" });
    var referenced = false;
    for (ops.array.items) |o| {
        const name = util.getStr(o, "op").?;
        if (util.eql(name, "routingRule.insert")) {
            try util.append(&pre, .{ .string = "insert-position-within-rule-range" });
        } else if (util.eql(name, "routingRule.removeManaged") or util.eql(name, "routingRule.replaceManaged")) {
            referenced = true;
        } else {
            referenced = true;
        }
    }
    if (referenced) try util.append(&pre, .{ .string = "referenced-managed-rule-indexes-in-range" });
    var verification = util.arrAlloc(alloc);
    try util.append(&verification, .{ .string = "config-valid-after-apply" });
    for (ops.array.items) |o| {
        const name = util.getStr(o, "op").?;
        try util.append(&verification, .{ .string = try std.fmt.allocPrint(alloc, "{s}-applied", .{name}) });
    }
    try util.append(&verification, .{ .string = "managed-rule-set-consistent" });

    var plan = util.objAlloc(alloc);
    try util.putInt(&plan, "schemaVersion", 1);
    try util.putStr(&plan, "recommendationId", rid);
    try util.putStr(&plan, "semanticFingerprint", rid);
    try util.putInt(&plan, "createdAtEpochSeconds", created);
    try util.putInt(&plan, "expiresAtEpochSeconds", created + ttl_seconds);
    try util.putInt(&plan, "configurationGeneration", util.getInt(topology, "configurationGeneration") orelse 0);
    const source = blk: {
        if (util.getStr(topology, "sourceConfigSha256")) |x| {
            if (x.len > 0) break :blk x;
        }
        break :blk util.getStr(topology, "wholeConfigSha256") orelse "";
    };
    try util.putStr(&plan, "sourceConfigSha256", source);
    try util.putStr(&plan, "topologySha256", try alloc.dupe(u8, &topo_digest));
    try util.putStr(&plan, "risk", risk);
    try util.putStr(&plan, "reasonCode", reason);
    try util.put(&plan, "operations", ops);
    try util.put(&plan, "preconditions", pre);
    try util.put(&plan, "verification", verification);
    try util.putBool(&plan, "managedScopeOnly", true);
    try util.putStr(&plan, "planSha256", "");
    if (rec_opt) |rec| {
        try util.put(&plan, "recommendationType", util.get(rec, "recommendationType") orelse .null);
        try util.put(&plan, "evidenceDigest", util.get(rec, "evidenceDigest") orelse .null);
        if (util.getStr(rec, "semanticFingerprint")) |fp| {
            if (fp.len > 0) try util.putStr(&plan, "semanticFingerprint", fp);
        }
    }
    const sha = try planDigest(alloc, plan);
    try plan.object.put(util.scratch(), "planSha256", .{ .string = try alloc.dupe(u8, &sha) });
    return plan;
}

// ------------------------------------------------------------------- history

pub const RouteHistory = struct {
    alloc: Allocator,
    path: []const u8,
    max_entries: usize = 2000,

    pub fn init(alloc: Allocator, path: []const u8) !RouteHistory {
        try fs.mkdirp(std.fs.path.dirname(path) orelse ".");
        return .{ .alloc = alloc, .path = try alloc.dupe(u8, path) };
    }

    const ALLOWED_FIELDS = [_][]const u8{
        "id",                    "eventType",      "createdAtEpochSeconds",      "expiresAtEpochSeconds",
        "recommendationId",      "planSha256",     "sourceConfigSha256",         "configurationGeneration",
        "risk",                  "reasonCode",     "operationCount",             "operationKinds",
        "operationsDigest",      "effectiveStage", "wouldApply",                 "wouldReject",
        "applied",               "blockedBy",      "rejectReasonCode",           "mode",
        "releaseReleased",       "requestSha256",  "schemaVersion",
    };
    const BOOL_FIELDS = [_][]const u8{ "wouldApply", "wouldReject", "applied", "releaseReleased" };
    const INT_FIELDS = [_][]const u8{ "createdAtEpochSeconds", "expiresAtEpochSeconds", "configurationGeneration", "operationCount", "schemaVersion" };
    const LIST_FIELDS = [_][]const u8{ "operationKinds", "blockedBy" };
    const EVENT_TYPES = [_][]const u8{ "plan", "approve", "reject", "auto-status" };
    const FORBIDDEN_TOKENS = [_][]const u8{ "vless://", "vmess://", "trojan://", "ssh://", "privatekey", "publickey", "shortid", "-----begin " };

    fn hasForbidden(text: []const u8) bool {
        for (FORBIDDEN_TOKENS) |tok| {
            var j: usize = 0;
            while (j + tok.len <= text.len) : (j += 1) {
                var ok = true;
                for (tok, 0..) |c, k| {
                    if (std.ascii.toLower(text[j + k]) != c) {
                        ok = false;
                        break;
                    }
                }
                if (ok) return true;
            }
        }
        return false;
    }

    pub fn safeEntry(self: *RouteHistory, entry: util.Value) !util.Value {
        if (!util.isObj(entry)) return error.Invalid;
        const et = util.getStr(entry, "eventType") orelse return error.Invalid;
        if (!in(&EVENT_TYPES, et)) return error.Invalid;
        var out = util.objAlloc(self.alloc);
        var it = entry.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            const val = e.value_ptr.*;
            if (!in(&ALLOWED_FIELDS, key)) continue;
            if (in(&BOOL_FIELDS, key)) {
                if (!util.isBool(val)) return error.Invalid;
                try out.object.put(util.scratch(), key, val);
            } else if (in(&INT_FIELDS, key)) {
                if (!util.isInt(val)) return error.Invalid;
                try out.object.put(util.scratch(), key, val);
            } else if (in(&LIST_FIELDS, key)) {
                if (!util.isArr(val) or val.array.items.len > 64) return error.Invalid;
                for (val.array.items) |x| {
                    if (x != .string or x.string.len == 0) return error.Invalid;
                    if (hasForbidden(x.string)) return error.Invalid;
                }
                try out.object.put(util.scratch(), key, val);
            } else if (val == .string) {
                if (val.string.len > 256) return error.Invalid;
                if (hasForbidden(val.string)) return error.Invalid;
                try out.object.put(util.scratch(), key, val);
            } else return error.Invalid;
        }
        if (util.get(out, "createdAtEpochSeconds") == null or util.get(out, "id") == null) return error.Invalid;
        return out;
    }

    pub fn append(self: *RouteHistory, entry: util.Value) !util.Value {
        const safe = try self.safeEntry(entry);
        const line = try util.canonicalAlloc(util.scratch(), safe);
        if (line.len + 1 > 4096) return error.Invalid;
        const f = fs.openAppendNoFollow(self.path, 0o600) catch return error.Io;
        defer f.close();
        try f.writeAll(line);
        try f.writeAll("\n");
        try f.sync();
        self.prune();
        return safe;
    }

    fn prune(self: *RouteHistory) void {
        // An entry is far larger than 64 bytes, so a journal below that bound
        // cannot exceed the entry cap: skip the O(file) rewrite entirely
        // instead of re-reading the whole journal on every plan.
        const size = fs.fileSize(self.path) catch return;
        if (size <= self.max_entries * 64) return;
        // Pruning rewrites the whole journal, so the read buffer and the line
        // index are transient windowed copies; a local arena keeps them from
        // being retained on the process heap (that leaked O(history) per plan).
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const data = fs.readFileAlloc(a, self.path, 64 * 1024 * 1024) catch return;
        var lines = std.array_list.Managed([]const u8).init(a);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| if (line.len > 0) lines.append(line) catch return;
        if (lines.items.len <= self.max_entries) return;
        const start = lines.items.len - self.max_entries;
        var out = std.array_list.Managed(u8).init(a);
        for (lines.items[start..]) |line| {
            out.appendSlice(line) catch return;
            out.append('\n') catch return;
        }
        fs.writeAtomic(self.path, out.items, 0o600) catch {};
    }

    pub fn read(self: *RouteHistory, limit: usize) ![]util.Value {
        if (!fs.isFileNoFollow(self.path)) return &[_]util.Value{};
        const data = fs.readFileAlloc(util.scratch(), self.path, 64 * 1024 * 1024) catch return &[_]util.Value{};
        var lines = std.array_list.Managed([]const u8).init(util.scratch());
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| if (line.len > 0) try lines.append(line);
        const start = if (lines.items.len > limit) lines.items.len - limit else 0;
        var out = std.array_list.Managed(util.Value).init(util.scratch());
        for (lines.items[start..]) |line| {
            const parsed = util.parse(util.scratch(), line) catch continue;
            try out.append(parsed.value);
        }
        return out.toOwnedSlice();
    }

    pub fn get(self: *RouteHistory, entry_id: []const u8) !?util.Value {
        if (entry_id.len == 0 or entry_id.len > 128) return null;
        const all = try self.read(std.math.maxInt(usize));
        var i = all.len;
        while (i > 0) {
            i -= 1;
            if (util.getStr(all[i], "id")) |id| {
                if (util.eql(id, entry_id)) return all[i];
            }
        }
        return null;
    }
};
