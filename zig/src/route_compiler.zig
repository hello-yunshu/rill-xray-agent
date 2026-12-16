//! RouteMutationCompiler: typed RoutePlan operations -> in-memory Xray JSON AST.
//!
//! Byte-compatible port of `RouteMutationCompiler` in
//! `python/rill_xray_agent/route_executor.py`. Only `routing.rules` entries
//! tagged with the Rill-managed prefix are ever mutated or removed; user rules
//! are never touched and the output is canonical JSON, never a shell string.
const std = @import("std");
const util = @import("util.zig");
const route = @import("route.zig");

pub const Allocator = std.mem.Allocator;

pub const MAX_OPERATIONS: usize = 32;
pub const MAX_PARAMS: usize = 8;
pub const MAX_RULES: usize = 512;
pub const MAX_SELECTOR_LIST: usize = 64;
pub const MAX_STRING: usize = 4096;

pub const CompileError = error{
    NotAnObject,
    InvalidOperation,
    UnsupportedOperation,
    MissingManagedRuleId,
    UnsafeCharacters,
    ParameterTooLong,
    AbsolutePath,
    EmptyParameter,
    TooManyParams,
    UnsafeParams,
    IndexOutOfRange,
    RuleNotManaged,
    IdentityMismatch,
    UnsupportedSelector,
    NoRouting,
    RulesNotList,
    TooManyRules,
    InsertPositionOutOfRange,
    MoveTargetOutOfRange,
    OutOfMemory,
};

fn safeChars(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '.', '-', '_', ':', ',', '/', '@', '+' => true,
        else => false,
    };
}

fn safeString(value: util.Value) CompileError![]const u8 {
    if (value != .string or value.string.len == 0) return CompileError.EmptyParameter;
    const s = value.string;
    if (s[0] == '/') return CompileError.AbsolutePath;
    if (s.len > MAX_STRING) return CompileError.ParameterTooLong;
    for (s) |c| if (!safeChars(c)) return CompileError.UnsafeCharacters;
    return s;
}

fn paramAllowed(opname: []const u8, key: []const u8) bool {
    if (util.eql(opname, "routingRule.insert") or util.eql(opname, "routingRule.replaceManaged")) {
        return util.eql(key, "managedRuleId") or util.eql(key, "position") or
            util.eql(key, "ruleIndex") or util.eql(key, "selectorType") or
            util.eql(key, "selectorValue") or util.eql(key, "outboundTag");
    }
    if (util.eql(opname, "routingRule.removeManaged")) return util.eql(key, "ruleIndex");
    if (util.eql(opname, "routingRule.moveManaged")) {
        return util.eql(key, "fromIndex") or util.eql(key, "toIndex");
    }
    return false;
}

fn isIndexKey(key: []const u8) bool {
    return util.eql(key, "position") or util.eql(key, "ruleIndex") or
        util.eql(key, "fromIndex") or util.eql(key, "toIndex");
}

/// `_validate_operation`: structural, allowlisted, fail-closed.
pub fn validateOperation(op: util.Value) CompileError!void {
    if (!util.isObj(op)) return CompileError.InvalidOperation;
    const opname = util.getStr(op, "op") orelse return CompileError.UnsupportedOperation;
    if (!route.in(&route.ALLOWED_OPS, opname)) return CompileError.UnsupportedOperation;
    if (!(util.getBool(op, "managedScope") orelse false)) return CompileError.InvalidOperation;
    const params = util.get(op, "params") orelse return CompileError.InvalidOperation;
    if (!util.isObj(params)) return CompileError.InvalidOperation;
    if (params.object.count() > MAX_PARAMS) return CompileError.TooManyParams;
    var it = params.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!paramAllowed(opname, key)) return CompileError.UnsafeParams;
    }
    if (util.eql(opname, "routingRule.insert") or util.eql(opname, "routingRule.replaceManaged")) {
        const managed_id = util.getStr(params, "managedRuleId") orelse return CompileError.MissingManagedRuleId;
        if (!route.managedRuleIdValid(managed_id)) return CompileError.MissingManagedRuleId;
    }
    it = params.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (isIndexKey(key)) {
            const index = util.parseI64(value) orelse return CompileError.InvalidOperation;
            if (value != .integer or index < 0) return CompileError.InvalidOperation;
        } else if (util.eql(key, "selectorValue")) {
            switch (value) {
                .string => _ = try safeString(value),
                .array => |arr| {
                    if (arr.items.len == 0) return CompileError.InvalidOperation;
                    if (arr.items.len > MAX_SELECTOR_LIST) return CompileError.InvalidOperation;
                    for (arr.items) |item| _ = try safeString(item);
                },
                else => return CompileError.InvalidOperation,
            }
        } else {
            _ = try safeString(value);
        }
    }
}

