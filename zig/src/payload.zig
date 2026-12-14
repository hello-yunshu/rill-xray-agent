//! Secret-free payload projections (allowlists, redaction, digest anchors).
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;

pub const PayloadError = error{
    Invalid,
    ConfigProhibited,
    TransportProhibited,
    ForbiddenMaterial,
    OutOfMemory,
};

pub const ALLOWED_PAYLOAD_KEYS = [_][]const u8{ "decisionId", "capability", "modelGeneration", "createdAtEpochSeconds" };
pub const XRAY_CONFIG_SIGNATURES = [_][]const u8{ "inbounds", "outbounds", "routing", "policy", "dns", "stats", "reverse" };
pub const FORBIDDEN_SUBSTRINGS = [_][]const u8{ "-----BEGIN ", "vless://", "vmess://", "trojan://", "ssh://", "privateKey", "publicKey", "shortId", "token" };
pub const ROOT_RESULT_ALLOWLIST = [_][]const u8{
    "status",                       "outcome",
    "ok",                           "returnCode",
    "outputSha256",                 "configurationGeneration",
    "nextConfigurationGeneration",  "startedAtEpochSeconds",
    "finishedAtEpochSeconds",       "updatedAtEpochSeconds",
    "routeAssistAllowed",           "autoReapplyAllowed",
    "observed",                     "matched",
};
pub const DOCTOR_FEEDBACK_OUTCOMES = [_][]const u8{ "resolved", "not-resolved", "not-applicable" };
pub const DOCTOR_FEEDBACK_BOOLS = [_][]const u8{ "helpful", "diagnosisCorrect" };
pub const ROUTE_OP_ALLOWLIST = [_][]const u8{
    "routingRule.insert", "routingRule.removeManaged", "routingRule.replaceManaged", "routingRule.moveManaged",
};

fn in(arr: []const []const u8, v: []const u8) bool {
    for (arr) |x| if (util.eql(x, v)) return true;
    return false;
}

fn containsForbidden(text: []const u8) bool {
    for (FORBIDDEN_SUBSTRINGS) |token| {
        var j: usize = 0;
        while (j + token.len <= text.len) : (j += 1) {
            var ok = true;
            for (token, 0..) |c, k| {
                if (std.ascii.toLower(text[j + k]) != std.ascii.toLower(c)) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
    }
    return false;
}

fn containsSignature(text: []const u8) bool {
    for (XRAY_CONFIG_SIGNATURES) |sig| if (std.mem.indexOf(u8, text, sig) != null) return true;
    return false;
}

fn isVless(v: util.Value) bool {
    return switch (v) {
        .string => |x| util.startsWith(x, "vless://"),
        else => false,
    };
}

/// validate_and_sanitize_doctor_feedback
pub fn sanitizeDoctorFeedback(alloc: Allocator, payload: util.Value) !util.Value {
    if (!util.isObj(payload)) return PayloadError.Invalid;
    var out = util.objAlloc(alloc);
    var it = payload.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (in(&XRAY_CONFIG_SIGNATURES, key)) return PayloadError.ConfigProhibited;
        if (in(&DOCTOR_FEEDBACK_BOOLS, key)) {
            if (!util.isBool(val)) return PayloadError.Invalid;
            try out.object.put(util.scratch(), key, val);
            continue;
        }
        if (util.eql(key, "outcome")) {
            const s = util.getStr(payload, key) orelse return PayloadError.Invalid;
            if (!in(&DOCTOR_FEEDBACK_OUTCOMES, s)) return PayloadError.Invalid;
            try out.object.put(util.scratch(), key, val);
            continue;
        }
        if (in(&ALLOWED_PAYLOAD_KEYS, key)) {
            if (isVless(val)) return PayloadError.TransportProhibited;
            try out.object.put(util.scratch(), key, val);
            continue;
        }
        return PayloadError.Invalid;
    }
    return out;
}

/// sanitize_payload
pub fn sanitizePayload(alloc: Allocator, payload: util.Value) !util.Value {
    if (!util.isObj(payload)) return PayloadError.Invalid;
    var out = util.objAlloc(alloc);
    var it = payload.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (in(&XRAY_CONFIG_SIGNATURES, key)) return PayloadError.ConfigProhibited;
        if (in(&ALLOWED_PAYLOAD_KEYS, key)) {
            if (isVless(val)) return PayloadError.TransportProhibited;
            try out.object.put(util.scratch(), key, val);
            continue;
        }
        if (util.eql(key, "terminalPayload")) {
            try out.object.put(util.scratch(), key, try util.redact(alloc, val, key));
        }
    }
    const redacted = try util.redact(alloc, out, "");
    // Python: `sig in d` on a dict checks KEYS only.
    var rit = redacted.object.iterator();
    while (rit.next()) |e| {
        if (in(&XRAY_CONFIG_SIGNATURES, e.key_ptr.*)) return PayloadError.ConfigProhibited;
    }
    return redacted;
}

