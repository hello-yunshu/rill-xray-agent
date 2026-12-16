//! Safe, secret-free route-topology projection (schema v2).
//!
//! Byte-compatible port of `python/rill_xray_agent/route_topology.py`: selector
//! values are persisted only as digests, managed rules identify themselves by a
//! digest of their Rill-owned tag, and the root-owned managed-route intent is
//! sanitized to the allowlisted selector types. The projection never carries a
//! raw config body, credential, UUID or proxy URL.
const std = @import("std");
const util = @import("util.zig");
const route = @import("route.zig");

pub const Allocator = std.mem.Allocator;

pub const SCHEMA_VERSION: i64 = 2;

/// Ordered, distinct selector field names the projection understands.
pub const SELECTOR_KEYS = [_][]const u8{
    "domain", "ip", "network", "port", "protocol", "source", "inboundTag", "user", "email",
};

const INTENT_SELECTOR_TYPES = [_][]const u8{ "domain", "ip", "port", "network", "protocol" };

fn isEmptyList(v: util.Value) bool {
    return v == .array and v.array.items.len == 0;
}

fn hasSelectorField(rule: util.Value, key: []const u8) bool {
    const v = util.get(rule, key) orelse return false;
    return !isEmptyList(v);
}

fn ruleKind(rule: util.Value) []const u8 {
    if (util.get(rule, "domain")) |v| {
        if (v == .array or v == .string) return "domain";
    }
    if (util.get(rule, "ip")) |v| {
        if (v == .array or v == .string) return "ip";
    }
    if (util.getStr(rule, "type")) |t| {
        if (util.eql(t, "field")) return "field";
    }
    for (SELECTOR_KEYS) |key| if (hasSelectorField(rule, key)) return "field";
    return "other";
}

fn selectorFields(alloc: Allocator, rule: util.Value) ![][]const u8 {
    var fields = std.array_list.Managed([]const u8).init(alloc);
    for (SELECTOR_KEYS) |key| {
        if (hasSelectorField(rule, key)) try fields.append(key);
    }
    return fields.toOwnedSlice();
}

fn isManaged(rule: util.Value) bool {
    const tag = util.getStr(rule, "tag") orelse return false;
    return util.startsWith(tag, route.MANAGED_PREFIX);
}

fn outboundDigest(alloc: Allocator, rule: util.Value) ![64]u8 {
    var o = util.objAlloc(alloc);
    try util.putStr(&o, "outboundTag", util.getStr(rule, "outboundTag") orelse "");
    return util.digestHex(alloc, o);
}

fn safeRule(alloc: Allocator, index: usize, rule: util.Value) !util.Value {
    const fields = try selectorFields(alloc, rule);
    var selectors = util.objAlloc(alloc);
    for (fields) |field| {
        const value = util.get(rule, field) orelse util.nul();
        const hex = try route.selectorValueDigest(alloc, field, value);
        try util.putStr(&selectors, field, try alloc.dupe(u8, &hex));
    }
    var predicate = util.objAlloc(alloc);
    var types = util.arrAlloc(alloc);
    for (fields) |field| try util.append(&types, .{ .string = field });
    try util.put(&predicate, "selectorTypes", types);
    try util.put(&predicate, "selectorDigests", selectors);
    const out_digest = try outboundDigest(alloc, rule);
    try util.putStr(&predicate, "outboundTagDigest", try alloc.dupe(u8, &out_digest));
    const predicate_digest = try util.digestHex(alloc, predicate);

    var safe = util.objAlloc(alloc);
    try util.putInt(&safe, "ruleIndex", @intCast(index));
    try util.putStr(&safe, "ruleKind", ruleKind(rule));
    try util.putInt(&safe, "position", @intCast(index));
    try util.put(&safe, "selectorTypes", types);
    try util.put(&safe, "selectorDigests", selectors);
    try util.putStr(&safe, "predicateDigest", try alloc.dupe(u8, &predicate_digest));
    try util.putStr(&safe, "outboundTag", util.getStr(rule, "outboundTag") orelse "");
    try util.putBool(&safe, "hasCatchAll", fields.len == 0);
    try util.putBool(&safe, "isManaged", isManaged(rule));
    if (isManaged(rule)) {
        const tag = util.getStr(rule, "tag") orelse "";
        // Byte-parity with route_topology.py: managedId binds the RAW tag,
        // not a re-digested ManagedRuleId.
        const managed_digest = try util.digestHex(alloc, .{ .object = blk: {
            var o = util.objAlloc(alloc);
            try util.putStr(&o, "managedTag", tag);
            break :blk o.object;
        } });
        try util.putStr(&safe, "managedId", try alloc.dupe(u8, &managed_digest));
    }
    return safe;
}

fn safeRuleList(alloc: Allocator, rules: util.Value) ![]util.Value {
    var out = std.array_list.Managed(util.Value).init(alloc);
    if (!util.isArr(rules)) return out.toOwnedSlice();
    for (rules.array.items, 0..) |rule, index| {
        if (!util.isObj(rule)) continue;
        try out.append(try safeRule(alloc, index, rule));
    }
    return out.toOwnedSlice();
}

