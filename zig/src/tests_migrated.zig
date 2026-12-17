//! Behaviour migrated from the retired Python reference test suite (R3).
//!
//! The Python tests were removed together with the reference implementation, so
//! the deterministic decisions they guarded are pinned here as fixed vectors and
//! native assertions. Every expectation below is normative (schema/contract
//! text), not a snapshot of current Zig output:
//!
//!   * managed rule identity + tag derivation (route_contract.md)
//!   * operation risk classification used by the approval gate
//!   * auto-eligibility allowlist (bounded auto)
//!   * duplicate-key rejection in a compiled request
//!   * release-capability gating and effective route stage
//!
//! Dynamic behaviour (IPC, transactions, restarts, real data plane) stays in the
//! native black-box suites and the PID1/QEMU CI jobs.

const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const route = lib.route;
const compiler = lib.route_compiler;
const policy = lib.policy;

const testing = std.testing;

fn parseOne(alloc: util.Allocator, text: []const u8) !util.Value {
    const parsed = try util.parse(alloc, text);
    return parsed.value;
}

fn caps(alloc: util.Allocator, assist_released: bool, auto_released: bool) !policy.ReleaseCapabilities {
    var manifest: std.json.ObjectMap = .{};
    inline for (.{ .{ "routeAssist", assist_released }, .{ "boundedAuto", auto_released } }) |pair| {
        var entry = util.objAlloc(alloc);
        try util.putBool(&entry, "supported", true);
        try util.putBool(&entry, "released", pair[1]);
        try manifest.put(alloc, pair[0], entry);
    }
    return .{ .alloc = alloc, .manifest = manifest };
}

// --------------------------------------------------------------- rule identity

test "managed rule id accepts only the documented charset" {
    var buf: [129]u8 = undefined;
    @memset(&buf, 'x');
    try testing.expect(route.managedRuleIdValid("route-managed-0001"));
    try testing.expect(route.managedRuleIdValid("A_b-9"));
    try testing.expect(route.managedRuleIdValid(buf[0..128]));
    try testing.expect(!route.managedRuleIdValid(""));
    try testing.expect(!route.managedRuleIdValid(buf[0..129]));
    try testing.expect(!route.managedRuleIdValid("route managed"));
    try testing.expect(!route.managedRuleIdValid("route/managed"));
    try testing.expect(!route.managedRuleIdValid("route.managed"));
    try testing.expect(!route.managedRuleIdValid("用于-路由"));
}

test "managed tag is the documented prefix plus 12 hex of sha256(id)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tag = try route.managedTag(a, "route-managed-0001");
    const hex = util.sha256Hex("route-managed-0001");
    const expected = try std.fmt.allocPrint(a, "rill-managed-{s}", .{hex[0..12]});
    try testing.expectEqualStrings(expected, tag);
    // Stable across calls: the tag is an identity, never a random value.
    try testing.expectEqualStrings(tag, try route.managedTag(a, "route-managed-0001"));
}

test "managed id digest binds the tag, not the raw id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_digest = try route.managedIdDigest(a, "route-managed-0001");
    var obj = util.objAlloc(a);
    try util.putStr(&obj, "managedTag", try route.managedTag(a, "route-managed-0001"));
    const tag_digest = try util.digestHex(a, obj);
    try testing.expectEqualStrings(&tag_digest, &id_digest);
    const other = try route.managedIdDigest(a, "route-managed-0002");
    try testing.expect(!util.eql(&id_digest, &other));
}

// ---------------------------------------------------------------- risk classes

test "insert risk depends on position and rule count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parseOne(a, "[{\"type\":\"field\"},{\"type\":\"field\"}]");

    try testing.expectEqualStrings("low", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.insert\",\"params\":{\"position\":2}}"), rules));
    try testing.expectEqualStrings("medium", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.insert\",\"params\":{\"position\":1}}"), rules));
    try testing.expectEqualStrings("high", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.insert\",\"params\":{\"position\":3}}"), rules));
    try testing.expectEqualStrings("high", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.insert\",\"params\":{\"position\":-1}}"), rules));
    try testing.expectEqualStrings("high", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.insert\"}"), rules));
}