/// sanitize_root_result
pub fn sanitizeRootResult(alloc: Allocator, result: util.Value) !util.Value {
    if (!util.isObj(result)) return PayloadError.Invalid;
    var out = util.objAlloc(alloc);
    var it = result.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (!in(&ROOT_RESULT_ALLOWLIST, key)) continue;
        switch (val) {
            .bool => try out.object.put(util.scratch(), key, val),
            .integer => try out.object.put(util.scratch(), key, val),
            .string => |s| {
                if (containsForbidden(s)) return PayloadError.ForbiddenMaterial;
                if (containsSignature(s)) return PayloadError.ForbiddenMaterial;
                try out.object.put(util.scratch(), key, val);
            },
            else => return PayloadError.Invalid,
        }
    }
    return out;
}

/// sanitize_route_plan_meta
pub fn sanitizeRoutePlanMeta(alloc: Allocator, plan: util.Value) !util.Value {
    if (!util.isObj(plan)) return PayloadError.Invalid;
    if ((util.getInt(plan, "schemaVersion") orelse 0) != 1) return PayloadError.Invalid;
    for ([_][]const u8{ "recommendationId", "planSha256", "sourceConfigSha256" }) |key| {
        const v = util.getStr(plan, key) orelse return PayloadError.Invalid;
        if (v.len == 0) return PayloadError.Invalid;
    }
    const ops = util.get(plan, "operations") orelse return PayloadError.Invalid;
    if (!util.isArr(ops)) return PayloadError.Invalid;
    var kinds = util.arrAlloc(alloc);
    for (ops.array.items) |op| {
        if (!util.isObj(op)) return PayloadError.Invalid;
        const name = util.getStr(op, "op") orelse return PayloadError.Invalid;
        if (!in(&ROUTE_OP_ALLOWLIST, name)) return PayloadError.Invalid;
        if ((util.getBool(op, "managedScope") orelse false) != true) return PayloadError.Invalid;
        try util.append(&kinds, .{ .string = name });
    }
    // json.dumps(plan, sort_keys=True).lower() forbidden-token scan.
    const dumped = try util.pyJsonDumps(alloc, plan);
    if (containsForbidden(dumped)) return PayloadError.ForbiddenMaterial;
    // sorted(set(kinds))
    std.mem.sort(util.Value, kinds.array.items, {}, struct {
        fn lt(_: void, a: util.Value, b: util.Value) bool {
            return std.mem.lessThan(u8, a.string, b.string);
        }
    }.lt);
    var unique = util.arrAlloc(alloc);
    var last: ?[]const u8 = null;
    for (kinds.array.items) |k| {
        if (last) |l| if (util.eql(l, k.string)) continue;
        try util.append(&unique, k);
        last = k.string;
    }
    var ops_digest_obj = util.objAlloc(alloc);
    try util.put(&ops_digest_obj, "operations", ops);
    const ops_digest = try util.digestHex(alloc, ops_digest_obj);

    var out = util.objAlloc(alloc);
    try util.putInt(&out, "schemaVersion", 1);
    try out.object.put(util.scratch(), "recommendationId", util.get(plan, "recommendationId").?);
    try out.object.put(util.scratch(), "planSha256", util.get(plan, "planSha256").?);
    try out.object.put(util.scratch(), "sourceConfigSha256", util.get(plan, "sourceConfigSha256").?);
    try util.put(&out, "configurationGeneration", util.get(plan, "configurationGeneration") orelse .null);
    try util.put(&out, "risk", util.get(plan, "risk") orelse .null);
    try util.put(&out, "reasonCode", util.get(plan, "reasonCode") orelse .null);
    try util.put(&out, "createdAtEpochSeconds", util.get(plan, "createdAtEpochSeconds") orelse .null);
    try util.put(&out, "expiresAtEpochSeconds", util.get(plan, "expiresAtEpochSeconds") orelse .null);
    try util.putInt(&out, "operationCount", @intCast(ops.array.items.len));
    try util.put(&out, "operationKinds", unique);
    try util.putStr(&out, "operationsDigest", try alloc.dupe(u8, &ops_digest));
    return out;
}

/// route_executor.request_digest: SHA-256 over the request without requestSha256.
pub fn requestDigest(alloc: Allocator, request: util.Value) ![]u8 {
    var body = util.objAlloc(alloc);
    var it = request.object.iterator();
    while (it.next()) |e| {
        if (util.eql(e.key_ptr.*, "requestSha256")) continue;
        try body.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
    }
    return util.digestAlloc(alloc, body);
}