fn isManagedRule(rule: util.Value) bool {
    const tag = util.getStr(rule, "tag") orelse return false;
    return util.startsWith(tag, route.MANAGED_PREFIX);
}

fn ruleIndexAt(rules: util.Value, index: i64) ?util.Value {
    if (!util.isArr(rules)) return null;
    if (index < 0 or index >= rules.array.items.len) return null;
    const rule = rules.array.items[@intCast(index)];
    return if (util.isObj(rule)) rule else null;
}

fn selectorTypeAllowed(name: []const u8) bool {
    return route.in(&route.SELECTOR_TYPES, name);
}

fn newRule(alloc: Allocator, op: util.Value) CompileError!util.Value {
    const params = util.get(op, "params") orelse return CompileError.InvalidOperation;
    const managed_id = util.getStr(params, "managedRuleId") orelse return CompileError.MissingManagedRuleId;
    if (!route.managedRuleIdValid(managed_id)) return CompileError.MissingManagedRuleId;
    var rule = util.objAlloc(alloc);
    try util.putStr(&rule, "tag", try route.managedTag(alloc, managed_id));
    try util.putStr(&rule, "type", "field");
    const selector_type = util.getStr(params, "selectorType") orelse return CompileError.UnsupportedSelector;
    if (!selectorTypeAllowed(selector_type)) return CompileError.UnsupportedSelector;
    const selector_value = util.get(params, "selectorValue") orelse return CompileError.InvalidOperation;
    try util.put(&rule, selector_type, selector_value);
    if (util.getStr(params, "outboundTag")) |outbound| {
        if (outbound.len > 0) try util.putStr(&rule, "outboundTag", outbound);
    }
    return rule;
}

