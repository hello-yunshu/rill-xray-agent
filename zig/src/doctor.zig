//! Deterministic, advisory-only Doctor (engine generation 2).
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;
pub const ENGINE_GENERATION: i64 = 2;
pub const DEFAULT_FRESHNESS: i64 = 600;
pub const DEFAULT_WINDOW: i64 = 600;
pub const CLOCK_SKEW: i64 = 60;

pub const Rec = struct {
    code: []const u8,
    priority: []const u8,
    risk: []const u8,
    requires_root: bool,
    reversible: bool,
    reason_code: []const u8,
};

pub const RECOMMENDATIONS = [_]Rec{
    .{ .code = "CHECK_XRAY_VALIDATION", .priority = "high", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "XRAY_VALIDATION_FAILED" },
    .{ .code = "CHECK_NGINX_VALIDATION", .priority = "high", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "NGINX_VALIDATION_FAILED" },
    .{ .code = "CHECK_RECENT_XRAY_CHANGE", .priority = "high", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "XRAY_VALIDATION_FAILED_AFTER_CHANGE" },
    .{ .code = "CHECK_RECENT_NGINX_CHANGE", .priority = "high", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "NGINX_VALIDATION_FAILED_AFTER_CHANGE" },
    .{ .code = "CHECK_XRAY_SERVICE", .priority = "medium", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "XRAY_SERVICE_DOWN" },
    .{ .code = "CHECK_NGINX_SERVICE", .priority = "medium", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "NGINX_SERVICE_DOWN" },
    .{ .code = "CHECK_HOST_SERVICES", .priority = "high", .risk = "low", .requires_root = false, .reversible = true, .reason_code = "BOTH_SERVICES_DOWN" },
    .{ .code = "SAFE_INSPECTION", .priority = "high", .risk = "low", .requires_root = true, .reversible = false, .reason_code = "UNSAFE_PATH" },
    .{ .code = "RUN_RECOVERY", .priority = "high", .risk = "low", .requires_root = true, .reversible = false, .reason_code = "RECOVERY_REQUIRED" },
};