test "remove is low risk, unknown operations are high" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parseOne(a, "[]");
    try testing.expectEqualStrings("low", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.removeManaged\"}"), rules));
    try testing.expectEqualStrings("high", route.opRisk(
        try parseOne(a, "{\"op\":\"routingRule.purgeEverything\"}"), rules));
    try testing.expectEqualStrings("high", route.opRisk(
        try parseOne(a, "{\"op\":42}"), rules));
}

test "overall risk is the worst operation and empty is low" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try parseOne(a, "[{\"type\":\"field\"}]");
    try testing.expectEqualStrings("low", route.overallRisk(try parseOne(a, "[]"), rules));
    try testing.expectEqualStrings("medium", route.overallRisk(
        try parseOne(a, "[{\"op\":\"routingRule.removeManaged\"},{\"op\":\"routingRule.insert\",\"params\":{\"position\":0}}]"),
        rules));
    try testing.expectEqualStrings("high", route.overallRisk(
        try parseOne(a, "[{\"op\":\"routingRule.removeManaged\"},{\"op\":\"unknown\"}]"), rules));
}

test "auto eligibility requires both an allowlisted type and low risk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(route.autoEligible(try parseOne(a,
        "{\"recommendationType\":\"managed-rule-shadowed\",\"risk\":\"low\"}")));
    try testing.expect(route.autoEligible(try parseOne(a,
        "{\"recommendationType\":\"managed-route-added\",\"risk\":\"low\"}")));
    try testing.expect(!route.autoEligible(try parseOne(a,
        "{\"recommendationType\":\"managed-rule-shadowed\",\"risk\":\"medium\"}")));
    try testing.expect(!route.autoEligible(try parseOne(a,
        "{\"recommendationType\":\"unmanaged-drift\",\"risk\":\"low\"}")));
    try testing.expect(!route.autoEligible(try parseOne(a, "{\"risk\":\"low\"}")));
}

// ------------------------------------------------------------- request compile

test "duplicate keys are rejected before compilation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try compiler.hasDuplicateKeys(a, "{\"a\":1,\"a\":2}"));
    try testing.expect(try compiler.hasDuplicateKeys(a, "{\"outer\":{\"k\":1,\"k\":1}}"));
    try testing.expect(!try compiler.hasDuplicateKeys(a, "{\"a\":1,\"b\":{\"c\":2}}"));
    try testing.expect(!try compiler.hasDuplicateKeys(a, "{\"a\":[1,2,3]}"));
}

test "operation validation rejects a non-allowlisted operation" {
    const empty: std.json.ObjectMap = .{};
    try testing.expectEqualStrings("unsupported operation", compiler.validateOperation(.{
        .object = empty,
    }).?);
}

// ----------------------------------------------------------- policy gate matrix

test "feature status distinguishes unsupported, unreleased and released" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const released = try caps(a, true, false);
    try testing.expectEqualStrings("released", policy.featureStatus(&released, "routeAssist"));
    try testing.expectEqualStrings("unreleased", policy.featureStatus(&released, "boundedAuto"));
    var manifest: std.json.ObjectMap = .{};
    var entry = util.objAlloc(a);
    try util.putBool(&entry, "supported", false);
    try util.putBool(&entry, "released", false);
    try manifest.put(a, "routeAssist", entry);
    var unsupported = try caps(a, true, true);
    try unsupported.manifest.put(a, "routeAssist", entry);
    try testing.expectEqualStrings("unsupported", policy.featureStatus(&unsupported, "routeAssist"));
    try testing.expectEqualStrings("released", policy.featureStatus(&unsupported, "boundedAuto"));
}

test "safe-disabled and observe-only short-circuit the route gate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const released = try caps(a, true, true);

    const disabled = try policy.evaluateRoute(a, &released, .{ .mode = "safe-disabled", .configured_stage = "auto", .health_ready = true,
        .recovery_required = false, .observation_fresh = true,
        .observation_integrity_valid = true, .timeline_integrity_valid = true });
    try testing.expectEqualStrings("disabled", util.getStr(disabled, "effectiveStage").?);
    try testing.expect(!util.getBool(disabled, "canPlan").?);
    try testing.expect(!util.getBool(disabled, "canManualApply").?);
    try testing.expectEqualStrings("mode_safe_disabled", util.get(disabled, "blockedBy").?.array.items[0].string);

    const observe = try policy.evaluateRoute(a, &released, .{ .mode = "observe-only", .configured_stage = "audit", .health_ready = true,
        .recovery_required = false, .observation_fresh = true,
        .observation_integrity_valid = true, .timeline_integrity_valid = true });
    try testing.expectEqualStrings("observe", util.getStr(observe, "effectiveStage").?);
    try testing.expect(!util.getBool(observe, "canManualApprove").?);
    try testing.expectEqualStrings("mode_observe_only", util.get(observe, "blockedBy").?.array.items[0].string);
}