/// Sanitized managed-route intent rules (allowlisted selector types only).
pub fn sanitizedIntentRules(alloc: Allocator, intent: ?util.Value) ![]util.Value {
    var out = std.array_list.Managed(util.Value).init(alloc);
    const root = intent orelse return out.toOwnedSlice();
    if (!util.isObj(root)) return out.toOwnedSlice();
    const rules = util.get(root, "managedRules") orelse return out.toOwnedSlice();
    if (!util.isArr(rules)) return out.toOwnedSlice();
    for (rules.array.items) |entry| {
        if (!util.isObj(entry)) continue;
        var managed_id: ?[]const u8 = util.getStr(entry, "managedRuleId");
        if (managed_id) |id| {
            if (!route.managedRuleIdValid(id)) managed_id = null;
        }
        const tag = util.getStr(entry, "tag");
        const sel_type = util.getStr(entry, "selectorType") orelse continue;
        const value = util.get(entry, "selectorValue") orelse continue;
        const outbound = util.getStr(entry, "outboundTag") orelse continue;
        if (managed_id == null and (tag == null or tag.?.len == 0)) continue;
        if (!route.in(&INTENT_SELECTOR_TYPES, sel_type)) continue;
        if (outbound.len == 0) continue;
        var safe_value = util.arrAlloc(alloc);
        if (value == .string) {
            if (value.string.len == 0) continue;
            try util.append(&safe_value, .{ .string = value.string });
        } else if (value == .array) {
            if (value.array.items.len == 0) continue;
            var all_ok = true;
            for (value.array.items) |item| {
                if (item != .string or item.string.len == 0) all_ok = false;
            }
            if (!all_ok) continue;
            for (value.array.items) |item| try util.append(&safe_value, .{ .string = item.string });
        } else continue;
        var entry_out = util.objAlloc(alloc);
        try util.putStr(&entry_out, "selectorType", sel_type);
        try util.put(&entry_out, "selectorValue", safe_value);
        try util.putStr(&entry_out, "outboundTag", outbound);
        if (managed_id) |id| try util.putStr(&entry_out, "managedRuleId", id);
        if (tag) |t| {
            if (t.len > 0) try util.putStr(&entry_out, "tag", t);
        }
        try out.append(entry_out);
    }
    return out.toOwnedSlice();
}

/// `RouteTopologyProjection.project()` — the whole safe projection document.
pub fn project(
    alloc: Allocator,
    routing: util.Value,
    generation: i64,
    whole_digest: []const u8,
    captured_at: i64,
    intent: ?util.Value,
) !util.Value {
    const rules_value = if (util.isObj(routing)) util.get(routing, "rules") orelse util.arrAlloc(alloc) else util.arrAlloc(alloc);
    const rules = try safeRuleList(alloc, rules_value);
    const intent_rules = try sanitizedIntentRules(alloc, intent);

    var out = util.objAlloc(alloc);
    try util.putInt(&out, "schemaVersion", SCHEMA_VERSION);
    try util.putInt(&out, "capturedAtEpochSeconds", captured_at);
    try util.putInt(&out, "configurationGeneration", generation);
    try util.putStr(&out, "wholeConfigSha256", whole_digest);
    try util.putStr(&out, "wholeConfigSafeDigest", whole_digest);
    try util.putInt(&out, "routingRulesCount", if (util.isArr(rules_value)) @intCast(rules_value.array.items.len) else 0);
    var arr = util.arrAlloc(alloc);
    for (rules) |r| try util.append(&arr, r);
    try util.put(&out, "rules", arr);
    var intent_obj = util.objAlloc(alloc);
    var intent_arr = util.arrAlloc(alloc);
    for (intent_rules) |r| try util.append(&intent_arr, r);
    try util.put(&intent_obj, "managedRules", intent_arr);
    try util.put(&out, "managedRouteIntent", intent_obj);
    return out;
}

test "managed rule identity is digested, never emitted in clear" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"rules":[{"tag":"rill-managed-abc123","type":"field","domain":["example.com"],"outboundTag":"direct"},
        \\{"type":"field","ip":["10.0.0.0/8"],"outboundTag":"proxy"}]}
    ;
    const parsed = try util.parse(a, json);
    const routing = parsed.value;
    const proj = try project(a, routing, 7, "abc", 1234, null);
    try std.testing.expectEqual(@as(i64, 7), util.getInt(proj, "configurationGeneration").?);
    const rules = util.get(proj, "rules").?;
    try std.testing.expectEqual(@as(usize, 2), rules.array.items.len);
    try std.testing.expect(util.getBool(rules.array.items[0], "isManaged").?);
    try std.testing.expect(util.get(rules.array.items[0], "managedId") != null);
    try std.testing.expect(util.get(rules.array.items[0], "tag") == null);
    try std.testing.expect(!util.getBool(rules.array.items[1], "isManaged").?);
    try std.testing.expectEqual(@as(usize, 1), rules.array.items[1].object.get("selectorTypes").?.array.items.len);
}