pub const Doctor = struct {
    alloc: Allocator,
    observation: ?util.Value,
    events: util.Value,
    health: util.Value,
    clock: ?i64,
    freshness: i64,
    window: i64,
    timeline_status: []const u8,

    pub fn init(alloc: Allocator, observation: ?util.Value, events: util.Value, health: util.Value, clock: ?i64, timeline_status: []const u8) Doctor {
        return .{
            .alloc = alloc,
            .observation = observation,
            .events = events,
            .health = health,
            .clock = clock,
            .freshness = DEFAULT_FRESHNESS,
            .window = DEFAULT_WINDOW,
            .timeline_status = if (util.eql(timeline_status, "missing") or util.eql(timeline_status, "corrupt") or util.eql(timeline_status, "available")) timeline_status else "available",
        };
    }

    fn now(self: *Doctor) i64 {
        return self.clock orelse util.nowSeconds();
    }

    fn capturedAt(self: *Doctor) ?i64 {
        const o = self.observation orelse return null;
        const v = util.getInt(o, "capturedAtEpochSeconds") orelse return null;
        if (v <= 0) return null;
        return v;
    }

    fn observationStatus(self: *Doctor) []const u8 {
        if (self.observation == null) return "missing";
        const captured = self.capturedAt() orelse return "invalid";
        const current = self.now();
        if (captured > current + CLOCK_SKEW) return "invalid";
        if (current - captured > self.freshness) return "stale";
        return "fresh";
    }

    fn configPresent(self: *Doctor, component: []const u8) bool {
        const o = self.observation orelse return false;
        const key = if (util.eql(component, "xray")) "xrayConfig" else if (util.eql(component, "nginx")) "nginxConfig" else "installConfig";
        const entry = util.get(o, key) orelse return false;
        if (!util.isObj(entry)) return false;
        return util.getBool(entry, "present") orelse false;
    }

    fn validationOk(self: *Doctor, component: []const u8) ?bool {
        const o = self.observation orelse return null;
        const key = if (util.eql(component, "xray")) "xrayValidation" else "nginxValidation";
        const entry = util.get(o, key) orelse return null;
        if (!util.isObj(entry)) return null;
        return util.getBool(entry, "ok");
    }

    fn serviceOk(self: *Doctor, component: []const u8) ?bool {
        const o = self.observation orelse return null;
        const services = util.get(o, "services") orelse return null;
        if (!util.isObj(services)) return null;
        const entry = util.get(services, component) orelse return null;
        if (!util.isObj(entry)) return null;
        return util.getBool(entry, "ok");
    }

    fn unsafePath(self: *Doctor) bool {
        const o = self.observation orelse return false;
        for ([_][]const u8{ "xrayConfig", "nginxConfig", "installConfig" }) |key| {
            const entry = util.get(o, key) orelse continue;
            if (!util.isObj(entry)) continue;
            if ((util.getBool(entry, "present") orelse false) and (util.getBool(entry, "safe") orelse true) == false) return true;
        }
        return false;
    }

    fn required(self: *Doctor, component: []const u8) bool {
        return self.configPresent(component);
    }

    fn changeRecent(self: *Doctor, component: []const u8, kind: []const u8) bool {
        const obs_at = self.capturedAt() orelse return false;
        const wanted = std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ component, kind }) catch return false;
        for (self.events.array.items) |e| {
            const et = util.getStr(e, "eventType") orelse continue;
            if (!util.eql(et, wanted)) continue;
            const at = util.getInt(e, "capturedAtEpochSeconds") orelse continue;
            if (at <= 0) continue;
            if (at <= obs_at and obs_at - at <= self.window) return true;
        }
        return false;
    }

    fn allRequiredHealthy(self: *Doctor) bool {
        if (!util.eql(self.observationStatus(), "fresh")) return false;
        if (self.unsafePath()) return false;
        for ([_][]const u8{ "xray", "nginx" }) |c| {
            if (!self.required(c)) continue;
            if (self.validationOk(c) != true) return false;
            if (self.serviceOk(c) != true) return false;
        }
        return true;
    }

    fn insufficientList(self: *Doctor) !util.Value {
        var out = util.arrAlloc(self.alloc);
        for ([_][]const u8{ "xray", "nginx" }) |c| {
            if (!self.required(c)) continue;
            const cap = capitalize(c);
            if (self.validationOk(c) == null) try util.append(&out, .{ .string = try std.fmt.allocPrint(self.alloc, "{s} validation evidence missing", .{cap}) });
            if (self.serviceOk(c) == null) try util.append(&out, .{ .string = try std.fmt.allocPrint(self.alloc, "{s} service evidence missing", .{cap}) });
        }
        return out;
    }

    fn timelineLimitation(self: *Doctor) !util.Value {
        var out = util.arrAlloc(self.alloc);
        if (!util.eql(self.timeline_status, "available")) {
            try util.append(&out, .{ .string = try std.fmt.allocPrint(self.alloc, "recent historical correlation unavailable (timeline {s})", .{self.timeline_status}) });
        }
        return out;
    }

    fn newestEventSequence(self: *Doctor) ?i64 {
        var best: ?i64 = null;
        for (self.events.array.items) |e| {
            if (util.getInt(e, "sequence")) |s| {
                if (best == null or s > best.?) best = s;
            }
        }
        return best;
    }

    fn evidenceDigest(self: *Doctor) ![64]u8 {
        var parts = std.array_list.Managed([]const u8).init(self.alloc);
        if (self.observation) |o| {
            try parts.append(try std.fmt.allocPrint(self.alloc, "observedAt={s}", .{try util.pyStrAlloc(self.alloc, util.get(o, "capturedAtEpochSeconds") orelse .null)}));
            for ([_][]const u8{ "xrayConfig", "nginxConfig", "installConfig" }) |key| {
                const entry = util.get(o, key) orelse util.objAlloc(self.alloc);
                if (!util.isObj(entry)) continue;
                for ([_][]const u8{ "sha256", "treeSha256", "safe", "present", "files", "size" }) |field| {
                    if (util.get(entry, field)) |v| {
                        try parts.append(try std.fmt.allocPrint(self.alloc, "{s}.{s}={s}", .{ key, field, try util.pyStrAlloc(self.alloc, v) }));
                    }
                }
            }
            for ([_][]const u8{ "xrayValidation", "nginxValidation" }) |key| {
                const entry = util.get(o, key) orelse util.objAlloc(self.alloc);
                if (!util.isObj(entry)) continue;
                for ([_][]const u8{ "ok", "returnCode" }) |field| {
                    if (util.get(entry, field)) |v| {
                        try parts.append(try std.fmt.allocPrint(self.alloc, "{s}.{s}={s}", .{ key, field, try util.pyStrAlloc(self.alloc, v) }));
                    }
                }
            }
            const services = util.get(o, "services") orelse util.objAlloc(self.alloc);
            for ([_][]const u8{ "xray", "nginx" }) |key| {
                const entry = util.get(services, key) orelse util.objAlloc(self.alloc);
                if (!util.isObj(entry)) continue;
                if (util.get(entry, "ok")) |v| {
                    try parts.append(try std.fmt.allocPrint(self.alloc, "services.{s}.ok={s}", .{ key, try util.pyStrAlloc(self.alloc, v) }));
                }
            }
        }
        try parts.append(try std.fmt.allocPrint(self.alloc, "observationStatus={s}", .{self.observationStatus()}));
        try parts.append(try std.fmt.allocPrint(self.alloc, "timelineStatus={s}", .{self.timeline_status}));
        for (self.events.array.items) |e| {
            try parts.append(try std.fmt.allocPrint(self.alloc, "event:{s}:{s}", .{
                try util.pyStrAlloc(self.alloc, util.get(e, "eventId") orelse .null),
                try util.pyStrAlloc(self.alloc, util.get(e, "sequence") orelse .null),
            }));
        }
        var arr = util.arrAlloc(self.alloc);
        for (parts.items) |p| try util.append(&arr, .{ .string = p });
        var o = util.objAlloc(self.alloc);
        try util.put(&o, "evidence", arr);
        return util.digestHex(self.alloc, o);
    }

    fn result(
        self: *Doctor,
        status: []const u8,
        severity: []const u8,
        code: []const u8,
        confidence: []const u8,
        facts: util.Value,
        inferences: util.Value,
        rec_codes: util.Value,
        limitations: util.Value,
        summary: []const u8,
    ) !util.Value {
        const evidence_digest = try self.evidenceDigest();
        var id_arr = util.arrAlloc(self.alloc);
        try util.append(&id_arr, .{ .string = try std.fmt.allocPrint(self.alloc, "{d}", .{ENGINE_GENERATION}) });
        try util.append(&id_arr, .{ .string = try self.alloc.dupe(u8, &evidence_digest) });
        try util.append(&id_arr, .{ .string = code });
        const diagnosis_id = try util.digestHex(self.alloc, id_arr);
        var recs = util.arrAlloc(self.alloc);
        for (rec_codes.array.items) |rcv| {
            const rc = rcv.string;
            for (RECOMMENDATIONS) |catalog| {
                if (util.eql(catalog.code, rc)) {
                    var r = util.objAlloc(self.alloc);
                    try util.putStr(&r, "priority", catalog.priority);
                    try util.putStr(&r, "risk", catalog.risk);
                    try util.putBool(&r, "requiresRoot", catalog.requires_root);
                    try util.putBool(&r, "reversible", catalog.reversible);
                    try util.putBool(&r, "executionAllowed", false);
                    try util.putStr(&r, "reasonCode", catalog.reason_code);
                    try util.putStr(&r, "code", catalog.code);
                    try util.append(&recs, r);
                }
            }
        }
        var evidence = util.objAlloc(self.alloc);
        try util.putStr(&evidence, "observationStatus", self.observationStatus());
        try util.putStr(&evidence, "timelineStatus", self.timeline_status);
        if (self.capturedAt()) |c| try util.putInt(&evidence, "observationCapturedAtEpochSeconds", c) else try util.put(&evidence, "observationCapturedAtEpochSeconds", .null);
        try util.putInt(&evidence, "correlationWindowSeconds", self.window);
        if (self.newestEventSequence()) |s| try util.putInt(&evidence, "newestEventSequence", s) else try util.put(&evidence, "newestEventSequence", .null);

        var out = util.objAlloc(self.alloc);
        try util.putInt(&out, "schemaVersion", 1);
        try util.putStr(&out, "diagnosisId", try self.alloc.dupe(u8, &diagnosis_id));
        try util.putInt(&out, "engineGeneration", ENGINE_GENERATION);
        try util.putStr(&out, "status", status);
        try util.putStr(&out, "severity", severity);
        try util.putStr(&out, "diagnosisCode", code);
        try util.putStr(&out, "confidenceBand", confidence);
        try util.putStr(&out, "summary", summary);
        try util.put(&out, "facts", facts);
        try util.put(&out, "inferences", inferences);
        try util.put(&out, "recommendations", recs);
        try util.put(&out, "limitations", limitations);
        try util.put(&out, "evidence", evidence);
        try util.putStr(&out, "evidenceDigest", try self.alloc.dupe(u8, &evidence_digest));
        try util.putBool(&out, "canApply", false);
        return out;
    }

    fn strArr(self: *Doctor, items: []const []const u8) !util.Value {
        var arr = util.arrAlloc(self.alloc);
        for (items) |s| try util.append(&arr, .{ .string = s });
        return arr;
    }

    pub fn diagnose(self: *Doctor) !util.Value {
        // 1 recovery required
        if (!(util.getBool(self.health, "canRecommend") orelse false)) {
            return self.result("degraded", "high", "RECOVERY_REQUIRED", "high",
                try self.strArr(&[_][]const u8{"Rill internal recovery is required before advisory diagnosis."}),
                try self.strArr(&[_][]const u8{"Recommendations are suppressed until Runtime recovery completes."}),
                try self.strArr(&[_][]const u8{"RUN_RECOVERY"}),
                try self.strArr(&[_][]const u8{"Rill internal recovery is required."}),
                "Runtime recovery is required before diagnosis; no advisory action is available.");
        }
        // 2 missing
        if (util.eql(self.observationStatus(), "missing")) {
            return self.result("insufficient-evidence", "info", "MISSING_OBSERVATION", "insufficient-evidence",
                try self.strArr(&[_][]const u8{"No current safe observation is available."}),
                try self.strArr(&[_][]const u8{}), try self.strArr(&[_][]const u8{}),
                try self.strArr(&[_][]const u8{"Diagnosis is impossible without a current observation."}),
                "No recent observation is available to diagnose.");
        }
        // 3 invalid time
        if (util.eql(self.observationStatus(), "invalid")) {
            return self.result("insufficient-evidence", "info", "INVALID_OBSERVATION_TIME", "insufficient-evidence",
                try self.strArr(&[_][]const u8{"The observation timestamp is missing or in the future."}),
                try self.strArr(&[_][]const u8{}), try self.strArr(&[_][]const u8{}),
                try self.strArr(&[_][]const u8{"The observation cannot be used as current evidence."}),
                "The observation timestamp is invalid; evidence is insufficient.");
        }
        // 4 stale
        if (util.eql(self.observationStatus(), "stale")) {
            const fact = try std.fmt.allocPrint(self.alloc, "The observation is older than {d}s.", .{self.freshness});
            return self.result("insufficient-evidence", "info", "STALE_OBSERVATION", "insufficient-evidence",
                try self.strArr(&[_][]const u8{fact}),
                try self.strArr(&[_][]const u8{}), try self.strArr(&[_][]const u8{}),
                try self.strArr(&[_][]const u8{"A fresh observation is required for diagnosis."}),
                "The observation is stale; evidence is insufficient.");
        }
        // 5 unsafe path
        if (self.unsafePath()) {
            return self.result("degraded", "high", "UNSAFE_PATH", "high",
                try self.strArr(&[_][]const u8{"An unsafe path was detected in the host configuration tree."}),
                try self.strArr(&[_][]const u8{"The configuration tree is not safe to inspect."}),
                try self.strArr(&[_][]const u8{"SAFE_INSPECTION"}),
                try self.strArr(&[_][]const u8{"No actionable recommendation beyond safe host inspection."}),
                "An unsafe path was detected; inspection must be done safely.");
        }
        // 6 both services down
        var required_components: usize = 0;
        for ([_][]const u8{ "xray", "nginx" }) |c| if (self.required(c)) {
            required_components += 1;
        };
        if (required_components >= 2) {
            const x = self.serviceOk("xray");
            const n = self.serviceOk("nginx");
            if (x == false and n == false) {
                const correlated = self.changeRecent("xray", "config_changed") or self.changeRecent("nginx", "config_changed");
                if (correlated) {
                    var lim = try self.timelineLimitation();
                    try util.append(&lim, .{ .string = "Correlation is not proof of cause." });
                    return self.result("fault", "high", "BOTH_SERVICES_DOWN", "high",
                        try self.strArr(&[_][]const u8{ "Xray and Nginx services are both inactive.", "A recent configuration change is recorded in the window." }),
                        try self.strArr(&[_][]const u8{"The recent configuration change is a likely contributor."}),
                        try self.strArr(&[_][]const u8{"CHECK_HOST_SERVICES"}), lim,
                        "Both Xray and Nginx are inactive after a recent configuration change.");
                }
                return self.result("fault", "high", "BOTH_SERVICES_DOWN", "medium",
                    try self.strArr(&[_][]const u8{"Xray and Nginx services are both inactive."}),
                    try self.strArr(&[_][]const u8{"Without a recent configuration change, a host/system/service-layer issue is likely."}),
                    try self.strArr(&[_][]const u8{"CHECK_HOST_SERVICES"}), try self.timelineLimitation(),
                    "Both Xray and Nginx are inactive; a host or service-layer issue is likely.");
            }
        }
        // 7 validation failure
        for ([_][]const u8{ "xray", "nginx" }) |c| {
            if (!self.required(c)) continue;
            if (self.validationOk(c) == false) {
                if (try self.validationFailure(c)) |r| return r;
            }
        }
        // 8 service failure
        for ([_][]const u8{ "xray", "nginx" }) |c| {
            if (!self.required(c)) continue;
            if (self.serviceOk(c) == false) {
                if (try self.serviceFailure(c)) |r| return r;
            }
        }
        // 9 config changed healthy
        if (self.changeRecent("xray", "config_changed") or self.changeRecent("nginx", "config_changed") or self.changeRecent("install", "config_changed")) {
            if (self.allRequiredHealthy()) {
                var limitations = util.arrAlloc(self.alloc);
                var confidence: []const u8 = "high";
                if (!util.eql(self.timeline_status, "available")) {
                    limitations = try self.timelineLimitation();
                    confidence = "medium";
                }
                return self.result("healthy", "info", "CONFIG_CHANGED_HEALTHY", confidence,
                    try self.strArr(&[_][]const u8{"A configuration fingerprint changed recently."}),
                    try self.strArr(&[_][]const u8{"All validations pass and services are active; no fault is indicated."}),
                    try self.strArr(&[_][]const u8{}), limitations,
                    "Configuration changed but everything is healthy.");
            }
        }
        // 10 healthy
        if (self.allRequiredHealthy()) {
            var limitations = util.arrAlloc(self.alloc);
            var confidence: []const u8 = "high";
            if (!util.eql(self.timeline_status, "available")) {
                limitations = try self.timelineLimitation();
                confidence = "medium";
            }
            return self.result("healthy", "info", "HEALTHY", confidence,
                try self.strArr(&[_][]const u8{"Validations pass and services are active."}),
                try self.strArr(&[_][]const u8{"No relevant recent failure is indicated."}),
                try self.strArr(&[_][]const u8{}), limitations,
                "All observed services are healthy.");
        }
        // 11 insufficient evidence
        const facts = try self.insufficientList();
        const head = if (self.observation == null)
            "No safe observation is available."
        else
            try std.fmt.allocPrint(self.alloc, "Current observation status: {s}.", .{self.observationStatus()});
        var all_facts = util.arrAlloc(self.alloc);
        try util.append(&all_facts, .{ .string = head });
        for (facts.array.items) |f| try util.append(&all_facts, f);
        return self.result("insufficient-evidence", "info", "INSUFFICIENT_EVIDENCE", "insufficient-evidence",
            all_facts, try self.strArr(&[_][]const u8{}), try self.strArr(&[_][]const u8{}),
            try self.strArr(&[_][]const u8{"Diagnosis cannot be completed on the available evidence."}),
            "Available evidence is insufficient for a diagnosis.");
    }

    fn validationFailure(self: *Doctor, component: []const u8) !?util.Value {
        const recent = self.changeRecent(component, "config_changed");
        const cap = capitalize(component);
        var code = std.fmt.allocPrint(self.alloc, "{s}_VALIDATION_FAILED", .{upper(component)}) catch return null;
        var facts = util.arrAlloc(self.alloc);
        var inferences = util.arrAlloc(self.alloc);
        var rec = util.arrAlloc(self.alloc);
        var limitations = util.arrAlloc(self.alloc);
        var confidence: []const u8 = "medium";
        try util.append(&facts, .{ .string = try std.fmt.allocPrint(self.alloc, "{s} validation now fails.", .{cap}) });
        if (recent) {
            code = try std.fmt.allocPrint(self.alloc, "{s}_AFTER_CHANGE", .{code});
            try util.append(&facts, .{ .string = try std.fmt.allocPrint(self.alloc, "{s} configuration fingerprint changed within the correlation window.", .{cap}) });
            try util.append(&inferences, .{ .string = try std.fmt.allocPrint(self.alloc, "The recent {s} configuration change is a likely contributor (correlation, not proven cause).", .{component}) });
            try util.append(&rec, .{ .string = try std.fmt.allocPrint(self.alloc, "CHECK_RECENT_{s}_CHANGE", .{upper(component)}) });
            try util.append(&limitations, .{ .string = "Correlation is not proof of cause." });
            confidence = "high";
        } else {
            if (!util.eql(self.timeline_status, "available")) {
                try util.append(&inferences, .{ .string = "Recent configuration-change evidence is unavailable; configuration causality cannot be established." });
            } else {
                try util.append(&inferences, .{ .string = "No recent configuration change is available to establish configuration causality." });
            }
            try util.append(&rec, .{ .string = try std.fmt.allocPrint(self.alloc, "CHECK_{s}_VALIDATION", .{upper(component)}) });
            limitations = try self.timelineLimitation();
        }
        const summary = try std.fmt.allocPrint(self.alloc, "{s} validation is failing; configuration causality is {s}.", .{
            cap, if (recent) "linked to a recent change" else "not established",
        });
        return try self.result("degraded", "high", code, confidence, facts, inferences, rec, limitations, summary);
    }

    fn serviceFailure(self: *Doctor, component: []const u8) !?util.Value {
        const recent = self.changeRecent(component, "config_changed");
        const cap = capitalize(component);
        var code = try std.fmt.allocPrint(self.alloc, "{s}_SERVICE_DOWN", .{upper(component)});
        var confidence: []const u8 = "low";
        var facts = util.arrAlloc(self.alloc);
        var inferences = util.arrAlloc(self.alloc);
        var rec = util.arrAlloc(self.alloc);
        var limitations = try self.timelineLimitation();
        try util.append(&facts, .{ .string = try std.fmt.allocPrint(self.alloc, "{s} service is inactive.", .{cap}) });
        try util.append(&inferences, .{ .string = "A service or runtime problem is possible; configuration causality is not established." });
        try util.append(&rec, .{ .string = try std.fmt.allocPrint(self.alloc, "CHECK_{s}_SERVICE", .{upper(component)}) });
        if (recent) {
            code = try std.fmt.allocPrint(self.alloc, "{s}_AFTER_CHANGE", .{code});
            confidence = if (self.validationOk(component) == false) "high" else "medium";
            try util.append(&facts, .{ .string = try std.fmt.allocPrint(self.alloc, "{s} configuration fingerprint changed within the correlation window.", .{cap}) });
            inferences = util.arrAlloc(self.alloc);
            try util.append(&inferences, .{ .string = try std.fmt.allocPrint(self.alloc, "The recent {s} configuration change is a likely contributor (correlation, not proven cause).", .{component}) });
            rec = util.arrAlloc(self.alloc);
            try util.append(&rec, .{ .string = try std.fmt.allocPrint(self.alloc, "CHECK_RECENT_{s}_CHANGE", .{upper(component)}) });
            limitations = try self.strArr(&[_][]const u8{"Correlation is not proof of cause."});
        }
        const summary = try std.fmt.allocPrint(self.alloc, "{s} service is inactive{s}.", .{
            cap, if (recent) "; after a recent configuration change" else "",
        });
        return try self.result("degraded", "high", code, confidence, facts, inferences, rec, limitations, summary);
    }
};

fn capitalize(s: []const u8) []const u8 {
    if (s.len == 0) return s;
    if (util.eql(s, "xray")) return "Xray";
    if (util.eql(s, "nginx")) return "Nginx";
    return s;
}

fn upper(s: []const u8) []const u8 {
    if (util.eql(s, "xray")) return "XRAY";
    if (util.eql(s, "nginx")) return "NGINX";
    return s;
}
