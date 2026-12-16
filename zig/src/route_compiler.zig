//! Apply-request validation and the constrained routing-rule compiler.
//! This is the native equivalent of route_executor.validate_apply_request /
//! RouteMutationCompiler. It never invokes a shell and never accepts a path,
//! command or arbitrary JSON patch from the request.
const std = @import("std");
const util = @import("util.zig");
const route = @import("route.zig");
const payload = @import("payload.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_OPERATIONS = 32;
pub const MAX_PARAMS = 8;
pub const MAX_RULES = 512;
pub const MAX_SELECTOR_LIST = 64;
pub const MAX_STRING = 4096;
pub const SELECTOR_FIELDS = [_][]const u8{ "domain", "ip", "port", "network", "protocol", "source" };
/// std.json's object map keeps the LAST duplicate key. Security documents must
/// reject ambiguity instead of hashing one interpretation while another parser
/// (or an auditor) saw a different one. Returns true for any duplicate key at
/// any nesting depth and errors for malformed/truncated JSON.
pub fn hasDuplicateKeys(alloc: Allocator, bytes: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = std.json.Scanner.initCompleteInput(a, bytes);
    defer scanner.deinit();
    const duplicate = try scanDuplicates(&scanner, a, 0);
    if (duplicate) return true;
    const end = try scanner.nextAlloc(a, .alloc_always);
    return end != .end_of_document;
}

fn scanDuplicates(scanner: *std.json.Scanner, alloc: Allocator, depth: usize) !bool {
    if (depth > 64) return error.NestingTooDeep;
    const token = try scanner.nextAlloc(alloc, .alloc_always);
    switch (token) {
        .object_begin => {
            var seen = std.StringHashMap(void).init(alloc);
            defer seen.deinit();
            while (true) {
                const key_token = try scanner.nextAlloc(alloc, .alloc_always);
                if (key_token == .object_end) break;
                const key = switch (key_token) {
                    .allocated_string => |s| s,
                    .string => |s| s,
                    else => return error.InvalidJson,
                };
                if (seen.contains(key)) return true;
                try seen.put(try alloc.dupe(u8, key), {});
                if (try scanDuplicates(scanner, alloc, depth + 1)) return true;
            }
            return false;
        },
        .array_begin => {
            while (true) {
                // Peek is unnecessary: an array end token is not a value.
                const peek = try scanner.peekNextTokenType();
                if (peek == .array_end) {
                    _ = try scanner.nextAlloc(alloc, .alloc_always);
                    break;
                }
                if (try scanDuplicates(scanner, alloc, depth + 1)) return true;
            }
            return false;
        },
        .object_end, .array_end, .end_of_document => return error.InvalidJson,
        else => return false,
    }
}

const REQUEST_KEYS = [_][]const u8{
    "schemaVersion",           "recommendationId",    "createdAtEpochSeconds", "expiresAtEpochSeconds",
    "configurationGeneration", "executionEpoch",      "sourceConfigSha256",    "planSha256",
    "recommendationType",      "semanticFingerprint", "policySnapshotDigest",  "applyType",
    "mode",                    "effectiveStage",      "releaseSnapshot",       "operations",
    "requestSha256",
};

fn in(list: []const []const u8, value: []const u8) bool {
    return route.in(list, value);
}

fn isSha(v: ?util.Value) bool {
    const value = v orelse return false;
    if (value != .string) return false;
    const s = value.string;
    if (s.len != 64) return false;
    for (s) |c| if (std.ascii.toLower(c) != c or !std.ascii.isHex(c)) return false;
    return true;
}

fn isId(v: ?util.Value) bool {
    const value = v orelse return false;
    return value == .string and route.managedRuleIdValid(value.string);
}

fn safeString(v: util.Value) ?[]const u8 {
    const s = switch (v) {
        .string => |text| text,
        else => return null,
    };
    if (s.len == 0 or s.len > MAX_STRING or s[0] == '/') return null;
    const safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:,/@+";
    for (s) |c| if (std.mem.indexOfScalar(u8, safe, c) == null) return null;
    return s;
}

fn hasOnlyKeys(v: util.Value, allowed: []const []const u8) bool {
    if (!util.isObj(v)) return false;
    var it = v.object.iterator();
    while (it.next()) |e| if (!in(allowed, e.key_ptr.*)) return false;
    return true;
}

fn intField(req: util.Value, key: []const u8) ?i64 {
    return util.getInt(req, key);
}

fn validateIndex(params: util.Value, key: []const u8, required: bool) ?[]const u8 {
    const value = util.get(params, key) orelse {
        if (required) return "missing required operation parameter";
        return null;
    };
    const i = switch (value) {
        .integer => |integer| integer,
        else => return "index must be a non-negative integer",
    };
    if (i < 0) return "index must be a non-negative integer";
    return null;
}

fn validateSelector(params: util.Value) ?[]const u8 {
    const selector_type = util.getStr(params, "selectorType") orelse return "selectorType required";
    if (!in(&SELECTOR_FIELDS, selector_type)) return "unsupported selectorType";
    const value = util.get(params, "selectorValue") orelse return "selectorValue required";
    switch (value) {
        .string => |s| if (safeString(value) == null or s.len == 0) return "unsafe selectorValue",
        .array => |arr| {
            if (arr.items.len == 0 or arr.items.len > MAX_SELECTOR_LIST) return "selectorValue list invalid";
            for (arr.items) |item| if (safeString(item) == null) return "unsafe selectorValue";
        },
        else => return "selectorValue must be a string or non-empty list",
    }
    return null;
}

pub fn validateOperation(op: util.Value) ?[]const u8 {
    const op_keys = [_][]const u8{ "op", "managedScope", "params" };
    if (!hasOnlyKeys(op, &op_keys)) return "unknown operation field";
    const name = util.getStr(op, "op") orelse return "unsupported operation";
    if (!in(&route.ALLOWED_OPS, name)) return "unsupported operation";
    if ((util.getBool(op, "managedScope") orelse false) != true) return "operation must be managedScope";
    const params_v = util.get(op, "params") orelse return "operation params must be an object";
    const params = params_v;
    if (!util.isObj(params)) return "operation params must be an object";
    if (params.object.count() > MAX_PARAMS) return "operation has too many params";
    const allowed = if (util.eql(name, "routingRule.insert"))
        &[_][]const u8{ "managedRuleId", "position", "selectorType", "selectorValue", "outboundTag" }
    else if (util.eql(name, "routingRule.removeManaged"))
        &[_][]const u8{"ruleIndex"}
    else if (util.eql(name, "routingRule.replaceManaged"))
        &[_][]const u8{ "managedRuleId", "ruleIndex", "selectorType", "selectorValue", "outboundTag" }
    else
        &[_][]const u8{ "fromIndex", "toIndex" };
    if (!hasOnlyKeys(params, allowed)) return "unsafe operation params";

    if (util.eql(name, "routingRule.insert") or util.eql(name, "routingRule.replaceManaged")) {
        if (!route.managedRuleIdValid(util.getStr(params, "managedRuleId") orelse ""))
            return "managedRuleId required";
        if (validateIndex(params, "position", false)) |m| return m;
        if (validateSelector(params)) |m| return m;
    }
    if (util.eql(name, "routingRule.removeManaged") or util.eql(name, "routingRule.replaceManaged")) {
        if (validateIndex(params, "ruleIndex", true)) |m| return m;
    }
    if (util.eql(name, "routingRule.moveManaged")) {
        if (validateIndex(params, "fromIndex", true)) |m| return m;
        if (validateIndex(params, "toIndex", true)) |m| return m;
    }
    if (util.get(params, "outboundTag")) |outbound| {
        if (safeString(outbound) == null) return "unsafe outboundTag";
    }
    return null;
}

/// Mirrors validate_apply_request. Returns a stable, bounded rejection reason
/// instead of throwing away the caller's ability to emit the old error shape.
pub fn validateRequest(alloc: Allocator, req: util.Value, now: i64) ?[]const u8 {
    _ = alloc;
    if (!util.isObj(req)) return "apply request must be an object";
    if (!hasOnlyKeys(req, &REQUEST_KEYS)) return "apply request has unknown fields";
    for (REQUEST_KEYS) |key| if (util.get(req, key) == null) return "apply request missing required field";
    if (intField(req, "schemaVersion") != 2) return "apply request schemaVersion != 2";
    if (!isId(util.get(req, "recommendationId"))) return "invalid recommendationId";
    _ = intField(req, "createdAtEpochSeconds") orelse return "apply request missing timestamps";
    const expires = intField(req, "expiresAtEpochSeconds") orelse return "apply request missing timestamps";
    if (now > expires) return "apply request expired";
    if ((intField(req, "configurationGeneration") orelse -1) < 0) return "invalid configurationGeneration";
    if ((intField(req, "executionEpoch") orelse -1) < 0) return "invalid executionEpoch";
    if (!in(&route.RECOMMENDATION_TYPES, util.getStr(req, "recommendationType") orelse "")) return "invalid recommendationType";
    if (!isId(util.get(req, "semanticFingerprint"))) return "invalid semanticFingerprint";
    if (!isSha(util.get(req, "policySnapshotDigest"))) return "invalid policySnapshotDigest";
    inline for (.{ "sourceConfigSha256", "planSha256", "requestSha256" }) |key| {
        if (!isSha(util.get(req, key))) return "invalid " ++ key;
    }
    const apply_type = util.getStr(req, "applyType") orelse return "invalid applyType";
    if (!util.eql(apply_type, "manual") and !util.eql(apply_type, "auto")) return "invalid applyType";
    if (!in(&policy_modes, util.getStr(req, "mode") orelse "")) return "invalid mode";
    if (!in(&route_stages, util.getStr(req, "effectiveStage") orelse "")) return "invalid effectiveStage";

    const snapshot = util.get(req, "releaseSnapshot") orelse return "invalid releaseSnapshot";
    const feature_keys = [_][]const u8{ "routeAssist", "boundedAuto" };
    if (!hasOnlyKeys(snapshot, &feature_keys)) return "invalid releaseSnapshot";
    const entry_keys = [_][]const u8{ "supported", "released" };
    for (feature_keys) |feature| {
        const entry = util.get(snapshot, feature) orelse return "invalid releaseSnapshot";
        if (!hasOnlyKeys(entry, &entry_keys)) return "invalid releaseSnapshot";
        if (util.getBool(entry, "supported") == null or util.getBool(entry, "released") == null)
            return "invalid releaseSnapshot";
    }
    const ops = util.get(req, "operations") orelse return "apply request has no operations";
    if (!util.isArr(ops) or ops.array.items.len == 0) return "apply request has no operations";
    if (ops.array.items.len > MAX_OPERATIONS) return "apply request has too many operations";
    for (ops.array.items) |op| if (validateOperation(op)) |m| return m;
    return null;
}

const policy_modes = [_][]const u8{ "normal", "observe-only", "safe-disabled" };
const route_stages = [_][]const u8{ "observe", "assist", "auto", "disabled" };

pub fn checkRequestDigest(alloc: Allocator, req: util.Value) bool {
    const want = util.getStr(req, "requestSha256") orelse return false;
    const got = payload.requestDigest(alloc, req) catch return false;
    defer alloc.free(got);
    return std.mem.eql(u8, got, want);
}

fn managed(rule: util.Value) bool {
    if (!util.isObj(rule)) return false;
    const tag = util.getStr(rule, "tag") orelse return false;
    return std.mem.startsWith(u8, tag, route.MANAGED_PREFIX);
}

fn rulesMut(config: util.Value) !*std.json.Array {
    const routing_v = config.object.getPtr("routing") orelse return error.Contract;
    if (!util.isObj(routing_v.*)) return error.Contract;
    const rules_v = routing_v.object.getPtr("rules") orelse return error.Contract;
    if (!util.isArr(rules_v.*)) return error.Contract;
    if (rules_v.array.items.len > MAX_RULES) return error.Contract;
    return &rules_v.array;
}

fn managedIndex(rules: *std.json.Array, index: i64) !usize {
    if (index < 0 or index >= rules.items.len) return error.Contract;
    const idx: usize = @intCast(index);
    if (!managed(rules.items[idx])) return error.Contract;
    return idx;
}

fn newRule(alloc: Allocator, op: util.Value) !util.Value {
    const params = util.get(op, "params").?;
    const id = util.getStr(params, "managedRuleId") orelse return error.Contract;
    const tag = try route.managedTag(alloc, id);
    var rule = util.objAlloc(alloc);
    try util.putStr(&rule, "tag", tag);
    try util.putStr(&rule, "type", "field");
    const selector_type = util.getStr(params, "selectorType") orelse return error.Contract;
    if (!in(&SELECTOR_FIELDS, selector_type)) return error.Contract;
    try rule.object.put(util.scratch(), selector_type, util.get(params, "selectorValue").?);
    if (util.get(params, "outboundTag")) |outbound| try util.put(&rule, "outboundTag", outbound);
    return rule;
}

/// Compile all operations against a deep copy and return the mutated value.
pub fn compile(alloc: Allocator, config: util.Value, operations: util.Value) !util.Value {
    const old_scratch = util.setScratch(alloc);
    defer _ = util.setScratch(old_scratch);
    const out = try util.clone(alloc, config);
    const rules = try rulesMut(out);
    for (operations.array.items) |op| {
        if (validateOperation(op)) |_| return error.Contract;
        const name = util.getStr(op, "op").?;
        const params = util.get(op, "params").?;
        if (util.eql(name, "routingRule.insert")) {
            const position = util.getInt(params, "position") orelse @as(i64, @intCast(rules.items.len));
            if (position < 0 or position > rules.items.len) return error.Contract;
            try rules.insert(@intCast(position), try newRule(alloc, op));
        } else if (util.eql(name, "routingRule.removeManaged")) {
            const idx = try managedIndex(rules, util.getInt(params, "ruleIndex").?);
            _ = rules.orderedRemove(idx);
        } else if (util.eql(name, "routingRule.replaceManaged")) {
            const idx = try managedIndex(rules, util.getInt(params, "ruleIndex").?);
            const rule = &rules.items[idx];
            const expected = try route.managedTag(alloc, util.getStr(params, "managedRuleId").?);
            if (!std.mem.eql(u8, util.getStr(rule.*, "tag") orelse "", expected)) return error.Contract;
            for (SELECTOR_FIELDS) |field| _ = rule.object.orderedRemove(field);
            const selector_type = util.getStr(params, "selectorType") orelse return error.Contract;
            if (!in(&SELECTOR_FIELDS, selector_type)) return error.Contract;
            try rule.object.put(alloc, selector_type, util.get(params, "selectorValue").?);
            if (util.get(params, "outboundTag")) |outbound| try util.put(rule, "outboundTag", outbound);
        } else if (util.eql(name, "routingRule.moveManaged")) {
            const from = try managedIndex(rules, util.getInt(params, "fromIndex").?);
            const to = util.getInt(params, "toIndex").?;
            if (to < 0 or to > rules.items.len) return error.Contract;
            const rule = rules.orderedRemove(from);
            const destination: usize = @min(@as(usize, @intCast(to)), rules.items.len);
            try rules.insert(destination, rule);
        } else return error.Contract;
    }
    return out;
}

pub fn compiledBytes(alloc: Allocator, config: util.Value, operations: util.Value) ![]u8 {
    const out = try compile(alloc, config, operations);
    return util.canonicalAlloc(alloc, out);
}