test "assist needs a released feature and every plan gate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const released = try caps(a, true, true);
    const locked = try caps(a, false, false);

    const ok = try policy.evaluateRoute(a, &released, .{
        .mode = "normal",
        .configured_stage = "assist",
        .health_ready = true,
        .recovery_required = false,
        .observation_fresh = true,
        .observation_integrity_valid = true,
        .timeline_integrity_valid = true,
        .plan_valid = true,
        .plan_not_expired = true,
        .generation_match = true,
        .config_hash_match = true,
        .execution_epoch_match = true,
    });
    try testing.expectEqualStrings("assist", util.getStr(ok, "effectiveStage").?);
    try testing.expect(util.getBool(ok, "canManualApply").?);
    try testing.expect(!util.getBool(ok, "canAutoApply").?);

    const stale = try policy.evaluateRoute(a, &released, .{
        .mode = "normal",
        .configured_stage = "assist",
        .health_ready = true,
        .recovery_required = false,
        .observation_fresh = true,
        .observation_integrity_valid = true,
        .timeline_integrity_valid = true,
        .plan_valid = false,
        .plan_not_expired = true,
        .generation_match = true,
        .config_hash_match = true,
        .execution_epoch_match = true,
    });
    try testing.expectEqualStrings("observe", util.getStr(stale, "effectiveStage").?);
    var saw_plan_invalid = false;
    for (util.get(stale, "blockedBy").?.array.items) |item| {
        if (util.eql(item.string, "plan_invalid")) saw_plan_invalid = true;
    }
    try testing.expect(saw_plan_invalid);

    const not_released = try policy.evaluateRoute(a, &locked, .{
        .mode = "normal",
        .configured_stage = "assist",
        .health_ready = true,
        .recovery_required = false,
        .observation_fresh = true,
        .observation_integrity_valid = true,
        .timeline_integrity_valid = true,
        .plan_valid = true,
        .plan_not_expired = true,
        .generation_match = true,
        .config_hash_match = true,
        .execution_epoch_match = true,
    });
    try testing.expectEqualStrings("observe", util.getStr(not_released, "effectiveStage").?);
    var saw_locked = false;
    for (util.get(not_released, "blockedBy").?.array.items) |item| {
        if (util.eql(item.string, "feature_not_released")) saw_locked = true;
    }
    try testing.expect(saw_locked);
}

test "auto needs confirmation plus every bounded-auto gate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const released = try caps(a, true, true);
    const all_gates = policy.RouteInputs{
        .mode = "normal",
        .configured_stage = "auto",
        .health_ready = true,
        .recovery_required = false,
        .observation_fresh = true,
        .observation_integrity_valid = true,
        .timeline_integrity_valid = true,
        .plan_valid = true,
        .plan_not_expired = true,
        .generation_match = true,
        .config_hash_match = true,
        .execution_epoch_match = true,
        .fusible_open = true,
        .rate_limit_ok = true,
        .cooldown_ok = true,
        .auto_confirmed = false,
        .risk_auto_eligible = true,
        .auto_allowlisted_op = true,
    };
    const blocked = try policy.evaluateRoute(a, &released, all_gates);
    try testing.expect(!util.getBool(blocked, "canAutoApply").?);
    try testing.expectEqualStrings("assist", util.getStr(blocked, "effectiveStage").?);

    var confirmed = all_gates;
    confirmed.auto_confirmed = true;
    const auto = try policy.evaluateRoute(a, &released, confirmed);
    try testing.expect(util.getBool(auto, "canAutoApply").?);
    try testing.expectEqualStrings("auto", util.getStr(auto, "effectiveStage").?);

    var risky = confirmed;
    risky.risk_auto_eligible = false;
    const refused = try policy.evaluateRoute(a, &released, risky);
    try testing.expect(!util.getBool(refused, "canAutoApply").?);
    try testing.expectEqualStrings("assist", util.getStr(refused, "effectiveStage").?);
}