/// `RouteMutationCompiler.compile()`: deep-copied mutated config (no host write).
pub fn compile(alloc: Allocator, config: util.Value, operations: []util.Value) CompileError!util.Value {
    if (!util.isObj(config)) return CompileError.NotAnObject;
    for (operations) |op| try validateOperation(op);
    var out = util.clone(alloc, config) catch return CompileError.OutOfMemory;
    var routing_ptr = out.object.getPtr("routing") orelse return CompileError.NoRouting;
    if (routing_ptr.* != .object) return CompileError.NoRouting;
    var rules_ptr = routing_ptr.object.getPtr("rules") orelse return CompileError.RulesNotList;
    if (rules_ptr.* != .array) return CompileError.RulesNotList;
    if (rules_ptr.array.items.len > MAX_RULES) return CompileError.TooManyRules;

    for (operations) |op| {
        const opname = util.getStr(op, "op") orelse return CompileError.UnsupportedOperation;
        const params = util.get(op, "params") orelse return CompileError.InvalidOperation;
        const rules = rules_ptr.*;
        if (util.eql(opname, "routingRule.insert")) {
            const position = util.getInt(params, "position") orelse @as(i64, @intCast(rules_ptr.array.items.len));
            if (position < 0 or position > @as(i64, @intCast(rules_ptr.array.items.len))) return CompileError.InsertPositionOutOfRange;
            const rule = try newRule(alloc, op);
            rules_ptr.array.insert(@intCast(position), rule) catch return CompileError.OutOfMemory;
        } else if (util.eql(opname, "routingRule.removeManaged")) {
            const index = util.getInt(params, "ruleIndex") orelse return CompileError.IndexOutOfRange;
            const rule = ruleIndexAt(rules, index) orelse return CompileError.IndexOutOfRange;
            if (!isManagedRule(rule)) return CompileError.RuleNotManaged;
            _ = rules_ptr.array.orderedRemove(@intCast(index));
        } else if (util.eql(opname, "routingRule.replaceManaged")) {
            const index = util.getInt(params, "ruleIndex") orelse return CompileError.IndexOutOfRange;
            const live = ruleIndexAt(rules, index) orelse return CompileError.IndexOutOfRange;
            if (!isManagedRule(live)) return CompileError.RuleNotManaged;
            if (util.getStr(params, "managedRuleId")) |requested| {
                if (route.managedRuleIdValid(requested)) {
                    const expected = try route.managedTag(alloc, requested);
                    const live_tag = util.getStr(live, "tag") orelse return CompileError.IdentityMismatch;
                    if (!util.eql(live_tag, expected)) return CompileError.IdentityMismatch;
                }
            }
            const selector_type = util.getStr(params, "selectorType") orelse return CompileError.UnsupportedSelector;
            if (!selectorTypeAllowed(selector_type)) return CompileError.UnsupportedSelector;
            const selector_value = util.get(params, "selectorValue") orelse return CompileError.InvalidOperation;
            // The live rule is a Value copy but .object storage is shared, so
            // mutating through a pointer into the array is authoritative.
            var rule_ptr = &rules_ptr.array.items[@intCast(index)];
            for (route.SELECTOR_TYPES) |key| _ = rule_ptr.object.orderedRemove(key);
            try rule_ptr.object.put(util.scratch(), selector_type, selector_value);
            if (util.getStr(params, "outboundTag")) |outbound| {
                if (outbound.len > 0) try rule_ptr.object.put(util.scratch(), "outboundTag", .{ .string = outbound });
            }
        } else if (util.eql(opname, "routingRule.moveManaged")) {
            const from_index = util.getInt(params, "fromIndex") orelse return CompileError.IndexOutOfRange;
            const to_index = util.getInt(params, "toIndex") orelse return CompileError.IndexOutOfRange;
            const rule = ruleIndexAt(rules, from_index) orelse return CompileError.IndexOutOfRange;
            if (!isManagedRule(rule)) return CompileError.RuleNotManaged;
            if (to_index < 0 or to_index > @as(i64, @intCast(rules_ptr.array.items.len))) return CompileError.MoveTargetOutOfRange;
            const moved = rules_ptr.array.orderedRemove(@intCast(from_index));
            rules_ptr.array.insert(@intCast(to_index), moved) catch return CompileError.OutOfMemory;
        } else {
            return CompileError.UnsupportedOperation;
        }
    }
    return out;
}

/// Compile from raw managed-config text (rejects invalid JSON).
pub fn compileText(alloc: Allocator, text: []const u8, operations: []util.Value) CompileError!util.Value {
    const parsed = util.parse(alloc, text) catch return CompileError.InvalidOperation;
    return compile(alloc, parsed.value, operations);
}

test "insert derives the deterministic managed tag and append position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try util.parse(a,
        \\{"routing":{"rules":[{"type":"field","domain":["user.example"],"outboundTag":"proxy"}]}}
    );
    const ops_json = try util.parse(a,
        \\[{"op":"routingRule.insert","managedScope":true,
        \\"params":{"managedRuleId":"rule-1","selectorType":"domain","selectorValue":["a.example"],"outboundTag":"direct"}}]
    );
    const compiled = try compile(a, parsed.value, ops_json.value.array.items);
    const rules = util.get(util.get(compiled, "routing").?, "rules").?;
    try std.testing.expectEqual(@as(usize, 2), rules.array.items.len);
    try std.testing.expect(util.startsWith(util.getStr(rules.array.items[1], "tag").?, "rill-managed-"));
    try std.testing.expectEqualStrings("direct", util.getStr(rules.array.items[1], "outboundTag").?);
}

test "operations may not touch a user rule" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try util.parse(a,
        \\{"routing":{"rules":[{"type":"field","domain":["user.example"],"outboundTag":"proxy"}]}}
    );
    const ops_json = try util.parse(a,
        \\[{"op":"routingRule.removeManaged","managedScope":true,"params":{"ruleIndex":0}}]
    );
    try std.testing.expectError(CompileError.RuleNotManaged, compile(a, parsed.value, ops_json.value.array.items));
}
